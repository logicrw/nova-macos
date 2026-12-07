-- Run from the repo root: lua scripts/test-english.lua (Lua 5.3+).
-- Uses the real quanpin table and English dictionaries. Rime's translator is a
-- stub: this checks English routing and preservation of the upstream Chinese tree.
package.path = "nova-schema/lua/?.lua;" .. package.path
rime_api = { get_user_data_dir = function() return "nova-schema" end,
             get_shared_data_dir = function() return "nova-schema" end }
log = { error = error }
Segment = function(a, b) return { _start = a, _end = b } end
Set = function(t) return t end
Candidate = function(kind, a, b, text) return { type = kind, _start = a, _end = b, text = text } end
local function stream(candidates)
    return { iter = function() local i = 0; return function() i = i + 1; return candidates[i] end end }
end
local q = require("nova_quanpin")
q._load()
local english = require("nova_english")
local context = { options = { quanpin = true, english = true }, properties = {} }
function context:get_option(k) return self.options[k] or false end
function context:get_property(k) return self.properties[k] end
function context:set_property(k, v) self.properties[k] = v end
local seg
context.composition = { empty = function() return false end, back = function() return seg end }
local translations = { woys = "我用", vege = "这个", wode = "我的", lldkle = "来到了", mytmkl = "明天开",
                       xxdlma = "写代码", hfhk = "很好", yhhlzlma = "洋还在吗", yh = "洋", hlzl = "还在", ma = "吗",
                       wozlys = "我在用", wozl = "我在", ys = "用" }
local word_types = { yh = "table", hlzl = "table", ma = "table", woys = "table", vege = "table",
                     wode = "table", lldkle = "table", mytmkl = "table", xxdlma = "table", hfhk = "table",
                     wozl = "table", ys = "table" }
local alt_list = { yh = { "洋", "扬", "阳" }, ys = { "用", "拥" } }
Component = { Translator = function() return { query = function(_, code)
    if alt_list[code] then
        local cands = {}
        for _, txt in ipairs(alt_list[code]) do
            cands[#cands + 1] = { text = txt, _end = #code, type = word_types[code] or "sentence" }
        end
        return stream(cands)
    end
    return stream({ { text = translations[code] or "中文", _end = #code, type = word_types[code] or "sentence" } })
end } end }
local env = { engine = { context = context } }
english.init(env)
local n = 0
local function run(raw, expected, fuzzy, tree)
    context.options.fuzzy_zcs, context.options.fuzzy_nasal = fuzzy, fuzzy
    local units = q._tokenize(raw, "", false, "quanpin", fuzzy and { zcs = true, nasal = true } or nil)
    local code = ""
    for _, u in ipairs(units) do code = code .. u.code end
    context.input = code
    seg = { _start = 0, _end = #code, has_tag = function(_, tag) return tag == "abc" end }
    context.properties = { nova_qp_raw = raw, nova_tree = tree or "0\n0\n" }
    local original = context.properties.nova_tree
    local candidates = {}
    yield = function(c) candidates[#candidates + 1] = c end
    english.func(stream({ Candidate("sentence", 0, #code, "保留中文树") }), env)
    assert(candidates[1].text == (expected or "保留中文树"), raw .. ": " .. candidates[1].text)
    if not expected then assert(context.properties.nova_tree == original, raw .. ": tree overwritten") end
    n = n + 1
end
for _, raw in ipairs { "fnag", "bifnagshuo", "fnagfa", "zhegefnag", "zhegefnagfa", "zhegezhognwen",
    "shagnhai", "xniagfa", "chnagjian", "gognzuo", "zhegeshagnwu", "qingwnebifnagshuo",
    "fnagzhogn", "fnagshagnzhogn", "fnagzhognshagnchnag", "fnagf", "zhegefnagf", "beij" } do run(raw) end
for _, raw in ipairs { "zuang", "suang", "zhegezuang", "zhegesuang", "zuangsuang", "zuangsuangzuang" } do run(raw, nil, true) end
for _, raw in ipairs { "python", "wifi", "because", "pyth" } do run(raw, raw) end
for raw, text in pairs { woyongpythonxiedaima = "我用python写代码", zhegeprompthenhao = "这个prompt很好",
    wodeiphone = "我的iphone", laidaoletokyo = "来到了tokyo", mingtiankaimeeting = "明天开meeting",
    zhegeqwerty = "这个qwerty", zhegegguf = "这个gguf", woyongvllm = "我用vllm", zhegepytorch = "这个pytorch" } do run(raw, text) end
run("make", nil, false, "0")
run("yigen")
run("lianggen")
run("suoyin")
run("namen")
run("meeting", "meeting", false, "0\n0\n0")
run("python", nil, false, "1\tuser-chosen")
-- 日期（#40 osj：recognizer 先处理 j 时 nova_qp_raw 仍是 os，seg 同时带 abc 和 date 标签）和符号表（osx）不被英文抢首位。
do
    context.input = "osj"
    seg = { _start = 0, _end = 3, has_tag = function(_, tag) return tag == "abc" or tag == "date" end }
    context.properties = { nova_qp_raw = "os", nova_tree = "" }
    local candidates = {}
    yield = function(c) candidates[#candidates + 1] = c end
    english.func(stream({ Candidate("date", 0, 3, "12:34") }), env)
    assert(candidates[1].text == "12:34", "osj date: " .. candidates[1].text)
    assert(context.properties.nova_tree == "", "osj date: tree overwritten")
    n = n + 1
end
do
    context.input = "osx"
    seg = { _start = 0, _end = 3, has_tag = function(_, tag) return tag == "abc" end }
    context.properties = { nova_qp_raw = "osx", nova_tree = "" }
    local candidates = {}
    yield = function(c) candidates[#candidates + 1] = c end
    english.func(stream({ Candidate("nova_phrase", 0, 3, "±") }), env)
    assert(candidates[1].text == "±", "osx symbol: " .. candidates[1].text)
    assert(context.properties.nova_tree == "", "osx symbol: tree overwritten")
    n = n + 1
end
context.options.english = false
run("python")
context.options.english = true

-- 回归测试（nova-windows#27）：中英混输必须保留多词块树，不可压成单一整块，
-- 句首/句中/句末出现英文时中文段仍可聚焦、切分与改字。
local function parse_lines(tree)
    local out = {}
    for line in (tree or ""):gmatch("[^\n]+") do
        local f = {}
        for v in line:gmatch("[^\t]+") do f[#f + 1] = v end
        out[#out + 1] = { flags = f[1], from = tonumber(f[2]), to = tonumber(f[3]),
                          text = (f[5] or ""):match("^([^\31]*)"), raw = line, fields = f }
    end
    return out
end

-- 1. 句首英文：theyanghaizaima -> the | 洋 | 还在 | 吗，聚焦「洋」时能展开「扬」「阳」备选
do
    local raw = "theyanghaizaima"
    local units = q._tokenize(raw, "", false, "quanpin")
    local code = ""
    for _, u in ipairs(units) do code = code .. u.code end
    context.input = code
    seg = { _start = 0, _end = #code, has_tag = function(_, tag) return tag == "abc" end }
    -- 聚焦在「洋」（偏移 4..6，光标在 6）
    context.properties = { nova_qp_raw = raw, nova_tree = "0a0\t0\t" .. #code .. "\t" .. code .. "\t保留中文树\31",
                           nova_cursor = "6" }
    local candidates = {}
    yield = function(c) candidates[#candidates + 1] = c end
    english.func(stream({ Candidate("sentence", 0, #code, "保留中文树") }), env)
    assert(candidates[1].text == "the洋还在吗", "theyanghaizaima top: " .. candidates[1].text)
    local blks = parse_lines(context.properties.nova_tree)
    assert(#blks >= 3, "theyanghaizaima should be multi-block, got " .. #blks)
    assert(blks[1].text == "the" and blks[1].flags:find("e", 1, true), "block 1 should be English 'the'")
    assert(blks[2].text == "洋" and blks[2].flags:find("f", 1, true), "block 2 should be focused '洋'")
    assert((context.properties.nova_focus_alts or ""):find("扬", 1, true), "focused '洋' should offer '扬'")
    n = n + 1
end

-- 2. 句末英文：wozaiyonggithub -> 复用上游中文词块「我在」「用」+ 末尾独立英文块「github」
do
    local raw = "wozaiyonggithub"
    local units = q._tokenize(raw, "", false, "quanpin")
    local code = ""
    for _, u in ipairs(units) do code = code .. u.code end
    context.input = code
    seg = { _start = 0, _end = #code, has_tag = function(_, tag) return tag == "abc" end }
    local upstream = table.concat({
        "0a0\t0\t4\twozl\t我在\31",
        "0a0\t4\t6\tys\t用\31",
        "0a0\t6\t" .. #code .. "\t" .. code:sub(7) .. "\t乱码\31",
    }, "\n")
    context.properties = { nova_qp_raw = raw, nova_tree = upstream }
    local candidates = {}
    yield = function(c) candidates[#candidates + 1] = c end
    english.func(stream({ Candidate("sentence", 0, #code, "我在用乱码") }), env)
    assert(candidates[1].text == "我在用github", "wozaiyonggithub top: " .. candidates[1].text)
    local blks = parse_lines(context.properties.nova_tree)
    assert(#blks == 3, "wozaiyonggithub should have 3 blocks, got " .. #blks)
    assert(blks[1].text == "我在" and blks[2].text == "用" and blks[3].text == "github",
           "unexpected blocks: " .. blks[1].text .. "|" .. blks[2].text .. "|" .. blks[3].text)
    assert(blks[3].flags:find("e", 1, true), "trailing github should carry 'e' flag")
    n = n + 1
end

-- 3. 句中英文：woyongpythonxiedaima -> 我用 | python | 写代码
do
    local raw = "woyongpythonxiedaima"
    local units = q._tokenize(raw, "", false, "quanpin")
    local code = ""
    for _, u in ipairs(units) do code = code .. u.code end
    context.input = code
    seg = { _start = 0, _end = #code, has_tag = function(_, tag) return tag == "abc" end }
    context.properties = { nova_qp_raw = raw, nova_tree = "0\n0\n" }
    local candidates = {}
    yield = function(c) candidates[#candidates + 1] = c end
    english.func(stream({ Candidate("sentence", 0, #code, "保留中文树") }), env)
    assert(candidates[1].text == "我用python写代码", "woyongpythonxiedaima top: " .. candidates[1].text)
    local blks = parse_lines(context.properties.nova_tree)
    assert(#blks == 3 and blks[1].text == "我用" and blks[2].text == "python" and blks[3].text == "写代码",
           "woyongpythonxiedaima should have 3 blocks")
    n = n + 1
end

print("PASS " .. n .. " English routing/tree regression cases")
