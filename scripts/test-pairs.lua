-- Run from the repo root: lua scripts/test-pairs.lua (Lua 5.3+).
-- 单字组词（nova_pairs / nova_pairs_filter）：配对和断开的规则、文件、树和候选列表里的位置。
-- librime 的 Context、通知和按键都是桩，只模拟 nova_pairs 用到的那几样。
package.path = "nova-schema/lua/?.lua;" .. package.path
local dir = os.tmpname()
os.remove(dir)
assert(os.execute("mkdir -p '" .. dir .. "'"))
rime_api = { get_user_data_dir = function() return dir end }
log = { error = error }
Candidate = function(kind, a, b, text) return { type = kind, start = a, _end = b, text = text } end

local function notifier()
    local list = {}
    return { connect = function(_, f)
        list[#list + 1] = f
        return { disconnect = function() end }
    end, fire = function(c) for _, f in ipairs(list) do f(c) end end }
end

-- 一个会话：input 是内部的自然码输入，commit(text) 走 commit_notifier 再清空，clear() 只清空。
local function session()
    local ctx = { input = "", options = {}, properties = {} }
    ctx.commit_notifier, ctx.update_notifier = notifier(), notifier()
    function ctx:is_composing() return self.input ~= "" end
    function ctx:get_commit_text() return self.text end
    function ctx:get_option(k) return self.options[k] or false end
    function ctx:get_property(k) return self.properties[k] or "" end
    function ctx:set_property(k, v) self.properties[k] = v end
    function ctx:clear() self.input = ""; self.update_notifier.fire(self) end
    function ctx:type(code) self.input = self.input .. code; self.update_notifier.fire(self) end
    function ctx:commit(text) self.text = text; self.commit_notifier.fire(self); self:clear() end
    local env = { engine = { context = ctx } }
    return ctx, env
end

local pairs_store = require("nova_pairs")
local filter = require("nova_pairs_filter")

local function key(env, code, mods)
    mods = mods or {}
    local k = { keycode = code }
    function k:release() return false end
    function k:ctrl() return mods.ctrl or false end
    function k:alt() return mods.alt or false end
    function k:super() return mods.super or false end
    assert(pairs_store.func(k, env) == 2, "processor must not take keys")
end

-- 打一个音节（逐键过处理器），再上屏 text。
local function type_commit(ctx, env, code, text)
    for i = 1, #code do
        key(env, code:byte(i))
        ctx:type(code:sub(i, i))
    end
    key(env, 0x20)
    ctx:commit(text)
end

local function read_file()
    local f = io.open(dir .. "/nova_pairs.txt")
    local data = f and f:read("a") or ""
    if f then f:close() end
    return data
end

local function reset()
    os.remove(dir .. "/nova_pairs.txt")
    pairs_store.break_chain()
    pairs_store.lookup("zzzz")  -- 不强制重读；put 时会强制重读
end

local n = 0
local function check(cond, msg) assert(cond, msg); n = n + 1 end

local ctx, env = session()
pairs_store.init(env)

-- 1, 3. 两个单字连着上屏，记一次就有。
reset()
type_commit(ctx, env, "xy", "星")
type_commit(ctx, env, "yu", "鱼")
check(read_file() == "xyyu\t星鱼\n", "pair 星鱼 recorded: " .. read_file())
check(pairs_store.lookup("xyyu") == "星鱼", "lookup xyyu")

-- 7. 三个单字只记两两相邻的词。
reset()
type_commit(ctx, env, "uj", "山")
type_commit(ctx, env, "mk", "猫")
type_commit(ctx, env, "xx", "鞋")
check(read_file() == "ujmk\t山猫\nmkxx\t猫鞋\n", "山猫, 猫鞋 only: " .. read_file())

-- 6. 虚词不排除；辅助码不影响编码。
reset()
type_commit(ctx, env, "leLE", "了")
type_commit(ctx, env, "de", "的")
check(read_file() == "lede\t了的\n", "function words kept, aux code stripped: " .. read_file())

-- 2. 断开：标点（上屏的是标点）、回车、方向键、退格、数字、英文模式的字母、Command 组合键、
--    取消输入、换会话。
local breakers = {
    punct = function() ctx:type(","); ctx:commit("，") end,
    enter = function() key(env, 0xff0d) end,
    left = function() key(env, 0xff51) end,
    backspace = function() key(env, 0xff08) end,
    digit = function() key(env, 0x31) end,
    space_idle = function() key(env, 0x20) end,
    ascii_letter = function() ctx.options.ascii_mode = true; key(env, 0x61); ctx.options.ascii_mode = false end,
    cmd_v = function() key(env, 0x76, { super = true }) end,
    ctrl_a = function() key(env, 0x61, { ctrl = true }) end,
    cancel = function() ctx:type("x"); ctx:clear() end,          -- Esc / 删光字母 / 前端换应用时清空
    raw_commit = function() ctx:type("ab"); ctx:clear() end,     -- 绕过 commit_notifier 的 commit_text
    english = function() ctx:type("ok"); ctx:commit("ok") end,
    two_chars = function() ctx:type("xyyu"); ctx:commit("星雨") end,
    abbrev = function() ctx:type("xV"); ctx:commit("想") end,     -- 简拼上屏的单字不知道读音，也断开
}
for name, act in pairs(breakers) do
    reset()
    type_commit(ctx, env, "xy", "星")
    act()
    type_commit(ctx, env, "yu", "鱼")
    check(read_file() == "", "chain should break on " .. name .. ": " .. read_file())
end

-- 断开以后重新开始：断开后的两个单字照常配对。
reset()
type_commit(ctx, env, "xy", "星")
key(env, 0xff0d)
type_commit(ctx, env, "yu", "鱼")
type_commit(ctx, env, "xy", "星")
check(read_file() == "yuxy\t鱼星\n", "chain restarts after break: " .. read_file())

-- 不断开：单按修饰键、隔很久（没有时间判断）、在输入中按方向键/退格（只改输入）。
reset()
type_commit(ctx, env, "xy", "星")
key(env, 0xffe1)  -- Shift_L
key(env, 0xffeb)  -- Super_L
ctx:type("y"); key(env, 0xff51); key(env, 0xff08); ctx:type("u")
key(env, 0x20); ctx:commit("鱼")
check(read_file() == "xyyu\t星鱼\n", "modifiers / in-composition keys do not break: " .. read_file())

-- 换会话（换应用）断开。
reset()
local ctx2, env2 = session()
pairs_store.init(env2)
type_commit(ctx, env, "xy", "星")
type_commit(ctx2, env2, "yu", "鱼")
check(read_file() == "", "session switch breaks: " .. read_file())

-- 4. 只认整段的 4 个字母：简拼（全拼 xy 在内部是 xVyV）、多打、少打都不给。
reset()
type_commit(ctx, env, "xy", "星")
type_commit(ctx, env, "yu", "鱼")
check(pairs_store.lookup("xyyu") == "星鱼", "full syllables offered")
check(pairs_store.lookup("xVyV") == nil, "abbreviated not offered")
check(pairs_store.lookup("xyy") == nil and pairs_store.lookup("xyyuu") == nil, "partial not offered")

-- LRU 上限 2000：最早的掉出去，再记一次移到末尾。
reset()
local letters = "abcdefghijklmnopqrstuvwxyz"
for i = 0, 2000 do
    local code = letters:sub(i % 26 + 1, i % 26 + 1) .. letters:sub(i // 26 % 26 + 1, i // 26 % 26 + 1) .. "ab"
    pairs_store.put(code, utf8.char(0x4e00 + i) .. "一")
end
local count = select(2, read_file():gsub("\n", ""))
check(count == 2000, "capped at 2000, got " .. count)
check(not read_file():find("aaab\t一一", 1, true) and read_file():find("baab\t丁一", 1, true), "oldest dropped")

-- 5. 排第 2 位：树里第一个块的第一个备选，范围 0..整段；候选列表第 2 位。
reset()
type_commit(ctx, env, "xy", "星")
type_commit(ctx, env, "yu", "鱼")
local function run_filter(input, tree, cands)
    ctx.input = input
    ctx.properties.nova_tree = tree
    local seg = { _start = 0, _end = #input, has_tag = function(_, t) return t == "abc" end }
    ctx.composition = { empty = function() return false end, back = function() return seg end }
    local out = {}
    yield = function(c) out[#out + 1] = c.text end
    local list = {}
    for _, t in ipairs(cands) do list[#list + 1] = Candidate("sentence", 0, #input, t) end
    filter.func({ iter = function() local i = 0; return function() i = i + 1; return list[i] end end }, env)
    return out, ctx.properties.nova_tree
end
local out, tree = run_filter("xyyu", "0a0\t0\t4\txyyu\t行于", { "行于", "星雨", "星" })
check(table.concat(out, ",") == "行于,星鱼,星雨,星", "menu #2: " .. table.concat(out, ","))
check(tree == "0oa0\t0\t4\txyyu\t行于\t星鱼\31\31" .. "4\31" .. "0", "tree first alt: " .. tree)
-- 分成两块、别的块有备选：放在第一个块，跨到整段末尾。
out, tree = run_filter("xyyu", "0oua0\t0\t2\txy\t行\t星\31\31" .. "2\n0a0\t2\t4\tyu\t于",
    { "行于", "星鱼" })
check(table.concat(out, ",") == "行于,星鱼", "dedup in menu: " .. table.concat(out, ","))
check(tree == "0oua0\t0\t2\txy\t行\t星鱼\31\31" .. "4\31" .. "0\t星\31\31" .. "2\n0a0\t2\t4\tyu\t于", "split tree: " .. tree)
-- 首选已经是它：不动。
out, tree = run_filter("xyyu", "0wa0\t0\t4\txyyu\t星鱼", { "星鱼", "行于" })
check(table.concat(out, ",") == "星鱼,行于" and tree == "0wa0\t0\t4\txyyu\t星鱼", "already #1 untouched")
-- 用户选过块、有焦点时树不动（候选列表照样第 2 位）。
out, tree = run_filter("xyyu", "1a0\t0\t2\txy\t行\n0fa0\t2\t4\tyu\t于", { "行于" })
check(tree == "1a0\t0\t2\txy\t行\n0fa0\t2\t4\tyu\t于" and out[2] == "星鱼", "chosen/focused tree untouched")
-- 简拼 / 别的输入不给。
out, tree = run_filter("xVyV", "0a0\t0\t4\txVyV\t行于", { "行于" })
check(#out == 1 and tree == "0a0\t0\t4\txVyV\t行于", "abbreviated input: nothing offered")
-- 编号最多 9 个：从后面的块去掉多的。
local alts = {}
for i = 1, 9 do alts[i] = "字" .. i .. "\31\31" .. "4" end
out, tree = run_filter("xyyu", "0oa0\t0\t2\txy\t行\t" .. table.concat(alts, "\t", 1, 2) .. "\n0oa0\t2\t4\tyu\t于\t"
    .. table.concat(alts, "\t", 3, 9), { "行于" })
local labels = 0
for line in tree:gmatch("[^\n]+") do labels = labels + select(2, line:gsub("\t", "")) - 4 end
check(labels == 9 and tree:find("星鱼", 1, true), "label cap 9: " .. labels)

-- 5b. 学到的词（阶段 4a）：nova_sentences 写的 nova_learned_order（`输入<Tab>文字...`，按位置规则排好）里，
-- 首选以外的照顺序放到第 2 位起（树里是第一个块的前几个备选），单字组词排在它们后面。
local function run_learned(input, order, tree, cands)
    ctx.properties.nova_learned_order = order
    local out, t = run_filter(input, tree, cands)
    ctx.properties.nova_learned_order = nil
    return out, t
end
-- 原首选是常用词：它留在第 1 位，学到的从第 2 位起（最近选的在前）。
out, tree = run_learned("ubdk", "ubdk\t收到\t首道\t守道", "0a0\t0\t4\tubdk\t收到", { "收到", "受到", "守道", "首道" })
check(table.concat(out, ",") == "收到,首道,守道,受到", "learned #2..: " .. table.concat(out, ","))
check(tree == "0oa0\t0\t4\tubdk\t收到\t首道\31\31" .. "4\31" .. "0\t守道\31\31" .. "4\31" .. "0", "learned tree alts: " .. tree)
-- 学到的词排第 1 位（原首选不是常用词，nova_sentences 已经换好首选）：原首选紧跟在第 2 位，可以换回去。
out, tree = run_learned("lqrs", "lqrs\t刘荣\t六榕", "0wa0\t0\t4\tlqrs\t刘荣", { "刘荣", "六", "六榕" })
check(table.concat(out, ",") == "刘荣,六榕,六", "learned #1, original #2: " .. table.concat(out, ","))
check(tree == "0woa0\t0\t4\tlqrs\t刘荣\t六榕\31\31" .. "4\31" .. "0", "learned #1 tree: " .. tree)
-- 被退回的排在原首选后面。
out = run_learned("lqrs", "lqrs\t六榕\t刘荣", "0a0\t0\t4\tlqrs\t六榕", { "六榕", "六", "刘荣" })
check(table.concat(out, ",") == "六榕,刘荣,六", "rejected after original: " .. table.concat(out, ","))
-- 单字组词排在学到的词后面；同一个词不出现两次。
reset()
ctx.input = ""
type_commit(ctx, env, "xy", "星")
type_commit(ctx, env, "yu", "鱼")
out, tree = run_learned("xyyu", "xyyu\t行于\t星宇", "0a0\t0\t4\txyyu\t行于", { "行于", "星雨", "星宇" })
check(table.concat(out, ",") == "行于,星宇,星鱼,星雨", "learned before pair: " .. table.concat(out, ","))
check(tree == "0oa0\t0\t4\txyyu\t行于\t星宇\31\31" .. "4\31" .. "0\t星鱼\31\31" .. "4\31" .. "0", "learned then pair in tree: " .. tree)
out = run_learned("xyyu", "xyyu\t行于\t星鱼", "0a0\t0\t4\txyyu\t行于", { "行于", "星雨" })
check(table.concat(out, ",") == "行于,星鱼,星雨", "pair already learned: once: " .. table.concat(out, ","))
-- 反例：属性是别的输入留下的（输入变了），不用。
out, tree = run_learned("xyyu", "ubdk\t收到\t首道", "0a0\t0\t4\txyyu\t行于", { "行于", "星雨" })
check(table.concat(out, ",") == "行于,星鱼,星雨", "stale order ignored: " .. table.concat(out, ","))
-- 反例：只有首选自己（学到的就是首选、没有别的）：什么也不加。
out, tree = run_learned("lqrs", "lqrs\t刘荣", "0wa0\t0\t4\tlqrs\t刘荣", { "刘荣", "六" })
check(table.concat(out, ",") == "刘荣,六" and tree == "0wa0\t0\t4\tlqrs\t刘荣", "only the top: untouched")
-- 反例：首选被 GPT-2 换成了列表里的另一个：列表里其余的照顺序跟在后面（不把首选换回来）。
out = run_learned("ubdk", "ubdk\t收到\t首道", "0a0\t0\t4\tubdk\t受到", { "受到", "收到", "首道" })
check(table.concat(out, ",") == "受到,收到,首道", "top changed upstream: " .. table.concat(out, ","))
-- 用户选过块、有焦点时树不动，候选列表照样从第 2 位起。
out, tree = run_learned("ubdk", "ubdk\t收到\t首道", "1a0\t0\t2\tub\t收\n0fa0\t2\t4\tdk\t到", { "收到", "受到" })
check(tree == "1a0\t0\t2\tub\t收\n0fa0\t2\t4\tdk\t到" and table.concat(out, ",") == "收到,首道,受到",
    "chosen tree untouched, menu still: " .. table.concat(out, ","))
-- 不是整段的段（句子里一段）：不给。
do
    ctx.properties.nova_learned_order = "ubdk\t收到\t首道"
    ctx.input = "ubdk"
    local seg = { _start = 0, _end = 2, has_tag = function(_, t) return t == "abc" end }
    ctx.composition = { empty = function() return false end, back = function() return seg end }
    local got = {}
    yield = function(c) got[#got + 1] = c.text end
    local list = { Candidate("sentence", 0, 2, "收") }
    filter.func({ iter = function() local i = 0; return function() i = i + 1; return list[i] end end }, env)
    ctx.properties.nova_learned_order = nil
    check(table.concat(got, ",") == "收", "partial segment: nothing: " .. table.concat(got, ","))
end

-- 删词（Shift+Delete）用的 remove：删掉以后马上不再给出，同一编码的另一个词补上；删不到时返回 false。
check(pairs_store.remove("xyyu", "星鱼") == true and read_file() == "", "remove 星鱼: " .. read_file())
out, tree = run_filter("xyyu", "0a0\t0\t4\txyyu\t行于", { "行于", "星雨" })
check(table.concat(out, ",") == "行于,星雨" and tree == "0a0\t0\t4\txyyu\t行于", "removed pair not offered")
check(pairs_store.remove("xyyu", "星鱼") == false, "remove again finds nothing")
reset()
pairs_store.put("xyyu", "星雨")
pairs_store.put("xyyu", "星鱼")
check(pairs_store.remove("xyyu", "星鱼") and pairs_store.lookup("xyyu") == "星雨", "remove falls back to the other text")

os.remove(dir .. "/nova_pairs.txt")
os.remove(dir)
print("PASS " .. n .. " nova_pairs checks")
