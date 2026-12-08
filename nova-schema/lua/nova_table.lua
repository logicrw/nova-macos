-- nova_table -- 通用形码整句输入（五笔 86 等 type: table 插件，docs/plugins.md）。
--
-- 只在会话属性 nova_layout_type == "table" 时工作，其余打法（双拼、全拼）完全放行。
-- 插件只含数据（manifest.yaml + table.tsv）；词频与字对统计直接复用共享目录的 nova_lexicon.txt；
-- 整句候选交给下游 nova_lm_filter 用已加载的同一个 GPT-2 模型重排。
--
-- 交互：
--   - 字母表内按键连续输入，按 max_code_len（默认 4）自动切块；
--   - delimiter（默认 ;）显式断短码（如 q;shsvny;）；非组词状态下按 ; 照常上屏分号；
--   - 大写字母（如 RCC、V2）直接混输英文缩写；反引号 `...` 括起任意小写/带空格英文；
--   - 单块且有重码时走普通候选列表，数字键直接选词上屏；多块时输出 nova_tree 词块树；
--   - Tab / Shift+Tab 在词块间移动焦点，焦点内按 1–9 选词并记住偏好（nova_table_choices.tsv），Esc 退焦点；
--   - , / . 先提交当前整句再出标点。

local M = {}

local PLUGIN_DIR = "plugins/"
local CHOICES_FILE = "nova_table_choices.tsv"
local MAX_CHOICES_SAVED = 2000
local SEP = string.char(31)

local stats_loaded = false
local wordfreq, pairfreq = {}, {}

-- 按插件缓存：{ id, stamp, max_len, alpha, delim, delim_byte, lexicon, prefix, learned, option_cache, repairs, repair_count }
local cache = {}
local active_state = nil

local function find_file(name)
    for _, dir in ipairs({ rime_api.get_user_data_dir(), rime_api.get_shared_data_dir() }) do
        local f = io.open(dir .. "/" .. name, "r")
        if f then f:close() return dir .. "/" .. name end
    end
end

local function load_stats()
    if stats_loaded then return end
    stats_loaded = true
    local path = find_file("nova_lexicon.txt")
    if not path then return end
    for line in io.lines(path) do
        if line:sub(1, 1) ~= "#" then
            local word, cnt = line:match("^([^\t]+)\t(%d+)")
            if word and cnt then
                local n = tonumber(cnt)
                local len = utf8.len(word)
                if len then
                    if len == 1 or n >= 2 then wordfreq[word] = n end
                    if len >= 2 then
                        local prev
                        for _, cp in utf8.codes(word) do
                            local ch = utf8.char(cp)
                            if prev then
                                local k = prev .. ch
                                pairfreq[k] = (pairfreq[k] or 0) + n
                            end
                            prev = ch
                        end
                    end
                end
            end
        end
    end
end

local function add_unique(index, code, text)
    local list = index[code]
    if not list then list = {}; index[code] = list end
    for i = 1, #list do if list[i] == text then return end end
    list[#list + 1] = text
end

local function parse_manifest_meta(dir)
    local max_len, alpha, delim = 4, "abcdefghijklmnopqrstuvwxy", ";"
    local f = io.open(dir .. "manifest.yaml", "r")
    if not f then return max_len, alpha, delim end
    for line in f:lines() do
        local k, v = line:match("^([a-z_]+):%s*(.-)%s*$")
        if k and v then
            v = v:gsub("%s+#.*$", ""):gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
            if k == "max_code_len" then
                local n = tonumber(v)
                if n and n >= 1 and n <= 6 then max_len = n end
            elseif k == "alphabet" and v:match("^[a-z]+$") then
                alpha = v
            elseif k == "delimiter" and #v == 1 then
                delim = v
            end
        end
    end
    f:close()
    return max_len, alpha, delim
end

local function load_choices(id)
    local learned = {}
    local path = rime_api.get_user_data_dir() .. "/" .. CHOICES_FILE
    local f = io.open(path, "r")
    if not f then return learned end
    for line in f:lines() do
        local pid, code, text, cnt = line:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t(%d+)$")
        if pid == id and code and text then
            learned[code .. "\t" .. text] = (learned[code .. "\t" .. text] or 0) + (tonumber(cnt) or 1)
        end
    end
    f:close()
    return learned
end

local function save_choices(id, learned)
    local path = rime_api.get_user_data_dir() .. "/" .. CHOICES_FILE
    local kept = {}
    local f = io.open(path, "r")
    if f then
        for line in f:lines() do
            local pid = line:match("^([^\t]+)\t")
            if pid and pid ~= id then kept[#kept + 1] = line end
        end
        f:close()
    end
    local own = {}
    for k, cnt in pairs(learned) do
        own[#own + 1] = { k = k, cnt = cnt }
    end
    if #own > MAX_CHOICES_SAVED then
        table.sort(own, function(a, b) return a.cnt > b.cnt end)
        while #own > MAX_CHOICES_SAVED do table.remove(own) end
    end
    for _, item in ipairs(own) do
        kept[#kept + 1] = id .. "\t" .. item.k .. "\t" .. item.cnt
    end
    local out = io.open(path, "w")
    if out then
        for _, line in ipairs(kept) do out:write(line, "\n") end
        out:close()
    end
end

local function state_for(ctx)
    if ctx:get_property("nova_layout_type") ~= "table" then return nil end
    local id = ctx:get_property("nova_layout") or ""
    if id == "" then return nil end
    local gen = ctx:get_property("nova_plugins_gen") or ""
    local hint = ctx:get_property("nova_layout_dir") or ""
    local stamp = gen .. "|" .. hint
    local st = cache[id]
    if st and st.stamp == stamp then return st end
    load_stats()
    local dir = hint ~= "" and hint or nil
    local f = dir and io.open(dir .. "table.tsv", "r")
    if not f then
        local found = find_file(PLUGIN_DIR .. id .. "/table.tsv")
        if found then
            dir = found:sub(1, -#"table.tsv" - 1)
            f = io.open(found, "r")
        end
    end
    if not f then
        log.error("nova_table: plugin " .. id .. " table.tsv not found")
        return nil
    end
    local max_len, alpha, delim = parse_manifest_meta(dir)
    local alpha_set = {}
    for i = 1, #alpha do alpha_set[alpha:byte(i)] = true end
    local lexicon, prefix = {}, {}
    for line in f:lines() do
        local code, text = line:match("^([^\t]+)\t([^\r\n]+)$")
        if code and text and #code <= max_len then
            add_unique(lexicon, code, text)
            if #code > 2 and utf8.len(text) == 1 then
                add_unique(prefix, code:sub(1, 2), text)
            end
        end
    end
    f:close()
    st = {
        id = id,
        stamp = stamp,
        max_len = max_len,
        alpha = alpha,
        alpha_set = alpha_set,
        delim = delim,
        delim_byte = delim:byte(1),
        lexicon = lexicon,
        prefix = prefix,
        learned = load_choices(id),
        option_cache = {},
        repairs = {},
        repair_count = 0,
    }
    cache[id] = st
    active_state = st
    return st
end

local function options(st, code, marked)
    local key = code .. (marked and st.delim or "")
    if st.option_cache[key] then return st.option_cache[key] end
    local result, seen = {}, {}
    local function append(list, completion)
        if not list then return end
        for i, text in ipairs(list) do
            if not seen[text] then
                seen[text] = true
                local count = st.learned[code .. "\t" .. text] or 0
                local prior = 0.46 * math.log(1 + (wordfreq[text] or 0))
                    - (completion and 1.05 or 0.9 * math.log(i))
                    + 1.4 * math.log(1 + count)
                result[#result + 1] = { text = text, prior = prior, order = #result + 1 }
            end
        end
    end
    append(st.lexicon[code], false)
    if marked and #code == 2 then append(st.prefix[code], true) end
    table.sort(result, function(a, b)
        return a.prior > b.prior or (a.prior == b.prior and a.order < b.order)
    end)
    st.option_cache[key] = result
    return result
end

local function repair(st, code)
    if st.repairs[code] then return st.repairs[code] end
    local found, seen = {}, {}
    local function consider(key)
        if #key < 2 or #key > st.max_len or not st.lexicon[key] or seen[key] then return end
        seen[key] = true
        for _, v in ipairs(options(st, key, false)) do
            found[#found + 1] = { text = v.text, prior = v.prior - 2.5, order = #found + 1, fix = key }
        end
    end
    for i = 1, #code + 1 do
        local left, right = code:sub(1, i - 1), code:sub(i)
        if #code < st.max_len then
            for j = 1, #st.alpha do consider(left .. st.alpha:sub(j, j) .. right) end
        end
        if i <= #code then
            if #code >= 3 then consider(left .. right:sub(2)) end
            for j = 1, #st.alpha do consider(left .. st.alpha:sub(j, j) .. right:sub(2)) end
        end
    end
    table.sort(found, function(a, b) return a.prior > b.prior or (a.prior == b.prior and a.order < b.order) end)
    local unique, used = {}, {}
    for _, v in ipairs(found) do
        if not used[v.text] then unique[#unique + 1] = v; used[v.text] = true end
        if #unique == 12 then break end
    end
    if st.repair_count >= 256 then st.repairs = {}; st.repair_count = 0 end
    st.repairs[code] = unique
    st.repair_count = st.repair_count + 1
    return unique
end

local function is_alpha_or_delim(st, s)
    for i = 1, #s do
        local b = s:byte(i)
        if not st.alpha_set[b] and b ~= st.delim_byte then return false end
    end
    return #s > 0
end

local function append_codes(st, out, run, offset)
    local i = 1
    while i <= #run do
        if run:byte(i) == st.delim_byte then
            i = i + 1
        else
            local j = i
            while j <= #run and run:byte(j) ~= st.delim_byte do j = j + 1 end
            local seg_run = run:sub(i, j - 1)
            local has_delim = j <= #run and run:byte(j) == st.delim_byte
            local pos = 1
            while pos <= #seg_run do
                local n = math.min(st.max_len, #seg_run - pos + 1)
                local code = seg_run:sub(pos, pos + n - 1)
                if #seg_run - pos + 1 == st.max_len + 1 and not st.lexicon[code] then
                    local extra = seg_run:sub(pos)
                    if #repair(st, extra) > 0 then n, code = st.max_len + 1, extra end
                end
                local marked = has_delim and pos + n > #seg_run
                local choices = options(st, code, marked)
                if #choices == 0 then choices = repair(st, code) end
                if #choices == 0 then return false end
                local first = offset + (i - 1) + (pos - 1)
                out[#out + 1] = {
                    code = code,
                    first = first,
                    last = first + n + (marked and 1 or 0),
                    choices = choices,
                }
                pos = pos + n
            end
            i = has_delim and j + 1 or j
        end
    end
    return true
end

local function blocks(st, input)
    local out, pos = {}, 1
    while pos <= #input do
        local c = input:sub(pos, pos)
        if c == "`" or c:match("[A-Z]") then
            local first, stop, nextpos
            if c == "`" then
                first = pos + 1
                stop = input:find("`", first, true) or (#input + 1)
                nextpos = stop + 1
            else
                first = pos
                stop = input:find("[^A-Z0-9]", pos + 1) or (#input + 1)
                nextpos = stop
            end
            if first < stop then
                local text = input:sub(first, stop - 1)
                out[#out + 1] = {
                    literal = true,
                    code = text,
                    first = first - 1,
                    last = stop - 1,
                    choices = { { text = text, prior = 0 } },
                }
            end
            pos = nextpos
        else
            local stop = input:find("[`A-Z]", pos + 1) or (#input + 1)
            local run = input:sub(pos, stop - 1)
            if not is_alpha_or_delim(st, run) or not append_codes(st, out, run, pos - 1) then return nil end
            pos = stop
        end
    end
    return out
end

local function rank(paths)
    table.sort(paths, function(a, b) return a.score > b.score or (a.score == b.score and a.order < b.order) end)
end

local function extend(paths, block, pin)
    local nextpaths, seen = {}, {}
    for _, path in ipairs(paths) do
        for i, v in ipairs(block.choices) do
            if i > 12 and not pin then break end
            if not pin or pin == v.text then
                local text = path.text .. v.text
                if not seen[text] then
                    seen[text] = true
                    local first = v.text:sub(1, (utf8.offset(v.text, 2) or (#v.text + 1)) - 1)
                    local len_v = utf8.len(v.text) or 1
                    local weight = (path.long or len_v > 1) and 0.36 or 0.95
                    local count = pairfreq[path.last .. first] or 0
                    local bonus = weight * math.log(1 + count)
                    local words = { table.unpack(path.words) }
                    words[#words + 1] = v.text
                    nextpaths[#nextpaths + 1] = {
                        text = text,
                        words = words,
                        order = #nextpaths + 1,
                        last = v.text:sub(utf8.offset(v.text, -1) or 1),
                        long = len_v > 1,
                        score = path.score + v.prior + bonus,
                        fixed = path.fixed or v.fix,
                    }
                end
                if pin then break end
            end
        end
    end
    rank(nextpaths)
    while #nextpaths > 12 do table.remove(nextpaths) end
    return nextpaths
end

local function pins(ctx)
    local p = {}
    for first, code, text in (ctx:get_property("nova_table_pins") or ""):gmatch("(%d+):([a-z]+):([^\n]+)") do
        p[tonumber(first)] = { code = code, text = text }
    end
    return p
end

local function save_pins(ctx, p)
    local lines = {}
    for first, v in pairs(p) do lines[#lines + 1] = first .. ":" .. v.code .. ":" .. v.text end
    ctx:set_property("nova_table_pins", table.concat(lines, "\n"))
end

local function get_focus(ctx)
    return tonumber(ctx:get_property("nova_table_focus")) or 0
end

local function clear_state(ctx)
    ctx:set_property("nova_table_focus", "")
    ctx:set_property("nova_table_pins", "")
    ctx:set_property("nova_table_words", "")
    ctx:set_property("nova_tree", "")
    ctx:set_property("nova_tree_input", "")
end

local function build_tree(groups, words, chosen, focus)
    local lines = {}
    for i, b in ipairs(groups) do
        local pin = chosen[b.first]
        local locked = pin and pin.code == b.code and pin.text == words[i]
        local single_alts = #groups == 1 and focus == 0 and not b.literal and not locked and #b.choices > 1
        local flags = locked and "1" or "0"
        if i == focus then
            flags = flags .. "f"
        elseif single_alts then
            flags = flags .. "o"
        elseif not locked and b.choices[1].fix then
            flags = flags .. "u"
        end
        flags = flags .. "a0"
        local fields = { flags, tostring(b.first), tostring(b.last), b.code, words[i] .. SEP }
        if i == focus and not b.literal then
            for j = 1, math.min(9, #b.choices) do
                fields[#fields + 1] = table.concat({ b.choices[j].text, "", b.last, b.first }, SEP)
            end
        elseif single_alts then
            -- 单块重码留在词块树里以概览备选（o）展示，数字键 1..9 直接选对应备选上屏，
            -- 避免在普通候选列表和词块树两种面板形态间来回跳动（nova-windows#23）。
            local added = 0
            for j = 1, #b.choices do
                if b.choices[j].text ~= words[i] then
                    added = added + 1
                    fields[#fields + 1] = table.concat({ b.choices[j].text, "", b.last, b.first }, SEP)
                    if added >= 6 then break end
                end
            end
        end
        lines[i] = table.concat(fields, "\t")
    end
    return table.concat(lines, "\n")
end

-- Segmentor: 形码模式下把整段编码标成 nova_table，不进拼音 script_translator。
function M.seg(segmentation, env)
    local ctx = env.engine.context
    local st = state_for(ctx)
    if not st then return true end
    local input = segmentation.input
    local start = segmentation:get_current_start_position()
    if start >= #input then return true end
    local rest = input:sub(start + 1)
    local first_b = rest:byte(1)
    if st.alpha_set[first_b] or first_b == 96 or (first_b >= 65 and first_b <= 90) then
        local seg = Segment(start, #input)
        seg.tags = Set { "nova_table" }
        segmentation:add_segment(seg)
        return false
    end
    return true
end

local hotkeys = require("nova_hotkeys")

local function idle_toggle_allowed(key)
    return (key.keycode >= 0xffbe and key.keycode <= 0xffc9)
        or (key:ctrl() and key:alt())
        or (key:ctrl() and key:shift())
        or (key:alt() and key:shift())
end

-- Processor: 处理形码按键、分号断码、英文混输与 Tab 选词块。
function M.keys(key, env)
    if key:release() or key:super() then return 2 end
    local ctx = env.engine.context
    local st = state_for(ctx)
    if not st then return 2 end

    -- 支持 keymap 插件自定义动作（中英/标点/全角切换、上屏、焦点切换、选字、删词、Home/End、循环备选、翻页），在形码模式下全部生效。
    local hk_act, hk_step = hotkeys.action(key, ctx)
    if hk_act == "toggle_ascii" and (ctx:is_composing() or idle_toggle_allowed(key)) then
        ctx:set_option("ascii_mode", not ctx:get_option("ascii_mode"))
        return 1
    elseif hk_act == "toggle_punct" and (ctx:is_composing() or idle_toggle_allowed(key)) then
        ctx:set_option("ascii_punct", not ctx:get_option("ascii_punct"))
        return 1
    elseif hk_act == "toggle_full_shape" and (ctx:is_composing() or idle_toggle_allowed(key)) then
        ctx:set_option("full_shape", not ctx:get_option("full_shape"))
        return 1
    elseif hk_act and ctx:is_composing() and not ctx:get_option("ascii_mode") then
        local raw_cur = ctx.input
        local groups = blocks(st, raw_cur)
        local focus_cur = get_focus(ctx)
        if hk_act == "commit" then
            ctx:commit()
            return 1
        elseif hk_act == "backspace" or hk_act == "delete_char" or hk_act == "cancel" then
            -- 编辑动作（emacs 键位插件）：补发退格、Delete、Esc，由形码自己的删法处理。
            local names = { backspace = "BackSpace", delete_char = "Delete", cancel = "Escape" }
            env.engine:process_key(KeyEvent(names[hk_act]))
            return 1
        elseif hk_act == "kill_line" or hk_act == "kill_block" or hk_act == "transpose" then
            -- 形码按码长切字，没有拼音光标和词块编辑；吞掉，免得 Ctrl/Alt 组合键漏给应用。
            return 1
        elseif hk_act == "home" then
            ctx:set_property("nova_table_focus", "")
            ctx.caret_pos = 0
            ctx:refresh_non_confirmed_composition()
            return 1
        elseif hk_act == "end" then
            ctx:set_property("nova_table_focus", "")
            ctx.caret_pos = #raw_cur
            ctx:refresh_non_confirmed_composition()
            return 1
        elseif hk_act == "focus" and groups and #groups > 0 then
            local backwards = (hk_step or 1) < 0
            local f = focus_cur == 0 and (backwards and #groups or 1) or ((focus_cur - 1 + (backwards and -1 or 1)) % #groups + 1)
            local start_f = f
            while groups[f].literal do
                f = (f - 1 + (backwards and -1 or 1)) % #groups + 1
                if f == start_f then return 1 end
            end
            ctx:set_property("nova_table_focus", tostring(f))
            ctx:refresh_non_confirmed_composition()
            return 1
        elseif hk_act == "page" then
            local open = ctx:get_property("nova_list") == raw_cur
            if (hk_step or 1) > 0 and not open then
                ctx:set_property("nova_list", raw_cur)
                return 1
            elseif (hk_step or 1) < 0 and open then
                ctx:set_property("nova_list", "")
                return 1
            end
            return 2
        elseif hk_act == "select_char" and groups and #groups > 0 then
            local target = (focus_cur > 0 and groups[focus_cur]) or groups[1]
            local text = target and target.choices and target.choices[1] and target.choices[1].text or target.text
            if text and text ~= "" then
                local ch
                if (hk_step or 1) < 0 then
                    local next_off = utf8.offset(text, 2)
                    ch = next_off and text:sub(1, next_off - 1) or text
                else
                    local last_off = utf8.offset(text, -1)
                    ch = last_off and text:sub(last_off) or text
                end
                if ch and ch ~= "" then
                    env.engine:commit_text(ch)
                    ctx:clear()
                    return 1
                end
            end
        elseif hk_act == "select_num" and groups and #groups > 0 and hk_step and hk_step >= 1 and hk_step <= 9 then
            if focus_cur > 0 then
                local b = groups[focus_cur]
                local selected = b and b.choices and b.choices[hk_step]
                if selected then
                    local p = pins(ctx)
                    p[b.first] = { code = b.code, text = selected.text }
                    save_pins(ctx, p)
                    local id_key = b.code .. "\t" .. selected.text
                    st.learned[id_key] = (st.learned[id_key] or 0) + 1
                    st.option_cache[b.code] = nil
                    st.option_cache[b.code .. st.delim] = nil
                    save_choices(st.id, st.learned)
                end
                ctx:set_property("nova_table_focus", "")
                ctx:refresh_non_confirmed_composition()
                return 1
            elseif #groups == 1 and not groups[1].literal and #groups[1].choices > 1 then
                local b = groups[1]
                local selected = b.choices[hk_step + 1]
                if selected then
                    local id_key = b.code .. "\t" .. selected.text
                    st.learned[id_key] = (st.learned[id_key] or 0) + 1
                    st.option_cache[b.code] = nil
                    st.option_cache[b.code .. st.delim] = nil
                    save_choices(st.id, st.learned)
                    env.engine:commit_text(selected.text)
                    ctx:clear()
                end
                return 1
            end
        elseif hk_act == "cycle_alt" and groups and focus_cur > 0 then
            local b = groups[focus_cur]
            if b and b.choices and #b.choices > 1 then
                local p = pins(ctx)
                local cur_text = (p[b.first] and p[b.first].text) or b.choices[1].text
                local cur_i = 1
                for idx, ch in ipairs(b.choices) do
                    if ch.text == cur_text then cur_i = idx; break end
                end
                local next_i = (cur_i - 1 + ((hk_step or 1) < 0 and -1 or 1)) % #b.choices + 1
                p[b.first] = { code = b.code, text = b.choices[next_i].text }
                save_pins(ctx, p)
                ctx:refresh_non_confirmed_composition()
                return 1
            end
        elseif hk_act == "delete_word" and groups and #groups > 0 then
            local b = (focus_cur > 0 and groups[focus_cur]) or groups[1]
            if b and b.choices and b.choices[1] then
                local p = pins(ctx)
                local target_text = (p[b.first] and p[b.first].code == b.code and p[b.first].text) or b.choices[1].text
                local id_key = b.code .. "\t" .. target_text
                local changed = false
                if st.learned[id_key] then
                    st.learned[id_key] = nil
                    st.option_cache[b.code] = nil
                    st.option_cache[b.code .. st.delim] = nil
                    save_choices(st.id, st.learned)
                    changed = true
                end
                if p[b.first] then
                    p[b.first] = nil
                    save_pins(ctx, p)
                    changed = true
                end
                if changed then
                    ctx:refresh_non_confirmed_composition()
                end
                return 1
            end
        end
    end

    if key:ctrl() or key:alt() then return 2 end
    if ctx:get_option("ascii_mode") then return 2 end

    local k = key.keycode
    local raw = ctx.input
    local mixed = raw:find("[`A-Z]") ~= nil
    local before = raw:sub(1, ctx.caret_pos)
    local _, markers = before:gsub("`", "")
    local inside = markers % 2 == 1

    if ctx.caret_pos < #raw or k == 0xff08 or k == 0xffff then
        local limit = ctx.caret_pos - (k == 0xff08 and 1 or 0)
        local p = pins(ctx)
        local dirty = false
        for first, v in pairs(p) do
            if first + #v.code > limit then p[first] = nil; dirty = true end
        end
        if dirty then save_pins(ctx, p) end
    end

    local can_start = raw == "" or mixed or is_alpha_or_delim(st, raw)
    local capital = k >= 65 and k <= 90
    local digit = k >= 48 and k <= 57 and get_focus(ctx) == 0 and before:match("[A-Z][A-Z0-9]*$") ~= nil
    if (can_start and (k == 96 or capital or digit)) or (inside and k >= 32 and k <= 126) then
        ctx:set_property("nova_table_focus", "")
        ctx:push_input(string.char(k))
        return 1
    end

    if not ctx:is_composing() then
        if k == st.delim_byte and not key:shift() then
            env.engine:commit_text(ctx:get_option("ascii_punct") and st.delim or (st.delim == ";" and "；" or st.delim))
            return 1
        end
        if st.alpha_set[k] then
            ctx:push_input(string.char(k))
            return 1
        end
        return 2
    end

    if not mixed and not is_alpha_or_delim(st, raw) then return 2 end

    local focus = get_focus(ctx)
    -- 单块重码概览备选（o）：数字键 1..9 直接选对应备选上屏并记住偏好（nova-windows#23）。
    -- 若用户已按 = 打开普通候选列表，交给默认 selector 选列表项。
    if focus == 0 and k >= 49 and k <= 57 and ctx:get_property("nova_list") ~= ctx.input then
        local groups = blocks(st, raw)
        if groups and #groups == 1 and not groups[1].literal and #groups[1].choices > 1 then
            local b = groups[1]
            local selected = b.choices[k - 48 + 1]
            if selected then
                local id_key = b.code .. "\t" .. selected.text
                st.learned[id_key] = (st.learned[id_key] or 0) + 1
                st.option_cache[b.code] = nil
                st.option_cache[b.code .. st.delim] = nil
                st.repairs = {}
                st.repair_count = 0
                save_choices(st.id, st.learned)
                env.engine:commit_text(selected.text)
                ctx:clear()
            end
            return 1
        end
    end
    if k == 0xff09 or k == 0xfe20 or focus > 0 then
        local groups = blocks(st, raw)
        if not groups or #groups == 0 then return 2 end
        if k == 0xff09 or k == 0xfe20 then
            local backwards = key:shift() or k == 0xfe20
            if focus == 0 then focus = backwards and #groups or 1
            else focus = (focus - 1 + (backwards and -1 or 1)) % #groups + 1 end
            local start = focus
            while groups[focus].literal do
                focus = (focus - 1 + (backwards and -1 or 1)) % #groups + 1
                if focus == start then return 1 end
            end
            ctx:set_property("nova_table_focus", tostring(focus))
            ctx:refresh_non_confirmed_composition()
            return 1
        end
        if focus > 0 then
            local b = groups[focus]
            if k >= 49 and k <= 57 and b then
                local selected = b.choices[k - 48]
                if selected then
                    local p = pins(ctx)
                    p[b.first] = { code = b.code, text = selected.text }
                    save_pins(ctx, p)
                    local id_key = b.code .. "\t" .. selected.text
                    st.learned[id_key] = (st.learned[id_key] or 0) + 1
                    st.option_cache[b.code] = nil
                    st.option_cache[b.code .. st.delim] = nil
                    st.repairs = {}
                    st.repair_count = 0
                    save_choices(st.id, st.learned)
                end
                ctx:set_property("nova_table_focus", "")
                ctx:refresh_non_confirmed_composition()
                return 1
            end
            ctx:set_property("nova_table_focus", "")
            ctx:refresh_non_confirmed_composition()
            if k == 0xff1b then return 1 end
        end
    end

    if k == st.delim_byte then
        if raw:sub(-1) ~= st.delim then ctx:push_input(st.delim) end
        return 1
    end
    if st.alpha_set[k] then
        ctx:push_input(string.char(k))
        return 1
    end
    -- 逗号、句号先上屏当前整句，再由标点处理器出标点。
    if k == 44 or k == 46 then
        if ctx:get_selected_candidate() then ctx:commit() end
    end
    return 2
end

function M.init(env)
    env.update = env.engine.context.update_notifier:connect(function(ctx)
        if not ctx:is_composing() and ctx:get_property("nova_layout_type") == "table" then
            clear_state(ctx)
        end
    end)
end

function M.fini(env)
    if env.update then env.update:disconnect() end
end

-- Translator: 切块 + 词频/字对 beam 搜索，写 nova_tree 与候选词块表给 nova_lm_filter 重排。
function M.func(input, seg, env)
    if not seg:has_tag("nova_table") then return end
    local ctx = env.engine.context
    local st = state_for(ctx)
    if not st then return end
    local groups = blocks(st, input)
    if not groups or #groups == 0 then return end
    local chosen = pins(ctx)
    local focus = get_focus(ctx)

    local current, previous, same = {}, env.previous or {}, true
    if env.previous_id ~= st.id then previous, same = {}, false end
    local paths = { { text = "", last = "", words = {}, score = 0, order = 0 } }
    for i, b in ipairs(groups) do
        local selected = chosen[b.first]
        local pin = selected and selected.code == b.code and selected.text or nil
        local old = previous[i]
        same = same and old and old.options == b.choices and old.pin == pin
        paths = same and old.paths or extend(paths, b, pin)
        current[i] = { options = b.choices, pin = pin, paths = paths }
    end
    env.previous = current
    env.previous_id = st.id

    local tree = build_tree(groups, paths[1].words, chosen, focus)
    ctx:set_property("nova_tree", tree)
    ctx:set_property("nova_tree_input", ctx.input)

    if focus > 0 and groups[focus] then
        ctx:set_property("nova_table_words", "")
        local b = groups[focus]
        for i = 1, math.min(9, #b.choices) do
            local opt = b.choices[i]
            local c = Candidate("nova_table_local", seg._start, seg._end, opt.text, "〔" .. b.code .. "〕")
            c.preedit = input
            yield(c)
        end
        return
    end

    -- 供 nova_lm_filter 重排后按块更新树：每条候选一行，Tab 分隔各块文字。
    -- 单块时不交给 LM 重排，保持概览备选编号与 b.choices 一致。
    local limit = math.min(#groups == 1 and 9 or 5, #paths)
    if #groups > 1 then
        local word_lines = {}
        for i = 1, limit do
            word_lines[i] = table.concat(paths[i].words, "\t")
        end
        ctx:set_property("nova_table_words", table.concat(word_lines, "\n"))
    else
        ctx:set_property("nova_table_words", "")
    end

    local _, markers = input:gsub("`", "")
    local cand_type = #groups == 1 and "nova_table_single" or "nova_table"
    for i = 1, limit do
        local path = paths[i]
        local hint = markers % 2 == 1 and "英文 · 再按 ` 返回" or (path.fixed and ("纠 " .. path.fixed) or "")
        local c = Candidate(cand_type, seg._start, seg._end, path.text, hint)
        c.preedit = input
        yield(c)
    end
end

return M
