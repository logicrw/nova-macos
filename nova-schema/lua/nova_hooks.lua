-- nova_hooks -- 沙盒化 Lua 钩子插件运行时（type: hook，Plugin API v2）。
--
-- 会话属性 nova_hooks 列出当前启用的钩子插件目录（每行一个，以 / 或 \ 结尾），
-- nova_plugins_gen 变化时热重载（含 manifest.yaml settings 与 plugin_settings/<id>.tsv），无需重启 Rime。
-- 每个插件目录下有 hook.lua，返回包含可选回调的表：
--   on_key(key, ctx)              -> true / kAccepted(1) 吃掉按键；0(kRejected) 拒绝；nil/false/kNoop(2) 放行
--   on_translate(input, seg, ctx) -> 返回候选列表（字符串、{ text, comment, type, ... } 表或 Candidate）
--   on_filter(cands, ctx)         -> 原地修改或返回新的候选列表（此时 nova_tree 已生成，可用 nova.tree 增补备选）
--   on_commit(text, ctx)          -> 上屏通知
--   on_idle(ctx)                  -> 用户停顿打字到达 nova.request_idle(ctx, ms) 时触发，随后自动重跑过滤流水线
--
-- Plugin API v2 暴露只读 nova 表：
--   nova.id, nova.dir, nova.read_file(rel)
--   nova.settings, nova.get_setting(key, fallback)
--   nova.storage.{ get(k), set(k, v), all() }（受配额限制的每插件键值持久化）
--   nova.lookup(zrm_code, limit), nova.lookup_pinyin(pinyin_str, limit)（查主词典与词库插件，单次回调限 64 次）
--   nova.layout(ctx), nova.sp_to_zrm(str, layout_id), nova.sp_initial(ch, layout_id), nova.sp_keys(layout_id)
--   nova.commit_text(text)（在 on_key / on_idle 中直接上屏文本）
--   nova.request_idle(ctx, delay_ms), nova.is_idle(ctx)
--   nova.set_alt_gate({ auto_show = bool, idle_ms = number }), nova.alt_gate_allow(ctx)
--   nova.tree.{ blocks(ctx), add_alts(ctx, block_idx, alts, opts) }
--   nova.now_ms(), nova.random(m, n)
--
-- 沙盒与熔断：
--   - 仅暴露安全标准库副本与只读 nova 表，禁止 os/io/package/debug/require/_G。
--   - 每次调用受 debug.sethook 指令数上限（50,000）与 pcall 保护；超时或报错则记日志并在本代内禁用。

local M = {}

local INSTRUCTION_LIMIT = 50000
local MAX_LOOKUPS_PER_CALL = 64
local STORAGE_MAX_KEYS = 1000
local STORAGE_MAX_VAL_BYTES = 4096
local STORAGE_MAX_TOTAL_BYTES = 65536
local REFRESH_KEY = 0xffd1  -- F20

local kRejected, kAccepted, kNoop = 0, 1, 2

local ok_qp, quanpin = pcall(require, "nova_quanpin")
if not ok_qp then quanpin = nil end
local ok_dicts, dicts = pcall(require, "nova_dicts")
if not ok_dicts then dicts = nil end

local loaded_stamp = nil
local plugins = {}
local active_alt_gate = nil
local active_timed_out = false
local active_engine = nil
local active_ctx = nil
local active_translator = nil
local active_lookup_count = 0
local rng_seeded = false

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

local function parse_manifest_settings(dir)
    local f = io.open(dir .. "manifest.yaml", "rb")
    if not f then return {}, {} end
    local text = f:read("a") or ""
    f:close()
    local specs, defaults = {}, {}
    local in_settings = false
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
                    in_settings = (k == "settings" and v == "")
                else
                    in_settings = false
                end
            elseif #lead == 2 and in_settings then
                local colon = body:find(":", 1, true)
                if colon then
                    local skey = unquote(body:sub(1, colon - 1))
                    local map = parse_inline_map(body:sub(colon + 1))
                    if skey ~= "" and map and map.type then
                        specs[skey] = map
                        if map.type == "bool" then
                            defaults[skey] = (map.default == "true")
                        elseif map.type == "slider" then
                            defaults[skey] = tonumber(map.default) or 0
                        elseif map.type == "select" then
                            defaults[skey] = map.default or ""
                        end
                    end
                end
            end
        end
    end
    return specs, defaults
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

local function tree_blocks(ctx)
    local c = ctx or active_ctx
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
    local c = ctx or active_ctx
    if not c or not c.get_property or type(new_alts) ~= "table" or #new_alts == 0 then
        return false
    end
    local raw = c:get_property("nova_tree") or ""
    if raw == "" or raw == "\n" then return false end
    local lines = split_str(raw, "\n")
    local idx = tonumber(block_idx) or #lines
    if idx < 1 or idx > #lines then return false end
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
        -- 若当前没有任何焦点块，给目标块加上 o 标记使其备选直接带数字标号展示。
        local any_focus = false
        for _, ln in ipairs(lines) do
            local fl = ln:match("^([^\t]*)") or ""
            local fh = fl:match("^([^a]*)") or fl
            if fh:find("f", 1, true) then any_focus = true; break end
        end
        if not any_focus then
            head = head .. "o"
            fields[1] = head .. tail
        end
    end
    lines[idx] = table.concat(fields, "\t")
    c:set_property("nova_tree", table.concat(lines, "\n"))
    return true
end

local function ensure_translator(env)
    if active_translator then return active_translator end
    if env and env.engine and Component and Component.Translator then
        local ok, tr = pcall(Component.Translator, env.engine, "", "script_translator@translator")
        if ok and tr then
            active_translator = tr
            return tr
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

    local tr = active_translator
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
        },
        __newindex = function() error("nova.tree is read-only", 2) end,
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
        lookup = do_lookup,
        lookup_pinyin = function(py, limit)
            if not quanpin or not quanpin.pinyin_to_zrm then return {} end
            local zrm = quanpin.pinyin_to_zrm(py)
            if not zrm then return {} end
            return do_lookup(zrm, limit)
        end,
        layout = function(ctx)
            local c = ctx or active_ctx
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
        end,
        sp_to_zrm = function(pair_or_str, layout_id)
            if not quanpin or not quanpin.sp_pair_to_zrm then return nil end
            local lid = layout_id
            if not lid and quanpin.active_layout then lid = quanpin.active_layout(active_ctx) end
            return quanpin.sp_pair_to_zrm(pair_or_str, lid)
        end,
        sp_initial = function(ch, layout_id)
            if not quanpin or not quanpin.sp_initial_to_zrm then return nil end
            local lid = layout_id
            if not lid and quanpin.active_layout then lid = quanpin.active_layout(active_ctx) end
            return quanpin.sp_initial_to_zrm(ch, lid)
        end,
        sp_keys = function(layout_id)
            if not quanpin or not quanpin.sp_keys_copy then return {} end
            local lid = layout_id
            if not lid and quanpin.active_layout then lid = quanpin.active_layout(active_ctx) end
            return quanpin.sp_keys_copy(lid)
        end,
        commit_text = function(text)
            if type(text) ~= "string" or text == "" or not active_engine or not active_engine.commit_text then
                return false
            end
            active_engine:commit_text(text)
            return true
        end,
        request_idle = function(ctx, delay_ms)
            local c = ctx or active_ctx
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
            local c = ctx or active_ctx
            if not c or not c.get_property or not c.input or c.input == "" then return false end
            return (c:get_property("nova_idle_state") or "") == c.input
        end,
        set_alt_gate = function(opts)
            if opts == nil then
                if active_alt_gate and active_alt_gate.plugin == plugin then
                    active_alt_gate = nil
                end
                return true
            end
            if type(opts) ~= "table" then return false end
            local auto_show = opts.auto_show ~= false
            local idle_ms = math.floor(tonumber(opts.idle_ms) or 0)
            if idle_ms < 0 then idle_ms = 0 end
            if idle_ms > 10000 then idle_ms = 10000 end
            active_alt_gate = {
                plugin = plugin,
                auto_show = auto_show,
                idle_ms = idle_ms,
            }
            return true
        end,
        alt_gate_allow = function(ctx)
            local c = ctx or active_ctx
            if not c or not c.input or c.input == "" then return false end
            if c.get_property and (c:get_property("nova_cursor") or "") ~= "" then
                return true
            end
            local gate = active_alt_gate
            if not gate or (gate.plugin and gate.plugin.disabled) then
                return true
            end
            if not gate.auto_show then
                return false
            end
            if gate.idle_ms <= 0 then
                return true
            end
            if c.get_property and (c:get_property("nova_idle_state") or "") == c.input then
                return true
            end
            if c.set_property then
                local ms = gate.idle_ms < 50 and 50 or gate.idle_ms
                local cur = tonumber(c:get_property("nova_idle_ms") or "")
                if not cur or ms < cur then
                    c:set_property("nova_idle_ms", tostring(ms))
                end
            end
            return false
        end,
        tree = tree_proxy,
        now_ms = function()
            return math.floor(os.clock() * 1000)
        end,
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
        if not res[1] and active_timed_out then
            error(res[2], 0)
        end
        return table.unpack(res)
    end

    local function safe_xpcall(f, msgh, ...)
        local res = { xpcall(f, msgh, ...) }
        if not res[1] and active_timed_out then
            error(res[2], 0)
        end
        return table.unpack(res)
    end

    local safe_math = copy_table(math)
    if safe_math then
        safe_math.randomseed = nil
    end

    return {
        math = safe_math,
        string = copy_table(string),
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
    active_lookup_count = 0
    local prev_hook, prev_mask, prev_count = debug.gethook()
    local function timeout_hook()
        active_timed_out = true
        error("hook instruction limit exceeded (" .. INSTRUCTION_LIMIT .. ")", 2)
    end
    debug.sethook(timeout_hook, "", INSTRUCTION_LIMIT)
    local ok, r1, r2 = pcall(fn, ...)
    if prev_hook then
        debug.sethook(prev_hook, prev_mask, prev_count)
    else
        debug.sethook()
    end
    local timed_out = active_timed_out
    active_timed_out = false
    if timed_out then
        ok = false
        r1 = "hook instruction limit exceeded (" .. INSTRUCTION_LIMIT .. ")"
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

local function plugin_id_from_dir(dir)
    local trimmed = dir:gsub("[/\\]+$", "")
    return trimmed:match("([^/\\]+)$") or trimmed
end

local function load_plugin(raw_dir, ctx)
    local dir = raw_dir:match("[/\\]$") and raw_dir or (raw_dir .. "/")
    local path = dir .. "hook.lua"
    local f = io.open(path, "rb")
    if not f then return nil end
    local code = f:read("a")
    f:close()

    local id = plugin_id_from_dir(dir)
    local specs, defaults = parse_manifest_settings(dir)
    local settings = load_PluginSettings(id, specs, defaults, user_root_dir(ctx))
    local plugin = { id = id, dir = dir, hooks = nil, disabled = false, settings = settings }

    active_ctx = ctx
    local env = make_sandbox_env(plugin)
    local chunk, load_err = load(code, "@" .. path, "t", env)
    if not chunk then
        plugin.disabled = true
        if log and log.error then
            log.error(string.format("nova_hooks: failed to load '%s': %s", id, tostring(load_err)))
        end
        return nil
    end

    local ok, hooks = call_sandboxed(plugin, "load", chunk)
    if not ok or type(hooks) ~= "table" then
        if ok and log and log.error then
            log.error(string.format("nova_hooks: '%s' hook.lua must return a table", id))
        end
        return nil
    end
    plugin.hooks = hooks
    return plugin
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
    active_alt_gate = nil
    if dirs == "" then return true end
    if quanpin and quanpin.active_layout then
        pcall(quanpin.active_layout, ctx)
    end
    for dir in dirs:gmatch("[^\r\n]+") do
        if dir ~= "" then
            local p = load_plugin(dir, ctx)
            if p then
                plugins[#plugins + 1] = p
            end
        end
    end
    return true
end

function M._plugins()
    return plugins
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
    ensure_translator(env)
    local ctx = env.engine and env.engine.context
    if ctx and ctx.commit_notifier then
        env.commit_conn = ctx.commit_notifier:connect(function(c)
            active_engine = env.engine
            active_ctx = c
            M.sync(c)
            if c.set_property then
                c:set_property("nova_idle_ms", "")
                c:set_property("nova_idle_state", "")
                c:set_property("nova_idle_fired", "")
            end
            if #plugins == 0 then return end
            local text = c:get_commit_text()
            for _, p in ipairs(plugins) do
                if not p.disabled and type(p.hooks.on_commit) == "function" then
                    call_sandboxed(p, "on_commit", p.hooks.on_commit, text, c)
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
end

function processor.func(key, env)
    local ctx = env.engine.context
    active_engine = env.engine
    active_ctx = ctx
    ensure_translator(env)
    M.sync(ctx)

    -- 处理前端停顿计时器触发的 F20 刷新（nova_idle_fired == "1"）。
    if key.keycode == REFRESH_KEY and ctx.get_property and (ctx:get_property("nova_idle_fired") or "") == "1" then
        ctx:set_property("nova_idle_fired", "")
        ctx:set_property("nova_idle_ms", "")
        local inp = ctx.input or ""
        if inp == "" then return kAccepted end
        ctx:set_property("nova_idle_state", inp)
        for _, p in ipairs(plugins) do
            if not p.disabled and type(p.hooks.on_idle) == "function" then
                call_sandboxed(p, "on_idle", p.hooks.on_idle, ctx)
            end
        end
        if ctx.refresh_non_confirmed_composition then
            ctx:refresh_non_confirmed_composition()
        end
        return kAccepted
    end

    if #plugins == 0 then return kNoop end

    local is_release = key.release and key:release() or false
    if not is_release and key.keycode ~= REFRESH_KEY and ctx.set_property then
        ctx:set_property("nova_idle_ms", "")
        ctx:set_property("nova_idle_state", "")
    end

    for _, p in ipairs(plugins) do
        if not p.disabled and type(p.hooks.on_key) == "function" then
            local ok, res = call_sandboxed(p, "on_key", p.hooks.on_key, key, ctx)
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
    ensure_translator(env)
end

function translator.func(input, seg, env)
    local ctx = env.engine.context
    active_engine = env.engine
    active_ctx = ctx
    ensure_translator(env)
    M.sync(ctx)
    if #plugins == 0 then return end
    for _, p in ipairs(plugins) do
        if not p.disabled and type(p.hooks.on_translate) == "function" then
            local ok, res = call_sandboxed(p, "on_translate", p.hooks.on_translate, input, seg, ctx)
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
    ensure_translator(env)
end

function filter.func(translation, env)
    local ctx = env.engine.context
    active_engine = env.engine
    active_ctx = ctx
    ensure_translator(env)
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

    for _, p in ipairs(plugins) do
        if not p.disabled and type(p.hooks.on_filter) == "function" then
            local ok, res = call_sandboxed(p, "on_filter", p.hooks.on_filter, cands, ctx)
            if ok and type(res) == "table" then
                cands = res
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

return M
