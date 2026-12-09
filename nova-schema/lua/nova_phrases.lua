-- nova_phrases -- 自定义短语和符号插件的候选。两种候选都以普通列表显示，不进词块树。
--
-- 自定义短语：用户目录下的 nova_phrases.txt，每行 `文字<Tab>编码`，和 Rime 的 custom_phrase.txt 同一格式
-- （第三列权重可有可无，这里不用）。整段输入正好等于某个编码时，短语排在第一位，后面照常是拼音的候选。
-- 编码只能是小写字母。文件改了不用重新部署：打字时最多每 2 秒看一次文件，内容变了就重读。
--
-- 符号插件（type: punct）：每个插件的 symbols.yaml 里 `/分类名: [...]`，按插件设置 lead 用 o 或 / 引导，
-- 如 ofh、/fh。日期时间（orq、osj、oxq）、符号表、表情（obq）在 1.0.6 起都是插件，本体不再内置。
-- o 后面除了 o、u 都不成音节，不会和打字冲突；分类名以 o、u 开头的因此不收。

local ok_en, english = pcall(require, "nova_english")
if not ok_en then english = nil end

local PHRASE_FILE = "nova_phrases.txt"
local CHECK_SECONDS = 2
local WEEKDAYS = { "日", "一", "二", "三", "四", "五", "六" }
local DIGITS = { [0] = "〇", "一", "二", "三", "四", "五", "六", "七", "八", "九" }

-- 2026 → 二〇二六
local function digit_by_digit(number)
    return (tostring(number):gsub("%d", function(d) return DIGITS[tonumber(d)] end))
end

-- 1..99 → 一、十、十一、二十、三十一
local function chinese_number(n)
    if n < 10 then return DIGITS[n] end
    local tens, ones = n // 10, n % 10
    return (tens > 1 and DIGITS[tens] or "") .. "十" .. (ones > 0 and DIGITS[ones] or "")
end

-- { [编码] = { 文字, ... } }，同一编码按文件里的先后排。
local function parse_phrases(content)
    local phrases = {}
    for line in content:gmatch("[^\r\n]+") do
        if line:sub(1, 1) ~= "#" then
            -- 编码后面只能是行尾或下一列：不然 `ab1` 会被当成 `ab`。
            local text, code, rest = line:match("^([^\t]+)\t([a-z]+)(.*)$")
            if text and (rest == "" or rest:match("^%s")) then
                local list = phrases[code]
                if not list then list = {}; phrases[code] = list end
                list[#list + 1] = text
            end
        end
    end
    return phrases
end

local function load_phrases(env)
    local now = os.time()
    local ctx = env.engine and env.engine.context
    local force = ctx and (ctx:get_property("nova_phrases_reload") or "") ~= ""
    if force then ctx:set_property("nova_phrases_reload", "") end
    if not force and env.checked and now - env.checked < CHECK_SECONDS then return end
    env.checked = now
    local file = io.open(env.path, "r")
    local content = file and file:read("a") or ""
    if file then file:close() end
    content = content:gsub("^\xef\xbb\xbf", "")
    if content == env.content then return end
    env.content = content
    env.phrases = parse_phrases(content)
end

local function load_plugin_phrases(env)
    local ctx = env.engine and env.engine.context
    if not ctx then return end
    local dirs = ctx:get_property("nova_phrases_dirs") or ""
    local gen = ctx:get_property("nova_plugins_gen") or ""
    local stamp = gen .. "\n" .. dirs
    if stamp == env.plugin_stamp then return end
    env.plugin_stamp = stamp
    env.plugin_phrases = {}
    if dirs == "" then return end
    for dir in dirs:gmatch("[^\r\n]+") do
        if dir ~= "" then
            local file = io.open(dir .. "phrases.tsv", "r")
            if file then
                local content = file:read("a") or ""
                file:close()
                content = content:gsub("^\xef\xbb\xbf", "")
                for code, list in pairs(parse_phrases(content)) do
                    local dst = env.plugin_phrases[code]
                    if not dst then dst = {}; env.plugin_phrases[code] = dst end
                    for _, text in ipairs(list) do
                        dst[#dst + 1] = text
                    end
                end
            end
        end
    end
end

-- 支持动态模板占位符（供用户自定义短语和 phrase 插件自定义日期/时间/星期格式）：
-- {{date}} (YYYY-MM-DD), {{date_cn}} (YYYY年M月D日), {{time}} (HH:MM), {{time_sec}} (HH:MM:SS),
-- {{weekday}} (星期X), {{year}}, {{month}}, {{day}}, {{timestamp}},
-- {{date_slash}} (YYYY/MM/DD), {{date_compact}} (YYYYMMDD), {{date_md_cn}} (M月D日),
-- {{date_zh}} (二〇二六年十二月九日), {{time_cn}} (H点MM分), {{weekday_short}} (周X)。
-- 可以拼着写，如 "{{date}} {{time}}"、"{{date_cn}} {{weekday}}"。
local function expand_template(text, now)
    if not text:find("{{", 1, true) then return text end
    local t = os.date("*t", now or os.time())
    local w = WEEKDAYS[t.wday] or ""
    local map = {
        date = string.format("%04d-%02d-%02d", t.year, t.month, t.day),
        date_cn = string.format("%d年%d月%d日", t.year, t.month, t.day),
        time = string.format("%02d:%02d", t.hour, t.min),
        time_sec = string.format("%02d:%02d:%02d", t.hour, t.min, t.sec),
        weekday = "星期" .. w,
        year = string.format("%04d", t.year),
        month = string.format("%02d", t.month),
        day = string.format("%02d", t.day),
        timestamp = tostring(now or os.time()),
        date_slash = string.format("%04d/%02d/%02d", t.year, t.month, t.day),
        date_compact = string.format("%04d%02d%02d", t.year, t.month, t.day),
        date_md_cn = string.format("%d月%d日", t.month, t.day),
        date_zh = digit_by_digit(t.year) .. "年" .. chinese_number(t.month) .. "月" .. chinese_number(t.day) .. "日",
        time_cn = string.format("%d点%02d分", t.hour, t.min),
        weekday_short = "周" .. w,
    }
    return (text:gsub("{{([%w_]+)}}", function(k) return map[k] or ("{{" .. k .. "}}") end))
end

local function strip_yaml_comment_safe(line)
    local out = {}
    local quote = nil
    local bracket_depth = 0
    local prev = " "
    local escaped = false
    for i = 1, #line do
        local c = line:sub(i, i)
        if quote then
            -- 双引号里 \" 不结束引号；反斜杠本身原样保留，只记一次（以前会重复成两个）。
            if escaped then
                escaped = false
            elseif c == "\\" and quote == '"' then
                escaped = true
            elseif c == quote then
                quote = nil
            end
        elseif c == '"' or c == "'" then
            quote = c
        elseif c == "[" then
            bracket_depth = bracket_depth + 1
        elseif c == "]" and bracket_depth > 0 then
            bracket_depth = bracket_depth - 1
        elseif c == "#" and bracket_depth == 0 and (prev == " " or prev == "\t" or i == 1) then
            break
        end
        out[#out + 1] = c
        prev = c
    end
    return (table.concat(out):gsub("[ \t]+$", ""))
end

local function unquote_yaml(s)
    s = s:match("^%s*(.-)%s*$") or ""
    if #s >= 2 then
        local f, l = s:sub(1, 1), s:sub(-1, -1)
        if (f == '"' and l == '"') or (f == "'" and l == "'") then
            return s:sub(2, -2)
        end
    end
    return s
end

local function split_yaml_flow_list(inner)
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
            local s = unquote_yaml(table.concat(buf))
            if s ~= "" then items[#items + 1] = s end
            buf = {}
        else
            buf[#buf + 1] = c
        end
    end
    local last = unquote_yaml(table.concat(buf))
    if last ~= "" then items[#items + 1] = last end
    return items
end

-- 插件符号表（type: punct 的 symbols.yaml）。每个插件的前导键看它自己的设置 lead：
--   o（默认）：o 加分类名，如 ofh，和原来一样走拼音那一段；
--   slash：/ 加分类名，如 /fh。/ 不再一按就上屏顿号，由 nova_symbol_lead 先等下一个键。
-- 两种都存进同一张表，键分别是 "o<分类>" 和 "/<分类>"。按 nova_plugins_gen + 目录列表缓存，设置改了 gen 会变。
local hooks_ok, hooks = pcall(require, "nova_hooks")
local SYM = { stamp = nil, codes = {}, slash = {} }

local function plugin_lead(dir, ctx)
    if not hooks_ok or not hooks.plugin_settings then return "o" end
    local ok, values = pcall(hooks.plugin_settings, dir, ctx)
    if ok and type(values) == "table" and values.lead == "slash" then return "slash" end
    return "o"
end

local function load_shared_symbols(ctx)
    local dirs = ctx and ctx:get_property("nova_punct_dirs") or ""
    local gen = ctx and ctx:get_property("nova_plugins_gen") or ""
    local stamp = gen .. "\n" .. dirs
    if stamp == SYM.stamp then return SYM end
    SYM.stamp = stamp
    SYM.codes = {}
    SYM.slash = {}
    if dirs == "" then return SYM end
    for dir in dirs:gmatch("[^\r\n]+") do
        if dir ~= "" then
            local path = dir:match("[/\\]$") and dir or (dir .. "/")
            local prefix = plugin_lead(path, ctx) == "slash" and "/" or "o"
            local f = io.open(path .. "symbols.yaml", "rb")
            if f then
                local content = f:read("a") or ""
                f:close()
                content = content:gsub("^\xef\xbb\xbf", "")
                local cur_code = nil
                local function add(code, text)
                    if text == "" then return end
                    local list = SYM.codes[code]
                    if not list then list = {}; SYM.codes[code] = list end
                    list[#list + 1] = text
                end
                for raw in content:gsub("\r", ""):gmatch("[^\n]+") do
                    local line = strip_yaml_comment_safe(raw)
                    local trimmed = line:match("^%s*(.-)%s*$") or ""
                    if trimmed ~= "" then
                        local indent = #(line:match("^(%s*)") or "")
                        if indent == 0 then
                            cur_code = nil
                            local colon = trimmed:find(":", 1, true)
                            if colon then
                                local key = unquote_yaml(trimmed:sub(1, colon - 1))
                                local val = trimmed:sub(colon + 1):match("^%s*(.-)%s*$") or ""
                                local cat = key:match("^/([a-z]+)$")
                                if cat and #cat <= 16 and not cat:match("^[ou]") then
                                    local code = prefix .. cat
                                    if prefix == "/" then SYM.slash[cat] = true end
                                    if not SYM.codes[code] then SYM.codes[code] = {} end
                                    if val == "" then
                                        cur_code = code
                                    else
                                        local inner = val:match("^%[(.*)%]$")
                                        if inner then
                                            for _, s in ipairs(split_yaml_flow_list(inner)) do add(code, s) end
                                        else
                                            add(code, unquote_yaml(val))
                                        end
                                    end
                                end
                            end
                        elseif cur_code then
                            local item = trimmed:match("^%-%s*(.+)$")
                            if item then add(cur_code, unquote_yaml(item)) end
                        end
                    end
                end
            end
        end
    end
    return SYM
end

local function load_plugin_symbols(env)
    local ctx = env.engine and env.engine.context
    env.plugin_symbols = load_shared_symbols(ctx).codes
end

local function init(env)
    env.path = rime_api.get_user_data_dir() .. "/" .. PHRASE_FILE
    env.phrases = {}
    env.plugin_phrases = {}
    env.plugin_symbols = {}
    env.plugin_stamp = nil
    env.punct_stamp = nil
    load_phrases(env)
    load_plugin_phrases(env)
    load_plugin_symbols(env)
end

-- 插件符号：带 {{模板}} 的（日期时间）排在静态符号前面，不看插件加载顺序。
local function ordered_symbols(list)
    local out = {}
    for _, t in ipairs(list) do if t:find("{{", 1, true) then out[#out + 1] = t end end
    for _, t in ipairs(list) do if not t:find("{{", 1, true) then out[#out + 1] = t end end
    return out
end

local function yield_texts(lists, seg, quality)
    local now = os.time()
    local seen = {}
    for _, texts in ipairs(lists) do
        for _, raw_text in ipairs(texts) do
            local text = expand_template(raw_text, now)
            if not seen[text] then
                seen[text] = true
                local cand = Candidate("nova_phrase", seg.start, seg._end, text, "")
                -- 排在拼音整句前面：候选先比覆盖的长度，再比 quality。
                cand.quality = quality
                yield(cand)
            end
        end
    end
end

local function func(input, seg, env)
    -- / 引导的插件符号：/fh 这类整段由 recognizer 标成 punct。
    if input:sub(1, 1) == "/" and seg:has_tag("punct") then
        load_plugin_symbols(env)
        local list = env.plugin_symbols[input]
        if list then yield_texts({ ordered_symbols(list) }, seg, 1000) end
        return
    end
    if not seg:has_tag("abc") then return end
    load_phrases(env)
    load_plugin_phrases(env)
    load_plugin_symbols(env)
    local plugin_syms = ordered_symbols(env.plugin_symbols[input] or {})
    -- 中英混输开着时，两个字母的英文词（ok、on、of、os）和 off 让给英文，不出 o 引导的符号；
    -- 更长的（osx、otc）照常出符号，英文排在后面。和 1.0.5 内置符号表的规则一样。混输关着时都照常出。
    if english and env.engine.context:get_option("english") and (#input == 2 or input == "off")
       and english.has(input) then
        plugin_syms = {}
    end
    yield_texts({ env.phrases[input] or {}, env.plugin_phrases[input] or {}, plugin_syms }, seg, 1000)
end

-- 给 nova_symbol_lead 用：当前启用的插件里选了 / 引导的分类名集合（{ fh = true, ... }），没有就是空表。
local function slash_categories(ctx)
    return load_shared_symbols(ctx).slash
end

-- 给 nova_quanpin 用：code 是不是某个启用的符号插件 o 引导的编码（如 orq、ofh）。全拼、别家双拼据此整段原样交过来。
local function is_symbol_code(ctx, code)
    return code:sub(1, 1) == "o" and load_shared_symbols(ctx).codes[code] ~= nil
end

return { init = init, func = func, slash_categories = slash_categories, is_symbol_code = is_symbol_code }
