-- nova_dicts -- 词库插件（type: dict，docs/plugins.md）。
--
-- 会话属性 nova_dicts 列出当前启用的词库插件目录（每行一个，以 / 结尾）。
-- 每个插件含 words.tsv：每行 `词<Tab>空格分隔全拼[<Tab>权重]`（ü 写成 v）。
-- 加载时按 nova_quanpin.txt 把全拼转成 Nova 内部自然码，供 nova_sentences.lua 的 words_from 合并进整句解码；
-- 任何打法（全拼、自然码、小鹤、微软、搜狗及其他双拼插件）共用同一份词库插件，开关即时生效，无需重新编译主词库。

local M = {}

local MAX_PER_CODE = 20
local py2zrm = nil
local loaded_stamp = nil
local by_code = {}
local word_set = {}
local has_words = false

local function find_file(name)
    for _, dir in ipairs({ rime_api.get_user_data_dir(), rime_api.get_shared_data_dir() }) do
        local f = io.open(dir .. "/" .. name, "r")
        if f then f:close() return dir .. "/" .. name end
    end
end

local function load_pinyin_map()
    if py2zrm then return py2zrm end
    py2zrm = {}
    local path = find_file("nova_quanpin.txt")
    if not path then return py2zrm end
    for line in io.lines(path) do
        local py, zrm = line:match("^s\t(%S+)\t(%S+)")
        if py and zrm then py2zrm[py] = zrm end
    end
    return py2zrm
end

local function is_en_dict(dir)
    local mf = io.open(dir .. "manifest.yaml", "rb")
    if not mf then return false end
    local text = mf:read("a") or ""
    mf:close()
    for line in text:gsub("\r", ""):gmatch("[^\n]+") do
        local lang = line:match("^lang:%s*['\"]?([%w_-]+)['\"]?")
        if lang then return lang == "en" end
    end
    return false
end

local function load_dir(dir, merged)
    if is_en_dict(dir) then return end
    local f = io.open(dir .. "words.tsv", "r")
    if not f then return end
    local map = load_pinyin_map()
    for line in f:lines() do
        if line ~= "" and line:sub(1, 1) ~= "#" then
            local word, py, w = line:match("^([^\t]+)\t([^\t\r\n]+)\t?(%d*)")
            if word and py then
                local parts, ok = {}, true
                for syl in py:gmatch("%S+") do
                    local code = map[syl]
                    if not code then ok = false; break end
                    parts[#parts + 1] = code
                end
                if ok and #parts > 0 then
                    local key = table.concat(parts)
                    local weight = tonumber(w) or 100
                    local slot = merged[key]
                    if not slot then slot = {}; merged[key] = slot end
                    if not slot[word] or weight > slot[word] then slot[word] = weight end
                end
            end
        end
    end
    f:close()
end

-- 同步当前启用的词库插件；列表或代数变化时重载并返回 true。
function M.sync(ctx)
    local dirs = ctx:get_property("nova_dicts") or ""
    local gen = ctx:get_property("nova_plugins_gen") or ""
    local stamp = gen .. "\n" .. dirs
    if stamp == loaded_stamp then return false end
    loaded_stamp = stamp
    by_code = {}
    word_set = {}
    has_words = false
    if dirs == "" then return true end
    local merged = {}
    for dir in dirs:gmatch("[^\r\n]+") do
        if dir ~= "" then load_dir(dir, merged) end
    end
    for code, slot in pairs(merged) do
        local list = {}
        for word, weight in pairs(slot) do
            list[#list + 1] = { word, weight }
            word_set[word] = true
        end
        table.sort(list, function(a, b) return a[2] > b[2] or (a[2] == b[2] and a[1] < b[1]) end)
        while #list > MAX_PER_CODE do table.remove(list) end
        by_code[code] = list
        has_words = true
    end
    return true
end

function M.has_any()
    return has_words
end

function M.lookup(code)
    return has_words and by_code[code] or nil
end

function M.has_word(word)
    return has_words and word_set[word] == true or false
end

-- tokens[from..to] 中是否有任意连续音节段命中词库插件（命中时走 decode/sentences，让词库词参与首选）。
function M.matches_tokens(tokens, max_len, from, to)
    if not has_words then return false end
    local lim = max_len or 8
    local lo, hi = from or 1, to or #tokens
    for i = lo, hi do
        local zrm = ""
        for j = i, math.min(hi, i + lim - 1) do
            local t = tokens[j]
            if #t < 2 or not t:sub(1, 2):match("^[a-z][a-z]$") then break end
            zrm = zrm .. t:sub(1, 2)
            if by_code[zrm] then return true end
        end
    end
    return false
end

return M
