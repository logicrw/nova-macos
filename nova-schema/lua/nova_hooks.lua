-- nova_hooks -- 沙盒化 Lua 钩子插件运行时（type: hook，Plugin API v2）。
--
-- 会话属性 nova_hooks 列出当前启用的钩子插件目录（每行一个，以 / 或 \ 结尾），
-- nova_plugins_gen 变化时热重载（含 manifest.yaml settings 与 plugin_settings/<id>.tsv），无需重启 Rime。
-- 每个插件目录下有 hook.lua，返回包含可选回调的表：
--   on_key(key, ctx)              -> true / kAccepted(1) 吃掉按键；0(kRejected) 拒绝；nil/false/kNoop(2) 放行
--   on_translate(input, seg, ctx) -> 返回候选列表（字符串、{ text, comment, type, ... } 表或 Candidate）
--   on_filter(cands, ctx)         -> 返回新的候选列表才生效（原地修改无效）；返回 nil 表示不改（此时 nova_tree 已生成，可用 nova.tree 增补备选）
--   on_commit(text, ctx)          -> 上屏通知
--   on_idle(ctx)                  -> 用户停顿打字到达 nova.request_idle(ctx, ms) 时触发，随后自动重跑过滤流水线
--
-- Plugin API v2 暴露只读 nova 表与只读 ctx 代理：
--   nova.id, nova.dir, nova.read_file(rel)
--   nova.settings, nova.get_setting(key, fallback)
--   nova.storage.{ get(k), set(k, v), all() }（受配额限制的每插件键值持久化）
--   nova.lookup(zrm_code, limit), nova.lookup_pinyin(pinyin_str, limit)（查主词典与词库插件，单次回调限 64 次）
--   nova.layout(ctx), nova.sp_to_zrm(str, layout_id), nova.sp_initial(ch, layout_id), nova.sp_keys(layout_id)
--   nova.commit_text(text)（只在 on_key / on_idle 中生效，其他回调里返回 false）
--   nova.clear_composition(ctx)（需在 manifest.yaml 声明 capabilities: clear_composition）
--   nova.request_idle(ctx, delay_ms), nova.is_idle(ctx)
--   nova.set_alt_gate({ auto_show = bool, idle_ms = number }), nova.alt_gate_allow(ctx)（多插件保守合并）
--   nova.services.{ register(name, val), unregister(name), get(name) }（通用插件间服务注册表）
--   nova.tree.{ blocks(ctx), add_alts(ctx, block_idx, alts, opts), clear(ctx) }
--   nova.now_ms()（跨平台墙钟单调毫秒）, nova.random(m, n)
--
-- 沙盒与红线强制：
--   - 仅暴露安全标准库副本、只读 nova 表与受限 ctx 代理，禁止 os/io/package/debug/require/_G 及直接改写 ctx.input/set_property/clear。
--   - on_filter 存在 nova_tree 时严禁篡改 cands[1] 首选整句；空树改写需声明 capabilities: override_empty_tree。
--   - nova.tree.add_alts：输入含辅助码（去掉简拼占位符 V 后仍有大写，或含反引号）或任一词块带 x / t 标记时一律拒绝；备选文字与编码去掉控制字符，位置越界即丢弃。
--   - nova.services 只能共享纯数据（深拷贝，拒绝函数），防止跨插件借用能力与配额。
--   - 按 manifest.yaml 的 priority 降序（同级保持原序）执行；检测按键/服务冲突并记录在 M._conflicts()。
--   - 每次调用受 debug.sethook 指令数上限（50,000）与 pcall 保护；超时或报错则记日志并在本代内禁用。

local M = {}

local INSTRUCTION_LIMIT = 50000
local INSTRUCTION_STEP = 1000
local MAX_LOOKUPS_PER_CALL = 64
local MAX_HOST_CALLS_PER_CALL = 256
local STORAGE_MAX_KEYS = 1000
local STORAGE_MAX_VAL_BYTES = 4096
local STORAGE_MAX_TOTAL_BYTES = 65536
local STRING_REP_MAX_BYTES = 65536
local HOOK_MEM_LIMIT_BYTES = 8 * 1024 * 1024
local REFRESH_KEY = 0xffd1  -- F20

local kRejected, kAccepted, kNoop = 0, 1, 2

local ok_qp, quanpin = pcall(require, "nova_quanpin")
if not ok_qp then quanpin = nil end
local ok_dicts, dicts = pcall(require, "nova_dicts")
if not ok_dicts then dicts = nil end

local loaded_stamp = nil
local plugins = {}
local alt_gates = {}
local services = {}
local hook_conflicts = {}
local active_timed_out = false
local active_mem_exceeded = false
local active_paused = false
local active_in_sandbox = false
local active_host_calls = 0

local host_set_mem_limit = type(nova_set_mem_limit) == "function" and nova_set_mem_limit or nil
local host_pause_mem_limit = type(nova_pause_mem_limit) == "function" and nova_pause_mem_limit or nil

local function is_mem_err(err)
    return type(err) == "string" and err:find("not enough memory", 1, true) ~= nil
end

local function run_trusted(fn, ...)
    if not active_in_sandbox then return fn(...) end
    active_host_calls = active_host_calls + 1
    if active_host_calls > MAX_HOST_CALLS_PER_CALL then
        active_timed_out = true
        error("hook host call limit exceeded (" .. MAX_HOST_CALLS_PER_CALL .. ")", 2)
    end
    local prev = active_paused
    active_paused = true
    local prev_mem_paused = host_pause_mem_limit and host_pause_mem_limit(true) or false
    local res = { pcall(fn, ...) }
    if host_pause_mem_limit then host_pause_mem_limit(prev_mem_paused) end
    active_paused = prev
    if not res[1] then error(res[2], 0) end
    return table.unpack(res, 2)
end
-- 整个进程共用一个 Lua 状态，这几个模块级变量所有会话共用。它们只在插件回调（和加载插件）执行期间
-- 指向当前会话，回调返回就恢复原值（最外层是 nil），见 call_hook：留着已销毁会话的 engine / context
-- 再去用，就是读已释放的内存。
local active_engine = nil
local active_hook_name = nil  -- 当前正在执行的回调名（nova.commit_text 只允许在 on_key / on_idle 中调用）
local active_ctx = nil
local active_env = nil  -- 当前回调所属组件的 env（每个会话的 processor / translator / filter 各一份）
local active_lookup_count = 0
local rng_seeded = false

local last_now_ms = 0

local raw_string_rep = string.rep
local function bounded_string_rep(s, n, sep)
    if active_in_sandbox and not active_paused then
        local s_str = (type(s) == "string" or type(s) == "number") and tostring(s) or nil
        if s_str and type(n) == "number" then
            local count = math.floor(n)
            if count > 0 then
                if count > STRING_REP_MAX_BYTES then
                    error("string.rep output limit exceeded (" .. STRING_REP_MAX_BYTES .. " bytes)", 2)
                end
                local sep_len = 0
                if sep ~= nil and (type(sep) == "string" or type(sep) == "number") then
                    sep_len = #tostring(sep)
                end
                if #s_str * count + sep_len * (count - 1) > STRING_REP_MAX_BYTES then
                    error("string.rep output limit exceeded (" .. STRING_REP_MAX_BYTES .. " bytes)", 2)
                end
            end
        end
    end
    return raw_string_rep(s, n, sep)
end
string.rep = bounded_string_rep

local proxy_to_real = setmetatable({}, { __mode = "k" })
local cand_proxy_to_real = setmetatable({}, { __mode = "k" })

local function make_cand_proxy(cand)
    if type(cand) ~= "table" and type(cand) ~= "userdata" then return cand end
    local fields = {
        text = cand.text,
        comment = cand.comment,
        type = cand.type,
        start = cand.start,
        _start = cand._start,
        _end = cand._end,
        quality = cand.quality,
        preedit = cand.preedit,
    }
    local proxy = {}
    cand_proxy_to_real[proxy] = cand
    return setmetatable(proxy, {
        __index = fields,
        __newindex = function()
            error("candidate is read-only", 2)
        end,
        __metatable = false,
    })
end

local READABLE_PROPS = {
    nova_tree = true,
    nova_qp_raw = true,
    nova_layout = true,
    nova_layout_type = true,
    nova_cursor = true,
    nova_idle_state = true,
    nova_idle_ms = true,
    nova_plugins_gen = true,
}

local function unwrap_ctx(c)
    if c ~= nil and proxy_to_real[c] then
        return proxy_to_real[c]
    end
    return active_ctx or c
end

local function make_ctx_proxy(real_ctx)
    if not real_ctx then return nil end
    local proxy = {}
    proxy_to_real[proxy] = real_ctx
    local methods = {
        is_composing = function()
            return real_ctx.is_composing and real_ctx:is_composing() or false
        end,
        get_commit_text = function()
            return real_ctx.get_commit_text and real_ctx:get_commit_text() or ""
        end,
        get_property = function(_, k)
            if type(k) == "string" and READABLE_PROPS[k] and real_ctx.get_property then
                return real_ctx:get_property(k)
            end
            return nil
        end,
        get_option = function(_, k)
            if type(k) == "string" and real_ctx.get_option then
                return real_ctx:get_option(k)
            end
            return false
        end,
    }
    return setmetatable(proxy, {
        __index = function(_, k)
            if k == "input" then
                return real_ctx.input or ""
            elseif k == "caret_pos" then
                return real_ctx.caret_pos
            end
            return methods[k]
        end,
        __newindex = function()
            error("ctx is read-only", 2)
        end,
        __metatable = false,
    })
end

local function record_conflict(kind, key, prev_id, curr_id)
    hook_conflicts[#hook_conflicts + 1] = {
        kind = kind,
        key = key,
        prev = prev_id,
        curr = curr_id,
    }
    if log and log.warning then
        log.warning(string.format("nova_hooks: %s conflict on '%s' between '%s' and '%s'", kind, tostring(key), tostring(prev_id), tostring(curr_id)))
    end
end

local fallback_base_sec = nil
local function wall_now_ms()
    if type(nova_steady_ms) == "function" then
        return nova_steady_ms()
    end
    local now_sec = os.time()
    if fallback_base_sec == nil then fallback_base_sec = now_sec end
    local ms = (now_sec - fallback_base_sec) * 1000
    if ms < last_now_ms then ms = last_now_ms end
    last_now_ms = ms
    return ms
end

local function ensure_rng_seeded()
    if not rng_seeded then
        rng_seeded = true
        local seed = math.floor((os.time() % 1000000) * 1000 + (os.clock() * 1000000) % 1000)
        pcall(math.randomseed, seed)
    end
end

local function copy_table(src)
    if type(src) ~= "table" then return nil end
    local dst = {}
    for k, v in pairs(src) do dst[k] = v end
    return dst
end

local function trim(s)
    return (s:gsub("^[ \t]+", ""):gsub("[ \t]+$", ""))
end

local function unquote(s)
    s = trim(s)
    if #s >= 2 then
        local f, l = s:sub(1, 1), s:sub(-1, -1)
        if (f == '"' and l == '"') or (f == "'" and l == "'") then
            return s:sub(2, -2)
        end
    end
    return s
end

local function strip_yaml_comment(line)
    local out = {}
    local quote = nil
    local prev = " "
    for i = 1, #line do
        local c = line:sub(i, i)
        if quote then
            if c == quote then quote = nil end
        elseif c == '"' or c == "'" then
            quote = c
        elseif c == "#" and (prev == " " or prev == "\t") then
            break
        end
        out[#out + 1] = c
        prev = c
    end
    return (table.concat(out):gsub("[ \t]+$", ""))
end

local function parse_inline_map(s)
    s = trim(s)
    if s:sub(1, 1) ~= "{" or s:sub(-1, -1) ~= "}" then return nil end
    local inner = trim(s:sub(2, -2))
    local out = {}
    if inner == "" then return out end
    local items, buf, quote = {}, {}, nil
    for i = 1, #inner do
        local c = inner:sub(i, i)
        if quote then
            if c == quote then quote = nil end
            buf[#buf + 1] = c
        elseif c == '"' or c == "'" then
            quote = c
            buf[#buf + 1] = c
        elseif c == "," then
            items[#items + 1] = table.concat(buf)
            buf = {}
        else
            buf[#buf + 1] = c
        end
    end
    items[#items + 1] = table.concat(buf)
    for _, part in ipairs(items) do
        local colon = part:find(":", 1, true)
        if not colon then return nil end
        local k = unquote(part:sub(1, colon - 1))
        local v = unquote(part:sub(colon + 1))
        if k ~= "" then out[k] = v end
    end
    return out
end

local function parse_csv_set(raw)
    local out = {}
    local s = trim(raw or "")
    if s:sub(1, 1) == "[" and s:sub(-1, -1) == "]" then
        s = trim(s:sub(2, -2))
    end
    if s == "" then return out end
    for item in s:gmatch("[^,]+") do
        local k = unquote(trim(item))
        if k ~= "" then out[k] = true end
    end
    return out
end

local function parse_manifest_meta(dir)
    local meta = {
        specs = {},
        defaults = {},
        priority = 0,
        hook_points = nil,
        capabilities = {},
        api_version = 2,
    }
    local f = io.open(dir .. "manifest.yaml", "rb")
    if not f then return meta end
    local text = f:read("a") or ""
    f:close()
    local section = nil
    for raw in text:gsub("\r", ""):gmatch("[^\n]+") do
        local line = strip_yaml_comment(raw)
        if trim(line) ~= "" then
            local lead = line:match("^( *)") or ""
            local body = trim(line)
            if #lead == 0 then
                local colon = body:find(":", 1, true)
                if colon then
                    local k = unquote(body:sub(1, colon - 1))
                    local v = trim(body:sub(colon + 1))
                    if k == "settings" and v == "" then
                        section = "settings"
                    elseif k == "capabilities" and v == "" then
                        section = "capabilities"
                    elseif k == "hook_point" and v == "" then
                        section = "hook_point"
                        meta.hook_points = {}
                    else
                        section = nil
                        if k == "priority" then
                            local n = tonumber(unquote(v))
                            if n then meta.priority = math.floor(n) end
                        elseif k == "api_version" then
                            local n = tonumber(unquote(v))
                            if n then meta.api_version = math.floor(n) end
                        elseif k == "hook_point" and v ~= "" then
                            meta.hook_points = parse_csv_set(v)
                        elseif k == "capabilities" and v ~= "" then
                            meta.capabilities = parse_csv_set(v)
                        end
                    end
                else
                    section = nil
                end
            elseif #lead == 2 and section == "settings" then
                local colon = body:find(":", 1, true)
                if colon then
                    local skey = unquote(body:sub(1, colon - 1))
                    local map = parse_inline_map(body:sub(colon + 1))
                    if skey ~= "" and map and map.type then
                        meta.specs[skey] = map
                        if map.type == "bool" then
                            meta.defaults[skey] = (map.default == "true")
                        elseif map.type == "slider" then
                            meta.defaults[skey] = tonumber(map.default) or 0
                        elseif map.type == "select" then
                            meta.defaults[skey] = map.default or ""
                        end
                    end
                end
            elseif #lead >= 2 and section == "capabilities" then
                local item = body:match("^%-%s*(.+)$")
                if item then
                    local cap = unquote(trim(item))
                    if cap ~= "" then meta.capabilities[cap] = true end
                end
            elseif #lead >= 2 and section == "hook_point" then
                local item = body:match("^%-%s*(.+)$")
                if item then
                    local pt = unquote(trim(item))
                    if pt ~= "" then meta.hook_points[pt] = true end
                end
            end
        end
    end
    return meta
end

local function user_root_dir(ctx)
    local prop = ctx and ctx.get_property and (ctx:get_property("nova_user_lua_dir") or "") or ""
    if prop ~= "" then
        return prop:match("[/\\]$") and prop or (prop .. "/")
    end
    if rime_api and rime_api.get_user_data_dir then
        local d = rime_api.get_user_data_dir() or ""
        if d ~= "" then
            return d:match("[/\\]$") and d or (d .. "/")
        end
    end
    return nil
end

local function load_PluginSettings(id, specs, defaults, uroot)
    local resolved = {}
    for k, v in pairs(defaults) do resolved[k] = v end
    if not uroot then return resolved end
    local f = io.open(uroot .. "plugin_settings/" .. id .. ".tsv", "rb")
    if not f then
        f = io.open(uroot .. "nova_psettings_" .. id .. ".tsv", "rb")
    end
    if not f then return resolved end
    local text = f:read("a") or ""
    f:close()
    for raw in text:gsub("\r", ""):gmatch("[^\n]+") do
        if raw ~= "" and raw:sub(1, 1) ~= "#" then
            local tab = raw:find("\t", 1, true)
            if tab and tab > 1 then
                local k = raw:sub(1, tab - 1)
                local v = raw:sub(tab + 1)
                local spec = specs[k]
                if spec then
                    if spec.type == "bool" then
                        if v == "true" or v == "1" then resolved[k] = true
                        elseif v == "false" or v == "0" then resolved[k] = false end
                    elseif spec.type == "slider" then
                        local num = tonumber(v)
                        local vmin = tonumber(spec.min)
                        local vmax = tonumber(spec.max)
                        if num then
                            if vmin and num < vmin then num = vmin end
                            if vmax and num > vmax then num = vmax end
                            resolved[k] = num
                        end
                    elseif spec.type == "select" then
                        resolved[k] = v
                    end
                else
                    resolved[k] = v
                end
            end
        end
    end
    return resolved
end

local function escape_tsv(s)
    return (s:gsub("\\", "\\\\"):gsub("\t", "\\t"):gsub("\n", "\\n"):gsub("\r", "\\r"))
end

local function unescape_tsv(s)
    local out = {}
    local i, n = 1, #s
    while i <= n do
        local c = s:sub(i, i)
        if c == "\\" and i < n then
            local nxt = s:sub(i + 1, i + 1)
            if nxt == "t" then out[#out + 1] = "\t"
            elseif nxt == "n" then out[#out + 1] = "\n"
            elseif nxt == "r" then out[#out + 1] = "\r"
            elseif nxt == "\\" then out[#out + 1] = "\\"
            else out[#out + 1] = nxt end
            i = i + 2
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

local function make_storage(id, uroot_fn)
    local data = nil
    local count = 0
    local total_bytes = 0

    local function ensure_loaded()
        if data ~= nil then return end
        data, count, total_bytes = {}, 0, 0
        local uroot = uroot_fn()
        if not uroot then return end
        local f = io.open(uroot .. "plugin_data/" .. id .. ".tsv", "rb")
            or io.open(uroot .. "nova_pdata_" .. id .. ".tsv", "rb")
        if not f then return end
        local content = f:read("a") or ""
        f:close()
        for raw in content:gmatch("[^\n]+") do
            local line = raw:gsub("\r$", "")
            local tab = line:find("\t", 1, true)
            if tab and tab > 1 then
                local k = unescape_tsv(line:sub(1, tab - 1))
                local v = unescape_tsv(line:sub(tab + 1))
                if #k >= 1 and #k <= 128 and #v <= STORAGE_MAX_VAL_BYTES
                    and count < STORAGE_MAX_KEYS
                    and total_bytes + #k + #v <= STORAGE_MAX_TOTAL_BYTES then
                    if data[k] == nil then count = count + 1 end
                    total_bytes = total_bytes + #k + #v
                    data[k] = v
                end
            end
        end
    end

    local function persist()
        local uroot = uroot_fn()
        if not uroot or not data then return true end
        local keys = {}
        for k in pairs(data) do keys[#keys + 1] = k end
        table.sort(keys)
        local lines = {}
        for _, k in ipairs(keys) do
            lines[#lines + 1] = escape_tsv(k) .. "\t" .. escape_tsv(data[k])
        end
        local payload = #lines > 0 and (table.concat(lines, "\n") .. "\n") or ""
        local f = io.open(uroot .. "plugin_data/" .. id .. ".tsv", "wb")
            or io.open(uroot .. "nova_pdata_" .. id .. ".tsv", "wb")
        if not f then return false end
        f:write(payload)
        f:close()
        return true
    end

    local api = {
        get = function(key)
            if type(key) ~= "string" or key == "" then return nil end
            ensure_loaded()
            return data[key]
        end,
        set = function(key, val)
            if type(key) ~= "string" or #key < 1 or #key > 128 then return false end
            ensure_loaded()
            if val == nil then
                local old = data[key]
                if old ~= nil then
                    total_bytes = total_bytes - (#key + #old)
                    count = count - 1
                    data[key] = nil
                    persist()
                end
                return true
            end
            local s = type(val) == "string" and val or tostring(val)
            if #s > STORAGE_MAX_VAL_BYTES then return false end
            local old = data[key]
            local new_count = old == nil and (count + 1) or count
            local new_total = total_bytes - (old and (#key + #old) or 0) + #key + #s
            if new_count > STORAGE_MAX_KEYS or new_total > STORAGE_MAX_TOTAL_BYTES then
                return false
            end
            count = new_count
            total_bytes = new_total
            data[key] = s
            return persist()
        end,
        all = function()
            ensure_loaded()
            local out = {}
            for k, v in pairs(data) do out[k] = v end
            return out
        end,
    }
    return setmetatable({}, {
        __index = api,
        __newindex = function() error("nova.storage is read-only", 2) end,
        __metatable = false,
    })
end

-- 解析与追加词块树（nova_tree）的安全辅助接口。
local function split_str(s, sep)
    local out = {}
    local start = 1
    while true do
        local pos = s:find(sep, start, true)
        if not pos then
            out[#out + 1] = s:sub(start)
            break
        end
        out[#out + 1] = s:sub(start, pos - 1)
        start = pos + #sep
    end
    return out
end

-- nova.services 只传纯数据：深拷贝，拒绝函数/userdata/线程，限制嵌套深度。
local function service_copy(v, depth)
    local t = type(v)
    if t == "string" or t == "number" or t == "boolean" or t == "nil" then return v, true end
    if t ~= "table" or depth > 8 then return nil, false end
    local out = {}
    for k, val in pairs(v) do
        local kt = type(k)
        if kt ~= "string" and kt ~= "number" then return nil, false end
        local c, ok = service_copy(val, depth + 1)
        if not ok then return nil, false end
        out[k] = c
    end
    return out, true
end

local function tree_blocks(ctx)
    local c = unwrap_ctx(ctx)
    if not c or not c.get_property then return {} end
    local raw = c:get_property("nova_tree") or ""
    if raw == "" or raw == "\n" then return {} end
    local out = {}
    for _, line in ipairs(split_str(raw, "\n")) do
        if line ~= "" then
            local fields = split_str(line, "\t")
            if #fields >= 5 then
                local main_parts = split_str(fields[5], "\31")
                local flags = fields[1]
                local head = flags:match("^([^a]*)") or flags
                local alts = {}
                for i = 6, #fields do
                    local ap = split_str(fields[i], "\31")
                    alts[#alts + 1] = {
                        text = ap[1] or "",
                        to = tonumber(ap[3] or ""),
                        from = tonumber(ap[4] or ""),
                        code = ap[5] ~= "" and ap[5] or nil,
                    }
                end
                out[#out + 1] = {
                    index = #out + 1,
                    flags = flags,
                    pinned = head:sub(1, 1) == "1",
                    focused = head:find("f", 1, true) ~= nil,
                    overview = head:find("o", 1, true) ~= nil,
                    typo = head:find("t", 1, true) ~= nil,
                    aux = head:find("x", 1, true) ~= nil,
                    from = tonumber(fields[2]) or 0,
                    to = tonumber(fields[3]) or 0,
                    key = fields[4],
                    text = main_parts[1] or "",
                    alts = alts,
                }
            end
        end
    end
    return out
end

local function tree_add_alts(ctx, block_idx, new_alts, opts)
    local c = unwrap_ctx(ctx)
    if not c or not c.get_property or type(new_alts) ~= "table" or #new_alts == 0 then
        return false
    end
    local raw = c:get_property("nova_tree") or ""
    if raw == "" or raw == "\n" then return false end
    -- 红线（AGENTS.md 一.1.3）由沙盒强制：输入里有辅助码（大写字母或反引号），
    -- 或任一词块带 x（辅助码筛字）/ t（打错键尾块）标记时，一律不挂备选。
    local input = c.input or ""
    -- 全拼下 ctx.input 是转换后的自然码串，V 是简拼占位符而非辅助码，先去掉再判大写（同 AGENTS.md 一.1.3）。
    if input:gsub("V", ""):find("%u") or input:find("`", 1, true) then return false end
    local lines = split_str(raw, "\n")
    for _, ln in ipairs(lines) do
        local fl = ln:match("^([^\t]*)") or ""
        local fh = fl:match("^([^a]*)") or fl
        if fh:find("[xt]") then return false end
    end
    local idx = tonumber(block_idx) or #lines
    if idx ~= math.floor(idx) or idx < 1 or idx > #lines then return false end
    local fields = split_str(lines[idx], "\t")
    if #fields < 5 then return false end

    local b_from = tonumber(fields[2]) or 0
    local b_to = tonumber(fields[3]) or 0
    local main_text = (fields[5]:match("^[^\31]*") or "")
    local seen = { [main_text] = true }
    for i = 6, #fields do
        local t = fields[i]:match("^[^\31]*") or ""
        if t ~= "" then seen[t] = true end
    end

    local max_alts = (opts and tonumber(opts.max_alts)) or 9
    max_alts = math.max(1, math.min(9, math.floor(max_alts)))
    local input_len = #input
    -- 备选文字与编码不得夹带 ASCII 控制字符（\0..\31 与 \127），否则会伪造词块树字段或整行；
    -- 不能用依赖 locale 的 %c：在 macOS 等 UTF-8 locale 下 iscntrl 会把 0x80..0x9F 的 UTF-8 续字节一并剥掉。
    local function clean(v) return (v:gsub("[\0-\31\127]", "")) end
    local function span_ok(v) return v == math.floor(v) and v >= 0 and v <= input_len end
    local added = 0
    for _, item in ipairs(new_alts) do
        if #fields - 5 >= max_alts then break end
        local text, a_to, a_from, a_code
        if type(item) == "string" then
            text = item
            a_to = b_to
        elseif type(item) == "table" and type(item.text) == "string" then
            text = item.text
            a_to = tonumber(item.to) or b_to
            a_from = tonumber(item.from)
            a_code = type(item.code) == "string" and item.code ~= "" and item.code or nil
        end
        if text then text = clean(text) end
        if a_code then
            a_code = clean(a_code)
            if a_code == "" then a_code = nil end
        end
        -- 只校验插件自己给的位置；缺省时沿用词块自身的 from/to。
        if type(item) == "table" then
            if item.to ~= nil and not (tonumber(item.to) and span_ok(a_to)) then text = nil end
            if item.from ~= nil and not (a_from and span_ok(a_from) and a_from < a_to) then text = nil end
        end
        if text and text ~= "" and not seen[text] then
            seen[text] = true
            local encoded = text .. "\31\31" .. tostring(a_to)
            if a_code then
                encoded = encoded .. "\31" .. tostring(a_from or b_from) .. "\31" .. a_code
            elseif a_from then
                encoded = encoded .. "\31" .. tostring(a_from)
            end
            fields[#fields + 1] = encoded
            added = added + 1
        end
    end
    if added == 0 then return false end

    local open_ov = opts == nil or opts.open_overview ~= false
    local flags = fields[1]
    local at = flags:find("a", 1, true)
    local head = at and flags:sub(1, at - 1) or flags
    local tail = at and flags:sub(at) or ""
    if open_ov and not head:find("f", 1, true) and not head:find("o", 1, true) then
        -- 若当前没有焦点块、也没有别的块挂着候选列（面板只有一列，见 nova_sentences 的 pick_overview），
        -- 给目标块加上 o 标记使其备选直接带数字标号展示；否则备选照样挂上，Tab 到这块时才显示。
        local taken = false
        for _, ln in ipairs(lines) do
            local fl = ln:match("^([^\t]*)") or ""
            local fh = fl:match("^([^a]*)") or fl
            if fh:find("[fo]") then taken = true; break end
        end
        if not taken then
            head = head .. "o"
            fields[1] = head .. tail
        end
    end
    lines[idx] = table.concat(fields, "\t")
    c:set_property("nova_tree", table.concat(lines, "\n"))
    return true
end

-- nova.lookup 查主词典用的独立 script_translator。它内部记着建它的那个会话的 engine，查词时要读
-- engine 的 context，所以不能跨会话共用：以前存在模块级变量里，第一个会话销毁（切走、闲置被回收）后，
-- 别的会话再查词读到的是已释放的 engine，Windows 上表现为 NovaServer 崩溃。现在存在组件自己的 env 里，
-- 第一次查词时才建，随 env 一起回收（没有会查词的插件就不建）。
local function lookup_translator()
    local env = active_env
    if not env then return nil end
    local tr = env.nova_lookup_tr
    if tr then return tr end
    if env.engine and Component and Component.Translator then
        -- 建 translator 不算插件自己的内存。
        local prev_mem_paused = host_pause_mem_limit and host_pause_mem_limit(true) or false
        local ok, t = pcall(Component.Translator, env.engine, "", "script_translator@translator")
        if host_pause_mem_limit then host_pause_mem_limit(prev_mem_paused) end
        if ok and t then
            env.nova_lookup_tr = t
            return t
        end
    end
    return nil
end

local function do_lookup(code, limit)
    if type(code) ~= "string" or code == "" or #code > 32 then return {} end
    if active_lookup_count >= MAX_LOOKUPS_PER_CALL then return {} end
    active_lookup_count = active_lookup_count + 1

    local max_n = math.min(math.max(tonumber(limit) or 8, 1), 32)
    local out, seen = {}, {}

    if dicts and dicts.sync and active_ctx then
        pcall(dicts.sync, active_ctx)
        local dlist = dicts.lookup and dicts.lookup(code)
        if type(dlist) == "table" then
            for _, entry in ipairs(dlist) do
                local w = entry[1]
                if w and not seen[w] then
                    seen[w] = true
                    out[#out + 1] = { text = w, code_len = #code, quality = (entry[2] or 100) }
                    if #out >= max_n then return out end
                end
            end
        end
    end

    local tr = lookup_translator()
    if tr and Segment and Set then
        local seg = Segment(0, #code)
        seg.tags = Set { "abc" }
        local ok, translation = pcall(function() return tr:query(code, seg) end)
        if ok and translation then
            local inspected = 0
            for cand in translation:iter() do
                inspected = inspected + 1
                if inspected > 80 then break end
                if cand.text and cand.text ~= "" and cand._end == #code and not seen[cand.text] then
                    seen[cand.text] = true
                    out[#out + 1] = {
                        text = cand.text,
                        code_len = cand._end,
                        quality = cand.quality or 0,
                    }
                    if #out >= max_n then break end
                end
            end
        end
    end
    return out
end

local function make_nova_api(plugin)
    local id, dir = plugin.id, plugin.dir

    local function read_file(rel)
        if type(rel) ~= "string" or rel == "" then
            return nil, "invalid path"
        end
        if rel:sub(1, 1) == "/" or rel:sub(1, 1) == "\\" or rel:match("^%a:") or rel:find("\0", 1, true) then
            return nil, "absolute path not allowed"
        end
        for seg in rel:gmatch("[^/\\]+") do
            if seg == ".." then
                return nil, "path traversal not allowed"
            end
        end
        local f, err = io.open(dir .. rel, "rb")
        if not f then return nil, err end
        local data = f:read("a")
        f:close()
        return data
    end

    local settings_proxy = setmetatable({}, {
        __index = function(_, k)
            return plugin.settings and plugin.settings[k]
        end,
        __pairs = function()
            local copy = {}
            for k, v in pairs(plugin.settings or {}) do copy[k] = v end
            return next, copy, nil
        end,
        __newindex = function() error("nova.settings is read-only", 2) end,
        __metatable = false,
    })

    local storage_proxy = make_storage(id, function() return user_root_dir(active_ctx) end)

    local tree_proxy = setmetatable({}, {
        __index = {
            blocks = tree_blocks,
            add_alts = tree_add_alts,
            clear = function(ctx)
                if not (plugin.capabilities and plugin.capabilities.override_empty_tree) then
                    error("capability 'override_empty_tree' required in manifest.yaml", 2)
                end
                local c = unwrap_ctx(ctx)
                if not c or not c.set_property then return false end
                if #tree_blocks(c) > 0 then return false end
                c:set_property("nova_tree", "")
                return true
            end,
        },
        __newindex = function() error("nova.tree is read-only", 2) end,
        __metatable = false,
    })

    local services_proxy = setmetatable({}, {
        __index = {
            register = function(name, val)
                if type(name) ~= "string" or name == "" then return false end
                -- 只允许共享纯数据（字符串/数字/布尔及其嵌套表），不允许函数：
                -- 否则 B 插件调用 A 导出的函数时会以 A 的能力与配额运行。
                local copy, ok = service_copy(val, 0)
                if not ok then return false end
                val = copy
                if not services[name] then services[name] = {} end
                for other_id, entry in pairs(services[name]) do
                    if other_id ~= id and entry.plugin and not entry.plugin.disabled then
                        record_conflict("service", name, other_id, id)
                    end
                end
                services[name][id] = { plugin = plugin, value = val }
                return true
            end,
            unregister = function(name)
                if type(name) ~= "string" or not services[name] then return false end
                services[name][id] = nil
                return true
            end,
            get = function(name)
                local out = {}
                local bucket = type(name) == "string" and services[name] or nil
                if not bucket then return out end
                for _, p in ipairs(plugins) do
                    local entry = bucket[p.id]
                    if entry and not p.disabled then
                        out[#out + 1] = { plugin_id = p.id, value = (service_copy(entry.value, 0)) }
                    end
                end
                return out
            end,
        },
        __newindex = function() error("nova.services is read-only", 2) end,
        __metatable = false,
    })

    local backing = {
        id = id,
        dir = dir,
        read_file = read_file,
        settings = settings_proxy,
        get_setting = function(k, fallback)
            local v = plugin.settings and plugin.settings[k]
            if v == nil then return fallback end
            return v
        end,
        storage = storage_proxy,
        lookup = function(code, limit)
            return run_trusted(do_lookup, code, limit)
        end,
        lookup_pinyin = function(py, limit)
            return run_trusted(function()
                if not quanpin or not quanpin.pinyin_to_zrm then return {} end
                local zrm = quanpin.pinyin_to_zrm(py)
                if not zrm then return {} end
                return do_lookup(zrm, limit)
            end)
        end,
        layout = function(ctx)
            return run_trusted(function()
                local c = unwrap_ctx(ctx)
                local lid = (quanpin and quanpin.active_layout and c) and quanpin.active_layout(c) or "zrm"
                local inp = (c and c.input) or ""
                local raw = (c and c.get_property and (c:get_property("nova_qp_raw") or "")) or ""
                if raw == "" then raw = inp end
                local cur_str = (c and c.get_property and (c:get_property("nova_cursor") or "")) or ""
                return {
                    id = lid,
                    is_quanpin = lid == "quanpin",
                    is_table = lid == "table",
                    is_shuangpin = lid ~= "quanpin" and lid ~= "table",
                    raw = raw,
                    input = inp,
                    focused = cur_str ~= "",
                    cursor = tonumber(cur_str) or #inp,
                }
            end)
        end,
        sp_to_zrm = function(pair_or_str, layout_id)
            return run_trusted(function()
                if not quanpin or not quanpin.sp_pair_to_zrm then return nil end
                local lid = layout_id
                if not lid and quanpin.active_layout then lid = quanpin.active_layout(active_ctx) end
                return quanpin.sp_pair_to_zrm(pair_or_str, lid)
            end)
        end,
        sp_initial = function(ch, layout_id)
            return run_trusted(function()
                if not quanpin or not quanpin.sp_initial_to_zrm then return nil end
                local lid = layout_id
                if not lid and quanpin.active_layout then lid = quanpin.active_layout(active_ctx) end
                return quanpin.sp_initial_to_zrm(ch, lid)
            end)
        end,
        sp_keys = function(layout_id)
            return run_trusted(function()
                if not quanpin or not quanpin.sp_keys_copy then return {} end
                local lid = layout_id
                if not lid and quanpin.active_layout then lid = quanpin.active_layout(active_ctx) end
                return quanpin.sp_keys_copy(lid)
            end)
        end,
        commit_text = function(text)
            if type(text) ~= "string" or text == "" or not active_engine or not active_engine.commit_text then
                return false
            end
            -- 只在 on_key / on_idle 里允许直接上屏；on_commit 里上屏会重入，on_translate / on_filter 里上屏会打断候选流程。
            if active_hook_name ~= "on_key" and active_hook_name ~= "on_idle" then
                return false
            end
            active_engine:commit_text(text)
            return true
        end,
        clear_composition = function(ctx)
            if not (plugin.capabilities and plugin.capabilities.clear_composition) then
                error("capability 'clear_composition' required in manifest.yaml", 2)
            end
            local c = unwrap_ctx(ctx)
            if not c or not c.clear then return false end
            if c.input and c.input ~= "" then
                c:clear()
                return true
            end
            return false
        end,
        request_idle = function(ctx, delay_ms)
            local c = unwrap_ctx(ctx)
            if not c or not c.set_property or not c.input or c.input == "" then return false end
            if (c:get_property("nova_idle_state") or "") == c.input then return false end
            local ms = math.floor(tonumber(delay_ms) or 0)
            if ms <= 0 then return false end
            if ms < 50 then ms = 50 end
            if ms > 10000 then ms = 10000 end
            local cur = tonumber(c:get_property("nova_idle_ms") or "")
            if not cur or ms < cur then
                c:set_property("nova_idle_ms", tostring(ms))
            end
            return true
        end,
        is_idle = function(ctx)
            local c = unwrap_ctx(ctx)
            if not c or not c.get_property or not c.input or c.input == "" then return false end
            return (c:get_property("nova_idle_state") or "") == c.input
        end,
        set_alt_gate = function(opts)
            if opts == nil then
                alt_gates[id] = nil
                return true
            end
            if type(opts) ~= "table" then return false end
            local auto_show = opts.auto_show ~= false
            local idle_ms = math.floor(tonumber(opts.idle_ms) or 0)
            if idle_ms < 0 then idle_ms = 0 end
            if idle_ms > 10000 then idle_ms = 10000 end
            for other_id, entry in pairs(alt_gates) do
                if other_id ~= id and entry.plugin and not entry.plugin.disabled then
                    record_conflict("alt_gate", "alt_gate", other_id, id)
                end
            end
            alt_gates[id] = {
                plugin = plugin,
                auto_show = auto_show,
                idle_ms = idle_ms,
            }
            return true
        end,
        alt_gate_allow = function(ctx)
            local c = unwrap_ctx(ctx)
            if not c or not c.input or c.input == "" then return false end
            if c.get_property and (c:get_property("nova_cursor") or "") ~= "" then
                return true
            end
            local any_gate = false
            local max_idle_ms = 0
            for _, gate in pairs(alt_gates) do
                if gate and (not gate.plugin or not gate.plugin.disabled) then
                    any_gate = true
                    if not gate.auto_show then
                        return false
                    end
                    if gate.idle_ms > max_idle_ms then
                        max_idle_ms = gate.idle_ms
                    end
                end
            end
            if not any_gate or max_idle_ms <= 0 then
                return true
            end
            if c.get_property and (c:get_property("nova_idle_state") or "") == c.input then
                return true
            end
            if c.set_property then
                local ms = max_idle_ms < 50 and 50 or max_idle_ms
                local cur = tonumber(c:get_property("nova_idle_ms") or "")
                if not cur or ms < cur then
                    c:set_property("nova_idle_ms", tostring(ms))
                end
            end
            return false
        end,
        services = services_proxy,
        tree = tree_proxy,
        now_ms = wall_now_ms,
        random = function(m, n)
            ensure_rng_seeded()
            if m ~= nil and n ~= nil then return math.random(m, n) end
            if m ~= nil then return math.random(m) end
            return math.random()
        end,
    }
    return setmetatable({}, {
        __index = backing,
        __newindex = function()
            error("nova is read-only", 2)
        end,
        __metatable = false,
    })
end

local function make_sandbox_env(plugin)
    local function safe_pcall(f, ...)
        local res = { pcall(f, ...) }
        if not res[1] and (active_timed_out or active_mem_exceeded or is_mem_err(res[2])) then
            if is_mem_err(res[2]) then active_mem_exceeded = true end
            error(res[2], 0)
        end
        return table.unpack(res)
    end

    local function safe_xpcall(f, msgh, ...)
        local res = { xpcall(f, msgh, ...) }
        if not res[1] and (active_timed_out or active_mem_exceeded or is_mem_err(res[2])) then
            if is_mem_err(res[2]) then active_mem_exceeded = true end
            error(res[2], 0)
        end
        return table.unpack(res)
    end

    local safe_math = copy_table(math)
    if safe_math then
        safe_math.randomseed = nil
    end

    local safe_string = copy_table(string)
    if safe_string then
        safe_string.rep = string.rep
    end

    return {
        math = safe_math,
        string = safe_string,
        table = copy_table(table),
        utf8 = copy_table(utf8),
        ipairs = ipairs,
        pairs = pairs,
        next = next,
        tonumber = tonumber,
        tostring = tostring,
        type = type,
        select = select,
        pcall = safe_pcall,
        xpcall = safe_xpcall,
        error = error,
        assert = assert,
        nova = make_nova_api(plugin),
    }
end

local function call_sandboxed(plugin, hook_name, fn, ...)
    active_timed_out = false
    active_mem_exceeded = false
    active_paused = false
    active_in_sandbox = true
    active_lookup_count = 0
    active_host_calls = 0
    local prev_hook_name = active_hook_name
    active_hook_name = hook_name
    local used_instructions = 0
    local prev_hook, prev_mask, prev_count = debug.gethook()
    local function timeout_hook()
        if active_paused then return end
        used_instructions = used_instructions + INSTRUCTION_STEP
        if used_instructions >= INSTRUCTION_LIMIT then
            active_timed_out = true
            error("hook instruction limit exceeded (" .. INSTRUCTION_LIMIT .. ")", 2)
        end
    end
    debug.sethook(timeout_hook, "", INSTRUCTION_STEP)
    if host_set_mem_limit then host_set_mem_limit(HOOK_MEM_LIMIT_BYTES) end
    local ok, r1, r2 = pcall(fn, ...)
    active_hook_name = prev_hook_name
    if host_set_mem_limit then host_set_mem_limit(0) end
    active_in_sandbox = false
    active_paused = false
    if prev_hook then
        debug.sethook(prev_hook, prev_mask, prev_count)
    else
        debug.sethook()
    end
    local timed_out = active_timed_out
    local mem_exceeded = active_mem_exceeded or (not ok and is_mem_err(r1))
    active_timed_out = false
    active_mem_exceeded = false
    if timed_out then
        ok = false
        if type(r1) ~= "string" or (not r1:find("instruction limit", 1, true) and not r1:find("host call limit", 1, true)) then
            r1 = "hook instruction limit exceeded (" .. INSTRUCTION_LIMIT .. ")"
        end
    elseif mem_exceeded then
        ok = false
        r1 = "hook memory limit exceeded (" .. HOOK_MEM_LIMIT_BYTES .. " bytes)"
        collectgarbage("collect")
    end
    if not ok then
        plugin.disabled = true
        if log and log.error then
            log.error(string.format("nova_hooks: disabled '%s' (%s): %s", plugin.id, hook_name, tostring(r1)))
        end
        return false, nil
    end
    return true, r1, r2
end

-- 调一个插件回调：执行期间 active_* 指向这次回调所属的会话，返回后恢复原值（可嵌套，如 on_key 里上屏
-- 触发 on_commit）。translator / filter 的候选是惰性取的，协程可能隔了别的会话的按键才被继续，所以在每次
-- 调回调前指一遍，不在组件入口处指。
local function call_hook(env, ctx, plugin, hook_name, fn, ...)
    local prev_engine, prev_ctx, prev_env = active_engine, active_ctx, active_env
    active_engine, active_ctx, active_env = env and env.engine or nil, ctx, env
    local ok, r1, r2 = call_sandboxed(plugin, hook_name, fn, ...)
    active_engine, active_ctx, active_env = prev_engine, prev_ctx, prev_env
    return ok, r1, r2
end

local function plugin_id_from_dir(dir)
    local trimmed = dir:gsub("[/\\]+$", "")
    return trimmed:match("([^/\\]+)$") or trimmed
end

local function load_plugin(raw_dir, ctx, load_order)
    local dir = raw_dir:match("[/\\]$") and raw_dir or (raw_dir .. "/")
    local path = dir .. "hook.lua"
    local f = io.open(path, "rb")
    if not f then return nil end
    local code = f:read("a")
    f:close()

    local id = plugin_id_from_dir(dir)
    local meta = parse_manifest_meta(dir)
    if meta.api_version and meta.api_version > 2 then
        if log and log.error then
            log.error(string.format("nova_hooks: skipped '%s': unsupported api_version %s (max 2)", id, tostring(meta.api_version)))
        end
        return nil
    end
    local settings = load_PluginSettings(id, meta.specs, meta.defaults, user_root_dir(ctx))
    local plugin = {
        id = id,
        dir = dir,
        hooks = nil,
        disabled = false,
        settings = settings,
        priority = meta.priority or 0,
        hook_points = meta.hook_points,
        capabilities = meta.capabilities or {},
        api_version = meta.api_version or 2,
        load_order = load_order or 0,
    }

    local env = make_sandbox_env(plugin)
    local chunk, load_err = load(code, "@" .. path, "t", env)
    if not chunk then
        plugin.disabled = true
        if log and log.error then
            log.error(string.format("nova_hooks: failed to load '%s': %s", id, tostring(load_err)))
        end
        return nil
    end

    -- hook.lua 的顶层代码可以读设置、存储（要 ctx）；没有所属组件，所以这里查不了主词典。
    local ok, hooks = call_hook(nil, ctx, plugin, "load", chunk)
    if not ok or type(hooks) ~= "table" then
        if ok and log and log.error then
            log.error(string.format("nova_hooks: '%s' hook.lua must return a table", id))
        end
        return nil
    end
    plugin.hooks = hooks
    return plugin
end

local function plugin_allows_point(plugin, point_name)
    if not plugin.hook_points then return true end
    return plugin.hook_points[point_name] == true or plugin.hook_points["on_" .. point_name] == true
end

function M.sync(ctx)
    local dirs = ctx:get_property("nova_hooks") or ""
    local gen = ctx:get_property("nova_plugins_gen") or ""
    local stamp = gen .. "\n" .. dirs
    if stamp == loaded_stamp then
        if #plugins > 0 and quanpin and quanpin.active_layout then
            pcall(quanpin.active_layout, ctx)
        end
        return false
    end
    loaded_stamp = stamp
    plugins = {}
    alt_gates = {}
    services = {}
    hook_conflicts = {}
    if dirs == "" then return true end
    if quanpin and quanpin.active_layout then
        local ok_l, lid = pcall(quanpin.active_layout, ctx)
        if ok_l and lid and lid ~= "quanpin" and lid ~= "table" and quanpin.sp_initial_to_zrm then
            pcall(quanpin.sp_initial_to_zrm, "l", lid)
        end
    end
    local idx = 0
    for dir in dirs:gmatch("[^\r\n]+") do
        if dir ~= "" then
            idx = idx + 1
            local p = load_plugin(dir, ctx, idx)
            if p then
                plugins[#plugins + 1] = p
            end
        end
    end
    table.sort(plugins, function(a, b)
        if a.priority ~= b.priority then return a.priority > b.priority end
        return a.load_order < b.load_order
    end)
    -- 检测同热键声明冲突（例如多个 on_key 插件抢同一个 hotkey 设置值）
    local hotkey_owners = {}
    for _, p in ipairs(plugins) do
        if not p.disabled and type(p.hooks.on_key) == "function" then
            local hk = p.settings and p.settings.hotkey
            if type(hk) == "string" and hk ~= "" and hk ~= "none" then
                if hotkey_owners[hk] then
                    record_conflict("hotkey", hk, hotkey_owners[hk], p.id)
                else
                    hotkey_owners[hk] = p.id
                end
            end
        end
    end
    return true
end

function M._plugins()
    return plugins
end

function M._conflicts()
    return hook_conflicts
end

local function emit_candidate(item, default_start, default_end)
    if type(item) == "string" then
        yield(Candidate("hook", default_start, default_end, item, ""))
    elseif type(item) == "table" and item._start == nil and item.text ~= nil then
        local cand = Candidate(
            item.type or "hook",
            item.start or default_start,
            item["end"] or item._end or default_end,
            item.text,
            item.comment or ""
        )
        if item.quality then cand.quality = item.quality end
        yield(cand)
    else
        yield(item)
    end
end

-- Processor
local processor = {}

function processor.init(env)
    local ctx = env.engine and env.engine.context
    if ctx and ctx.commit_notifier then
        env.commit_conn = ctx.commit_notifier:connect(function(c)
            M.sync(c)
            if c.set_property then
                c:set_property("nova_idle_ms", "")
                c:set_property("nova_idle_state", "")
                c:set_property("nova_idle_fired", "")
            end
            if #plugins == 0 then return end
            local text = c:get_commit_text()
            local c_proxy = make_ctx_proxy(c)
            for _, p in ipairs(plugins) do
                if not p.disabled and plugin_allows_point(p, "commit") and type(p.hooks.on_commit) == "function" then
                    call_hook(env, c, p, "on_commit", p.hooks.on_commit, text, c_proxy)
                end
            end
        end)
    end
end

function processor.fini(env)
    if env.commit_conn then
        env.commit_conn:disconnect()
        env.commit_conn = nil
    end
    env.nova_lookup_tr = nil
end

function processor.func(key, env)
    local ctx = env.engine.context
    M.sync(ctx)

    -- 处理前端停顿计时器触发的 F20 刷新（nova_idle_fired == "1"）。
    if key.keycode == REFRESH_KEY and ctx.get_property and (ctx:get_property("nova_idle_fired") or "") == "1" then
        ctx:set_property("nova_idle_fired", "")
        ctx:set_property("nova_idle_ms", "")
        local inp = ctx.input or ""
        if inp == "" then return kAccepted end
        ctx:set_property("nova_idle_state", inp)
        local c_proxy = make_ctx_proxy(ctx)
        for _, p in ipairs(plugins) do
            if not p.disabled and plugin_allows_point(p, "idle") and type(p.hooks.on_idle) == "function" then
                call_hook(env, ctx, p, "on_idle", p.hooks.on_idle, c_proxy)
            end
        end
        if ctx.refresh_non_confirmed_composition then
            ctx:refresh_non_confirmed_composition()
        end
        return kAccepted
    end

    local is_release = key.release and key:release() or false
    if not is_release and key.keycode ~= REFRESH_KEY and ctx.set_property then
        ctx:set_property("nova_idle_ms", "")
        ctx:set_property("nova_idle_state", "")
    end

    if #plugins == 0 then return kNoop end

    local c_proxy = make_ctx_proxy(ctx)
    for _, p in ipairs(plugins) do
        if not p.disabled and plugin_allows_point(p, "key") and type(p.hooks.on_key) == "function" then
            local ok, res = call_hook(env, ctx, p, "on_key", p.hooks.on_key, key, c_proxy)
            if ok then
                if res == true or res == kAccepted then
                    return kAccepted
                elseif res == kRejected then
                    return kRejected
                end
            end
        end
    end
    return kNoop
end

-- Translator
local translator = {}

function translator.init(env)
end

function translator.fini(env)
    env.nova_lookup_tr = nil
end

function translator.func(input, seg, env)
    local ctx = env.engine.context
    M.sync(ctx)
    if #plugins == 0 then return end
    local c_proxy = make_ctx_proxy(ctx)
    for _, p in ipairs(plugins) do
        if not p.disabled and plugin_allows_point(p, "translate") and type(p.hooks.on_translate) == "function" then
            local ok, res = call_hook(env, ctx, p, "on_translate", p.hooks.on_translate, input, seg, c_proxy)
            if ok and type(res) == "table" then
                for _, item in ipairs(res) do
                    emit_candidate(item, seg._start, seg._end)
                end
            end
        end
    end
end

-- Filter
local filter = {}

function filter.init(env)
end

function filter.fini(env)
    env.nova_lookup_tr = nil
end

function filter.func(translation, env)
    local ctx = env.engine.context
    M.sync(ctx)
    local has_filter = false
    for _, p in ipairs(plugins) do
        if not p.disabled and type(p.hooks.on_filter) == "function" then
            has_filter = true
            break
        end
    end
    if not has_filter then
        for cand in translation:iter() do
            yield(cand)
        end
        return
    end

    if ctx.set_property and (ctx:get_property("nova_idle_state") or "") ~= (ctx.input or "") then
        ctx:set_property("nova_idle_ms", "")
    end

    local cands = {}
    for cand in translation:iter() do
        cands[#cands + 1] = cand
    end

    local raw_tree = ctx.get_property and (ctx:get_property("nova_tree") or "") or ""
    local has_tree = raw_tree ~= "" and raw_tree ~= "\n"
    local orig_top = cands[1]
    local c_proxy = make_ctx_proxy(ctx)

    local function unwrap_cands(list)
        local out = {}
        for i = 1, #list do
            local item = list[i]
            out[i] = (item ~= nil and cand_proxy_to_real[item]) or item
        end
        return out
    end

    for _, p in ipairs(plugins) do
        if not p.disabled and plugin_allows_point(p, "filter") and type(p.hooks.on_filter) == "function" then
            local view = {}
            for i = 1, #cands do view[i] = make_cand_proxy(cands[i]) end
            local ok, res = call_hook(env, ctx, p, "on_filter", p.hooks.on_filter, view, c_proxy)
            if ok and type(res) == "table" then
                local unwrapped = unwrap_cands(res)
                if has_tree then
                    -- 红线强制：存在词块树时严禁替换或重排 cands[1] 首选对象（含同文本伪造对象）。
                    if orig_top ~= nil and not rawequal(unwrapped[1], orig_top) then
                        if log and log.warning then
                            log.warning(string.format("nova_hooks: blocked '%s' from replacing cands[1] while nova_tree is active", p.id))
                        end
                    else
                        cands = unwrapped
                    end
                elseif p.capabilities and p.capabilities.override_empty_tree then
                    cands = unwrapped
                    orig_top = cands[1]
                else
                    -- 未声明 override_empty_tree 能力时，仅允许保留原首选对象（rawequal）。
                    if orig_top ~= nil and not rawequal(unwrapped[1], orig_top) then
                        if log and log.warning then
                            log.warning(string.format("nova_hooks: blocked '%s' from replacing cands[1] without capability 'override_empty_tree'", p.id))
                        end
                    else
                        cands = unwrapped
                    end
                end
            end
        end
    end

    for _, cand in ipairs(cands) do
        emit_candidate(cand, 0, 0)
    end
end

M.processor = processor
M.translator = translator
M.filter = filter

-- 供非钩子插件（如 punct 的前导键）读设置：manifest settings 默认值 + plugin_settings/<id>.tsv。
-- dir 是插件目录（结尾带不带 / 都行），id 取目录名。返回 { key = value }，读不到就是默认值。
function M.plugin_settings(dir, ctx)
    if type(dir) ~= "string" or dir == "" then return {} end
    local path = dir:match("[/\\]$") and dir or (dir .. "/")
    local id = path:match("([^/\\]+)[/\\]$") or ""
    local meta = parse_manifest_meta(path)
    local values = load_PluginSettings(id, meta.specs, meta.defaults, user_root_dir(ctx))
    -- select 只认 options 里有的值，不然回到默认值。
    for k, spec in pairs(meta.specs) do
        if spec.type == "select" and type(values[k]) == "string" then
            local ok = false
            for item in (spec.options or ""):gmatch("[^|]+") do
                if (item:match("^([^:]*)") or item) == values[k] then ok = true; break end
            end
            if not ok then values[k] = meta.defaults[k] end
        end
    end
    return values
end

return M
