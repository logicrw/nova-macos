-- Run from the repo root: lua scripts/test-learning-policy.lua (Lua 5.3+).
-- 学词策略（nova_learn_policy）的单测：不加载任何 rime 桩，直接喂事件记录，断言动作表（含先后）和状态查询的调用。
-- 规则照 nova_learn_policy 文件头的七条（和 scripts/test-learning.lua 钉的一样），换规则时先改这里。
-- 最后一节直接调 nova_tree_keys 的事件组装（events），也不需要桩：只用普通的表当 ctx。
package.path = "nova-schema/lua/?.lua;" .. package.path
local policy = require("nova_learn_policy")

local n = 0
local function check(cond, msg)
    if not cond then error(msg, 2) end
    n = n + 1
end

local function show(v, indent)
    indent = indent or ""
    if type(v) ~= "table" then return type(v) == "string" and string.format("%q", v) or tostring(v) end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b)
        if type(a) == type(b) then return a < b end
        return type(a) == "number"
    end)
    local lines = {}
    for _, k in ipairs(keys) do
        lines[#lines + 1] = indent .. "  " .. tostring(k) .. " = " .. show(v[k], indent .. "  ")
    end
    return "{\n" .. table.concat(lines, "\n") .. "\n" .. indent .. "}"
end

local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do
        if not same(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end

local function eq(got, want, msg)
    if not same(got, want) then
        error(msg .. "\n  got:  " .. show(got) .. "\n  want: " .. show(want), 2)
    end
    n = n + 1
end

-- 状态查询：nova_learned 里有哪些词（写成「编码 文字」），哪些是常用词（写成「!文字」）；
-- 记下每次问了什么（learned 写成「编码 文字」，common 写成「common 文字」）。
local function state(...)
    local set, commons, asked = {}, {}, {}
    for _, word in ipairs({ ... }) do
        if word:sub(1, 1) == "!" then commons[word:sub(2)] = true else set[word] = true end
    end
    return { learned = function(code, text)
        asked[#asked + 1] = code .. " " .. text
        return set[code .. " " .. text] == true
    end, common = function(text)
        asked[#asked + 1] = "common " .. text
        return commons[text] == true
    end }, asked
end

-- 期望的动作。
local function put(l, lt, r, rt) return { op = "put_bound", left = l, ltext = lt, right = r, rtext = rt } end
local function drop(l, r) return { op = "drop_bound", left = l, right = r } end
-- 学到的词记进 nova_learned（阶段 4a 起不写用户词库，也没有「2 字换词选满 2 次」）。
local function learn(code, text) return { op = "learn", code = code, text = text } end
local function guard(...) return { op = "guard", actions = { ... } } end
local function select(text, missing) return { op = "select", text = text, missing = missing } end
-- 退回：原字标成被退回（阶段 3 是撤回：删 picked、nova_words、用户词库）。
local function reject(code, text) return { op = "reject", code = code, text = text } end
local function unlearn(code, text) return { op = "unlearn", code = code, text = text } end

-- 事件。块写成 { from, to, 文字, 标记, 原来显示的字 }，标记里 c 是选过、a 是打过辅助码、t 是打错键、
-- k 是 [ 留下的（树上标成选过，但不是用户选的字）。原来显示的字（replaced）只有用户选词时整块换过的块才有。
local function blocks_of(input, list)
    local out = {}
    for _, b in ipairs(list) do
        local flags = b[4] or ""
        out[#out + 1] = { code = policy.code_of(input, b[1], b[2]), text = b[3], from = b[1], to = b[2],
                          chosen = flags:find("c", 1, true) ~= nil, aux = flags:find("a", 1, true) ~= nil,
                          typo = flags:find("t", 1, true) ~= nil, kept = flags:find("k", 1, true) ~= nil,
                          replaced = b[5] }
    end
    return out
end
local function commit(input, text, list, resized, used)
    return { kind = "commit", text = text, input = input, blocks = blocks_of(input, list),
             resized = resized or {}, used = used or {} }
end
-- chosen：用户选的备选（选词）；false 是空格上屏的两条路（末尾半个音节、打错键的尾巴）。
local function alternative(input, text, replaced, list, resized, used, chosen)
    local event = commit(input, text, list, resized, used)
    event.kind, event.code, event.replaced = "alternative", policy.code_of(input, 0, #input), replaced
    event.chosen = chosen ~= false
    return event
end

-- code_of
eq(policy.code_of("gvABdhannq", 0, 6), "gvdh", "code_of 去掉辅助码")
eq(policy.code_of("gvAdhannq", 5, 9), "annq", "code_of 从中间起")
eq(policy.code_of("gVdh", 0, 4), "", "code_of 简拼是空")
eq(policy.code_of("gvdhx", 0, 5), "", "code_of 末尾半个音节是空")
eq(policy.code_of("gvdhx", 0, 4), "gvdh", "code_of 不含半个音节")

-- 1. 普通上屏，没改过任何块：什么都不学，也不问状态。
do
    local st, asked = state()
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档" }, { 4, 8, "按钮" } }), st), {}, "1 什么都不学")
    eq(asked, {}, "1 不问 learned")
end

-- 2. 选过的 2 字词（没有换词记录）：只记成学到的词，不记边界（规则 1）。
eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c" }, { 4, 8, "按钮" } }), state()),
    { guard(learn("gvdh", "归档")) }, "2a 不带右邻块")
eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档" }, { 4, 8, "按钮", "c" } }), state()),
    { guard(learn("annq", "按钮")) }, "2b 不带左邻块")
eq(policy.decide(commit("xmuiqi", "显示器", { { 0, 6, "显示器", "c" } }), state()),
    { guard(learn("xmuiqi", "显示器")) }, "2c 3 个音节不拆")
eq(policy.decide(commit("vfjytjzo", "震惊瘫坐", { { 0, 8, "震惊瘫坐", "c" } }), state()),
    { guard(learn("vfjytjzo", "震惊瘫坐")) }, "2c 4 个音节不拆")
eq(policy.decide(commit("gvdhannqfhzl", "归档按钮放在", { { 0, 12, "归档按钮放在", "c" } }), state()),
    { guard(learn("gvdhannqfhzl", "归档按钮放在")) }, "2c 6 个音节")
eq(policy.decide(commit("gvdh", "归档", { { 0, 4, "归档", "c" } }), state()),
    { guard(learn("gvdh", "归档")) }, "2d 2 个音节没有邻块：只写词")

-- 3. 单独一个单音节的选过的块（两边都不是选过的块）：不学，也不记边界（规则 1、3）。
eq(policy.decide(commit("lqannq", "刘按钮", { { 0, 2, "刘", "c" }, { 2, 6, "按钮" } }), state()), {}, "3a 单字 + 右邻 2 音节")
eq(policy.decide(commit("like", "立刻", { { 0, 2, "立", "c" }, { 2, 4, "刻" } }), state()), {}, "3b 单字 + 右邻 1 音节")
eq(policy.decide(commit("likeuo", "李克说", { { 0, 2, "李" }, { 2, 4, "克", "c" }, { 4, 6, "说" } }), state()), {},
    "3 单字在中间")

-- 4. 相邻选过的块里有单音节块：整串拼成一个词（规则 3）。
eq(policy.decide(commit("likeuo", "李克说", { { 0, 2, "李", "c" }, { 2, 4, "克", "c" }, { 4, 6, "说" } }), state()),
    { guard(learn("like", "李克")) }, "4 单字拼成一段")
eq(policy.decide(commit("likeuo", "李克说", { { 0, 2, "李", "c" }, { 2, 4, "克", "c" }, { 4, 6, "说", "c" } }), state()),
    { guard(learn("likeuo", "李克说")) }, "4 三个单字")
eq(policy.decide(commit("gvdhlq", "归档刘", { { 0, 4, "归档", "c" }, { 4, 6, "刘", "c" } }), state()),
    { guard(learn("gvdhlq", "归档刘")) }, "4 2 个音节的块连着单字：也拼")
eq(policy.decide(commit("gvdhannqfhzlgv", "归档按钮放在归",
    { { 0, 4, "归档", "c" }, { 4, 8, "按钮", "c" }, { 8, 12, "放在", "c" }, { 12, 14, "归", "c" } }), state()), {},
    "4 拼起来超过 6 个音节：整串不学")
-- 全是 2 个音节以上：各块各自学，不拼；6 个音节的上限只管拼出来的词。
eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c" }, { 4, 8, "按钮", "c" } }), state()),
    { guard(learn("gvdh", "归档"), learn("annq", "按钮")) }, "4 全是 2 个音节：各写各的")
eq(policy.decide(commit("gvdhannqfhzlxmui", "归档按钮放在显示",
    { { 0, 4, "归档", "c" }, { 4, 8, "按钮", "c" }, { 8, 12, "放在", "c" }, { 12, 16, "显示", "c" } }), state()),
    { guard(learn("gvdh", "归档"), learn("annq", "按钮"), learn("fhzl", "放在"), learn("xmui", "显示")) },
    "4 全是 2 个音节、合计超过 6 个：照样各写各的")

-- 5. 打过辅助码的块（没选过）同选过；和选过的块相邻时照规则 3。
eq(policy.decide(commit("gvAdhannq", "归档按钮", { { 0, 5, "归档", "a" }, { 5, 9, "按钮" } }), state()),
    { guard(learn("gvdh", "归档")) }, "5 打过辅助码")
eq(policy.decide(commit("gvAdhannq", "归档按钮", { { 0, 5, "归档", "a" }, { 5, 9, "按钮", "c" } }), state()),
    { guard(learn("gvdh", "归档"), learn("annq", "按钮")) }, "5 辅助码块和选过的块：全是 2 个音节，各写各的")

-- 6. 不学：打错键的块、简拼、字数对不上、超过 6 个音节。
eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "ct" }, { 4, 8, "按钮" } }), state()), {}, "6 打错键")
eq(policy.decide(commit("gVdhannq", "归档按钮", { { 0, 4, "归档", "c" }, { 4, 8, "按钮" } }), state()), {}, "6 简拼")
eq(policy.decide(commit("gvdhannq", "归按钮", { { 0, 4, "归", "c" }, { 4, 8, "按钮" } }), state()), {}, "6 字数对不上")
eq(policy.decide(commit("gvdhannqfhzlgv", "归档按钮放在归", { { 0, 14, "归档按钮放在归", "c" } }), state()), {},
    "6 超过 6 个音节")
-- 选过的块连着一块打错键的：整串都不学。
eq(policy.decide(commit("gvdhxq", "归档xq", { { 0, 4, "归档", "c" }, { 4, 6, "xq", "ct" } }), state()), {},
    "6 连着打错键的块")
-- 一串全是 2 个音节的块、其中一块是简拼或打错键：整串都不学（排除条件照整串算，保守）。
eq(policy.decide(commit("gvdhaVnq", "归档按钮", { { 0, 4, "归档", "c" }, { 4, 8, "按钮", "c" } }), state()), {},
    "6 一串里有简拼")
eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c" }, { 4, 8, "按钮", "ct" } }), state()), {},
    "6 一串里有打错键的块")
-- 右邻块打错键：2 个音节、3 个音节都只写词。
eq(policy.decide(commit("lqgvdhxq", "刘归档xq", { { 0, 2, "刘" }, { 2, 6, "归档", "c" }, { 6, 8, "xq", "t" } }), state()),
    { guard(learn("gvdh", "归档")) }, "6b 右邻打错键、2 个音节")
eq(policy.decide(commit("xmuiqixq", "显示器xq", { { 0, 6, "显示器", "c" }, { 6, 8, "xq", "t" } }), state()),
    { guard(learn("xmuiqi", "显示器")) }, "6c 右邻打错键、3 个音节")
-- 左邻块是简拼：不影响。
eq(policy.decide(commit("gVannq", "归按钮", { { 0, 2, "归" }, { 2, 6, "按钮", "c" } }), state()),
    { guard(learn("annq", "按钮")) }, "6 左邻简拼")

-- 7. 上屏文字和树对不上：什么都不做；对得上是指以树上的字结尾；没有段时也不做。
do
    local resized, used = { { at = 4, prefix = "gvdhan" } }, { { at = 4, left = "gvdh", right = "annq" } }
    eq(policy.decide(commit("gvdhannq", "鬼当按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮" } }, resized, used),
        state("gvdh 鬼当")), {}, "7 对不上（换词也不退回）")
    eq(policy.decide(commit("gvdhannq", "前面归档按钮", { { 0, 4, "归档", "c" }, { 4, 8, "按钮" } }), state()),
        { guard(learn("gvdh", "归档")) }, "7b 以树上的字结尾")
    local event = commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c" }, { 4, 8, "按钮" } }, resized, used)
    event.input = nil
    eq(policy.decide(event, state()), {}, "7c 没有段")
    eq(policy.decide(commit("", "归档", {}), state()), {}, "7d 树是空的")
end

-- 规则 2：[ 留下的部分（kept）不是用户选的字，不学词，只学边界；打过辅助码的照学。
do
    local resized = { { at = 4, prefix = "vfjytj" } }
    eq(policy.decide(commit("vfjytjzo", "震惊瘫坐", { { 0, 4, "震惊", "ck" }, { 4, 8, "瘫坐" } }, resized), state()),
        { guard(put("vfjy", "震惊", "tjzo", "瘫坐")) }, "R2 [ 留下的：只学边界")
    eq(policy.decide(commit("vfjytjzo", "震惊瘫坐", { { 0, 4, "震惊", "ck" }, { 4, 8, "瘫坐", "c" } }), state()),
        { guard(learn("tjzo", "瘫坐")) }, "R2 [ 留下的不算选过的块，不和右边拼")
    eq(policy.decide(commit("vfjytjzo", "震经瘫坐", { { 0, 2, "震", "ck" }, { 2, 4, "经", "c" }, { 4, 8, "瘫坐" } }), state()),
        {}, "R2 [ 留下的单字不和选的单字拼")
    eq(policy.decide(commit("vfjyBtjzo", "震惊瘫坐", { { 0, 5, "震惊", "cka" }, { 5, 9, "瘫坐" } }), state()),
        { guard(learn("vfjy", "震惊")) }, "R2 [ 留下的、又打了辅助码：照学")
    -- learn_bounds 照旧看树上的选过（kept 也算）：学过的边界还在、一侧是 [ 留下的块，字跟着换。
    eq(policy.decide(commit("vfjytjzo", "真惊瘫坐", { { 0, 4, "真惊", "ck" }, { 4, 8, "瘫坐" } }, nil,
        { { at = 4, left = "vfjy", right = "tjzo" } }), state()),
        { guard(put("vfjy", "真惊", "tjzo", "瘫坐")) }, "R2 learn_bounds 照旧")
end

-- 规则 4（阶段 4a）：用户选词时整块换掉了原来显示的字（replaced），换上的 2 字词也是选一次就记（不再要选满 2 次）。
do
    local st, asked = state()
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮" } }), st),
        { guard(learn("gvdh", "归档")) }, "R4 句子中间 2 字换词：一次就记")
    eq(asked, { "gvdh 鬼当" }, "R4 问一次被换掉的词（带编码）")
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮", "c", "暗扭" } }), state()),
        { guard(learn("gvdh", "归档"), learn("annq", "按钮")) }, "R4 两块都换过：各记各的")
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮", "c" } }), state()),
        { guard(learn("gvdh", "归档"), learn("annq", "按钮")) }, "R4 一块换过、一块没换过")
    eq(policy.decide(commit("xmuiqiannq", "显示器按钮", { { 0, 6, "显示器", "c", "现实期" }, { 6, 10, "按钮" } }), state()),
        { guard(learn("xmuiqi", "显示器")) }, "R4 3 个音节一次就写")
    eq(policy.decide(commit("gvAdhannq", "归档按钮", { { 0, 5, "归档", "ca", "鬼当" }, { 5, 9, "按钮" } }), state()),
        { guard(learn("gvdh", "归档")) }, "R4 辅助码筛出来的块一次就写")
    eq(policy.decide(commit("gvdhlq", "归档刘", { { 0, 4, "归档", "c", "鬼当" }, { 4, 6, "刘", "c" } }), state()),
        { guard(learn("gvdhlq", "归档刘")) }, "R4 规则 3 拼出来的词一次就写")
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "归档" }, { 4, 8, "按钮" } }), state()),
        { guard(learn("gvdh", "归档")) }, "R4 原字和现在一样：不算换")
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "", "鬼当" }, { 4, 8, "按钮" } }), state("gvdh 鬼当")), {},
        "R4 块没选过：不学、不退回")
    -- 同一次上屏里同一个词只记一次。
    eq(policy.decide(commit("gvdhannqgvdh", "归档按钮归档",
        { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮" }, { 8, 12, "归档", "c", "鬼当" } }), state()),
        { guard(learn("gvdh", "归档")) }, "R4 同一个换词只记一次")
end

-- 规则 5：上屏时退回。换掉的原字是这段编码学到的词（nova_learned 里有）、又不是常用词：标成被退回；
-- 换上的新词照常学（阶段 4a 收尾：以前是这次不学，要再选一次）。
do
    local st, asked = state("gvdh 鬼当")
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮", "c" } }), st),
        { guard(reject("gvdh", "鬼当")), guard(learn("gvdh", "归档"), learn("annq", "按钮")) },
        "R5 退回原字、新词照学，别的块照学")
    eq(asked, { "gvdh 鬼当", "common 鬼当" }, "R5 先问是不是学到的词，是才问是不是常用词，各一次")
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮" } },
        { { at = 4, prefix = "gvdhan" } }), state("gvdh 鬼当")),
        { guard(reject("gvdh", "鬼当")), guard(put("gvdh", "归档", "annq", "按钮")), guard(learn("gvdh", "归档")) },
        "R5 退回先做，再学边界、学词")
    eq(policy.decide(commit("gvdhlq", "归档刘", { { 0, 4, "归档", "c", "鬼当" }, { 4, 6, "刘", "c" } }), state("gvdh 鬼当")),
        { guard(reject("gvdh", "鬼当")), guard(learn("gvdhlq", "归档刘")) }, "R5 退回了的块在拼的词里：整串照学")
    -- 原字是常用词（state.common，nova_sentences 的 learned_order 用的同一个定义）：不标被退回（它本来就永远排第 1 位，
    -- 这个标记没有意义），存储里的那一条原样不动；新词照学。
    st, asked = state("like 立刻", "!立刻")
    eq(policy.decide(commit("like", "李克", { { 0, 4, "李克", "c", "立刻" } }), st),
        { guard(learn("like", "李克")) }, "R5 原字是常用词：不退回，新词照学")
    eq(asked, { "like 立刻", "common 立刻" }, "R5 原字是常用词：问了两样")
    st, asked = state("!鬼当")
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮" } }), st),
        { guard(learn("gvdh", "归档")) }, "R5 原字不是学到的词：不退回")
    eq(asked, { "gvdh 鬼当" }, "R5 原字不是学到的词：不问常用词")
    -- 简拼没有编码，学到的词里不会有它：不问、不退回（阶段 3 是只删 picked）。
    st, asked = state("gvdh 鬼当")
    eq(policy.decide(commit("gVdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮" } }), st), {},
        "R5 简拼：不退回")
    eq(asked, {}, "R5 简拼：不问")
    st, asked = state("gvdh 鬼当")
    eq(policy.decide(commit("gvdhannqgvdh", "归档按钮归档",
        { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮" }, { 8, 12, "归档", "c", "鬼当" } }), st),
        { guard(reject("gvdh", "鬼当")), guard(learn("gvdh", "归档")) }, "R5 同一个原字只退回一次、新词只记一次")
    eq(asked, { "gvdh 鬼当", "common 鬼当" }, "R5 同一个原字只问一次")
    -- 反例：原字是别的编码下学到的词，不算这段的：照常学新词。
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮" } }), state("gvdx 鬼当")),
        { guard(learn("gvdh", "归档")) }, "R5 反例：别的编码下的原字不退回")
    -- 反例：原字读不出来（""）：不问、不退回。
    st, asked = state("gvdh ")
    eq(policy.decide(commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "" }, { 4, 8, "按钮" } }), st),
        { guard(learn("gvdh", "归档")) }, "R5 反例：原字不明时不退回")
    eq(asked, {}, "R5 原字不明时不问")
end

-- 11. 学边界：先处理对上的学过的边界（used），再处理这次动过的边界（resized）；学词不再记边界（规则 1）。
eq(policy.decide(commit("vfjytjzo", "震惊瘫坐", { { 0, 4, "震惊", "c" }, { 4, 8, "瘫坐" } }, { { at = 4, prefix = "vfjytj" } }),
    state()),
    { guard(put("vfjy", "震惊", "tjzo", "瘫坐")), guard(learn("vfjy", "震惊")) },
    "11a [ 调过的边界：只在 learn_bounds 记一次")
eq(policy.decide(commit("vfjytjzo", "震惊瘫坐", { { 0, 4, "震惊" }, { 4, 8, "瘫坐" } },
    { { at = 4, prefix = "vfjyxx" }, { at = 2, prefix = "vf" } }), state()), {}, "11b 前面的输入变了、边界不在块边上")
eq(policy.decide(commit("vfjytjz", "震惊瘫坐", { { 0, 4, "震惊" }, { 4, 7, "瘫坐" } }, { { at = 4, prefix = "vfjytj" } }),
    state()), {}, "11b 右边解不出完整编码")
eq(policy.decide(commit("vfjytjzo", "真惊瘫坐", { { 0, 4, "真惊" }, { 4, 8, "瘫坐" } }, nil,
    { { at = 4, left = "vfjy", right = "tjzo" } }), state()), {}, "11c 边界还在、没选过：不动")
eq(policy.decide(commit("vfjytjzo", "真惊瘫坐", { { 0, 4, "真惊" }, { 4, 8, "瘫坐", "c" } }, nil,
    { { at = 4, left = "vfjy", right = "tjzo" } }), state()),
    { guard(put("vfjy", "真惊", "tjzo", "瘫坐")), guard(learn("tjzo", "瘫坐")) },
    "11d 边界还在、一侧选过：换字")
eq(policy.decide(commit("vfjytjzo", "震惊瘫坐", { { 0, 8, "震惊瘫坐" } }, nil, { { at = 4, left = "vfjy", right = "tjzo" } }),
    state()), { guard(drop("vfjy", "tjzo")) }, "11e 边界被改掉：drop")
eq(policy.decide(commit("vfjytjzo", "震惊瘫坐", { { 0, 4, "震惊" }, { 4, 8, "瘫坐" } }, nil,
    { { at = 4, left = "vfjy", right = "tjzl" } }), state()), { guard(drop("vfjy", "tjzl")) }, "11e 编码对不上也 drop")
eq(policy.decide(commit("vfjytjzo", "震惊瘫坐", { { 0, 2, "震" }, { 2, 8, "惊瘫坐" } }, { { at = 2, prefix = "vfjy" } },
    { { at = 4, left = "vfjy", right = "tjzo" } }), state()),
    { guard(drop("vfjy", "tjzo"), put("vf", "震", "jytjzo", "惊瘫坐")) }, "11f 先 used 后 resized")

-- 13. 同一次上屏里同一个词只写一次。
eq(policy.decide(commit("gvdhannqgvdh", "归档按钮归档",
    { { 0, 4, "归档", "c" }, { 4, 8, "按钮" }, { 8, 12, "归档", "c" } }), state()),
    { guard(learn("gvdh", "归档")) }, "13 同一个词只写一次")

-- 9. 整段换备选上屏。学词、退回都包在 guard 里，出错不影响上屏（规则 7）。
do
    -- 空格上屏的两条路（chosen = false）：整段文字本身不学，只走 ctx:select；菜单里找不到时照树学（规则 2）。
    local st, asked = state()
    eq(policy.decide(alternative("gvdh", "归档", nil, { { 0, 4, "归档" } }, nil, nil, false), st),
        { select("归档", {}) }, "1b 空格上屏：整段不学")
    eq(asked, {}, "1b 不问 learned")
    eq(policy.decide(alternative("gvdhannq", "归档按钮", nil, { { 0, 4, "归档", "c" }, { 4, 8, "按钮" } }, nil, nil, false), state()),
        { select("归档按钮", { guard(learn("gvdh", "归档")) }) }, "1d 空格上屏：菜单里找不到时只学选过的块")
    st, asked = state("gvdh 归档")
    eq(policy.decide(alternative("gvdh", "鬼当", "归档", { { 0, 4, "归档" } }, nil, nil, false), st),
        { select("鬼当", {}) }, "1b 空格上屏：不退回、不学")
    eq(asked, {}, "1b 空格上屏：不问")

    -- 用户选的、没有被换掉的词：一次就记，走 ctx:select。
    eq(policy.decide(alternative("gvdh", "归档", nil, { { 0, 4, "归档" } }), state()),
        { guard(learn("gvdh", "归档")), select("归档", {}) }, "9 没有被换掉的词")

    -- 2 字词顶掉不同的首选（阶段 4a）：也是一次就记、走 ctx:select（不再先记次数、不再先不 select）。
    st, asked = state()
    eq(policy.decide(alternative("ubdk", "首道", "收到", { { 0, 4, "收到" } }), st),
        { guard(learn("ubdk", "首道")), select("首道", {}) }, "9a 2 字换词：一次就记")
    eq(asked, { "ubdk 收到" }, "9a 问一次被换掉的词")
    -- 树上不止一块：被换掉的是整段原来显示的字。
    eq(policy.decide(alternative("like", "立刻", "李克", { { 0, 2, "李" }, { 2, 4, "克" } }), state()),
        { guard(learn("like", "立刻")), select("立刻", {}) }, "9f 两块、2 字一次就记")

    -- 3 字以上一次就记。
    eq(policy.decide(alternative("xmuiqi", "显示器", "现实期", { { 0, 6, "现实期" } }), state()),
        { guard(learn("xmuiqi", "显示器")), select("显示器", {}) }, "9c 3 字一次就记")

    -- 被换掉的词是学到的词：先退回，新词照学、走 select（阶段 4a 收尾：以前是新词这次不学、不 select、
    -- 只学边界再由调用方 commit_text；用户词库关掉以后两条路上屏一样，统一成 select）。
    st, asked = state("ubdk 首道")
    eq(policy.decide(alternative("ubdk", "收到", "首道", { { 0, 4, "首道" } }), st),
        { guard(reject("ubdk", "首道")), guard(learn("ubdk", "收到")), select("收到", {}) }, "9d 退回旧词、新词照学、select")
    eq(asked, { "ubdk 首道", "common 首道" }, "9d 问学到的词、常用词各一次")
    local resized = { { at = 2, prefix = "like" } }
    eq(policy.decide(alternative("like", "李克", "立刻", { { 0, 2, "李", "c" }, { 2, 4, "克" } }, resized), state("like 立刻")),
        { guard(reject("like", "立刻")), guard(learn("like", "李克")), select("李克", { guard(put("li", "李", "ke", "克")) }) },
        "9d 退回旧词、新词照学、边界跟 select 走（菜单里找不到时照树学）")
    -- 被换掉的是常用词：不退回（存储里那一条原样不动），新词照学。
    st, asked = state("like 立刻", "!立刻")
    eq(policy.decide(alternative("like", "李克", "立刻", { { 0, 4, "立刻" } }), st),
        { guard(learn("like", "李克")), select("李克", {}) }, "9d 原字是常用词：不退回、新词照学")
    eq(asked, { "like 立刻", "common 立刻" }, "9d 原字是常用词：问了两样")

    -- 被换掉的词是学到的词、但字数和音节数对不上：退回之后照常 select。
    eq(policy.decide(alternative("ubdk", "收到了", "首道", { { 0, 4, "首道" } }), state("ubdk 首道")),
        { guard(reject("ubdk", "首道")), select("收到了", {}) }, "9d 退回后字数对不上")

    -- 换回同一个词：不算顶掉，不问，一次就记。
    st, asked = state("ubdk 收到")
    eq(policy.decide(alternative("ubdk", "收到", "收到", { { 0, 4, "收到" } }), st),
        { guard(learn("ubdk", "收到")), select("收到", {}) }, "9 换回同一个词")
    eq(asked, {}, "9 换回同一个词不问")

    -- 1 个音节、超过 6 个音节、简拼：不记，只 select。
    eq(policy.decide(alternative("li", "立", "李", { { 0, 2, "李" } }), state()), { select("立", {}) }, "9 单字不记")
    eq(policy.decide(alternative("gvdhannqfhzlgv", "归档按钮放在归", nil, { { 0, 14, "归档按钮放在归" } }), state()),
        { select("归档按钮放在归", {}) }, "9 超过 6 个音节不记")
    st, asked = state("gvdh 鬼当")
    eq(policy.decide(alternative("gVdh", "归档", "鬼当", { { 0, 4, "鬼当" } }), st),
        { select("归档", {}) }, "9 简拼：不退回、不记")
    eq(asked, {}, "9 简拼：不问")

    -- 菜单里找不到时照普通上屏学树（退回、学边界、学词各包 guard）。树对得上时会学到东西。
    eq(policy.decide(alternative("like", "李克", nil, { { 0, 2, "李", "c" }, { 2, 4, "克" } }), state()),
        { guard(learn("like", "李克")), select("李克", {}) }, "9g 菜单里找不到：选过的单字两边没有选过的块，不学")
    eq(policy.decide(alternative("like", "李克", nil, { { 0, 2, "李" }, { 2, 4, "克" } }, resized), state()),
        { guard(learn("like", "李克")), select("李克", { guard(put("li", "李", "ke", "克")) }) }, "9k 菜单里找不到：边界包 guard")
    eq(policy.decide(alternative("likeuo", "李克说", nil, { { 0, 2, "李", "c" }, { 2, 4, "克", "c" }, { 4, 6, "说" } }), state()),
        { guard(learn("likeuo", "李克说")), select("李克说", { guard(learn("like", "李克")) }) }, "9j 菜单里找不到：学词包 guard")
    -- 换掉了原来显示的字（不是学到的词）：一次就记、select（阶段 3 是没到 2 次只学边界）。
    eq(policy.decide(alternative("like", "李克", "立刻", { { 0, 2, "李", "c" }, { 2, 4, "克" } }, resized), state()),
        { guard(learn("like", "李克")), select("李克", { guard(put("li", "李", "ke", "克")) }) },
        "9 换掉原字：一次就记")
end

-- 10. 选词当下：什么都不做、不问状态（退回挪到上屏时，规则 5）。
do
    local function replace(code, old, from, to, new, nfrom, nto)
        return { kind = "replace", old = { code = code, text = old, from = from, to = to },
                 new = { text = new, from = nfrom, to = nto } }
    end
    local st, asked = state("gvdh 鬼当")
    eq(policy.decide(replace("gvdh", "鬼当", 0, 4, "归档", 0, 4), st), {}, "10a 选词当下不退回")
    eq(asked, {}, "10a 不问 learned")
    eq(policy.decide(replace("gvdh", "鬼当", 0, 4, "档", 2, 4), state("gvdh 鬼当")), {}, "10c 只换一个字")
    eq(policy.decide(replace("gvdhannq", "鬼当按钮", 0, 8, "归档按钮", 0, 8), state("gvdhannq 鬼当按钮")), {}, "10 4 个音节")
end

-- 12. 删词：盖住这块的词（最长 6 个音节）里 2 个音节起的从 nova_learned 删（阶段 4a，以前是 forget 用户词库、
-- 删 nova_words、picked，还要先提交用户词库）；每个跨度都删 nova_bounds 里左块或右块是它的条目，
-- 2 个音节的还删 nova_pairs（规则 6）。
do
    local function delete(pairs_chars, first, last)
        local syllables = {}
        for pair, char in pairs_chars:gmatch("(%l%l)([^%l]+)") do syllables[#syllables + 1] = { pair = pair, char = char } end
        return { kind = "delete", syllables = syllables, first = first, last = last }
    end
    -- 期望：spans 是 { from, to } 的列表（音节序号），照先后。
    local function expected(event, spans)
        local list = {}
        for _, span in ipairs(spans) do
            local codes, chars = {}, {}
            for k = span[1], span[2] do
                codes[#codes + 1] = event.syllables[k].pair
                chars[#chars + 1] = event.syllables[k].char
            end
            local text, code = table.concat(chars), table.concat(codes)
            if span[2] > span[1] then list[#list + 1] = unlearn(code, text) end
            list[#list + 1] = { op = "drop_bounds_of", code = code, text = text }
            if span[2] == span[1] + 1 then list[#list + 1] = { op = "unpair", code = code, text = text } end
        end
        return list
    end
    local event = delete("gv归dh档an按nq钮", 1, 2)
    eq(policy.decide(event, state()), expected(event, { { 1, 2 }, { 1, 3 }, { 1, 4 } }), "12a 焦点在第一块")
    eq(policy.decide(event, state())[1], unlearn("gvdh", "归档"), "12a 删学到的词")
    eq(policy.decide(event, state())[2], { op = "drop_bounds_of", code = "gvdh", text = "归档" }, "12a 删边界")
    eq(policy.decide(event, state())[3], { op = "unpair", code = "gvdh", text = "归档" }, "12a 删单字组词")
    event = delete("gv归dh档an按nq钮", 3, 4)
    eq(policy.decide(event, state()), expected(event, { { 1, 4 }, { 2, 4 }, { 3, 4 } }), "12b 最后一块")
    event = delete("gv归dh档lq刘", 3, 3)
    eq(policy.decide(event, state()), expected(event, { { 1, 3 }, { 2, 3 }, { 3, 3 } }), "12d 单音节块")
    local actions = policy.decide(event, state())
    eq({ actions[#actions - 1], actions[#actions] },
        { { op = "unpair", code = "dhlq", text = "档刘" }, { op = "drop_bounds_of", code = "lq", text = "刘" } },
        "12d 单音节只删边界，不删学到的词")
    -- 8 个音节、删第 4 到 5 个：起点从 1 到 4，终点到起点后第 6 个音节为止。
    event = delete("aa一bb二cc三dd四ee五ff六gg七hh八", 4, 5)
    eq(policy.decide(event, state()), expected(event, { { 1, 5 }, { 1, 6 }, { 2, 5 }, { 2, 6 }, { 2, 7 },
        { 3, 5 }, { 3, 6 }, { 3, 7 }, { 3, 8 }, { 4, 5 }, { 4, 6 }, { 4, 7 }, { 4, 8 } }), "12 最长 6 个音节")
    local st, asked = state("gvdh 归档")
    policy.decide(delete("gv归dh档", 1, 2), st)
    eq(asked, {}, "12 删词不问 learned")
end

-- 阶段 4a：动作表里不再出现用户词库、nova_words、nova_picked 的动作（写词、记次数、撤回、forget、提交、日志）。
do
    local retired = { write_word = true, bump_word = true, remove_word = true, pick = true, unpick = true,
                      forget = true, finish_session = true, report = true }
    local function scan(list, where)
        for _, action in ipairs(list or {}) do
            check(not retired[action.op], where .. "：不该再有 " .. tostring(action.op))
            scan(action.actions, where)
            scan(action.missing, where)
        end
    end
    local samples = {
        { commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮", "c" } }), "gvdh 鬼当" },
        { commit("gvdhannq", "归档按钮", { { 0, 4, "归档", "c", "鬼当" }, { 4, 8, "按钮", "c" } }) },
        { alternative("ubdk", "首道", "收到", { { 0, 4, "收到" } }) },
        { alternative("ubdk", "收到", "首道", { { 0, 4, "首道" } }), "ubdk 首道" },
        { { kind = "delete", syllables = { { pair = "gv", char = "归" }, { pair = "dh", char = "档" } }, first = 1, last = 2 } },
    }
    for i, sample in ipairs(samples) do scan(policy.decide(sample[1], state(sample[2])), "4a 样例 " .. i) end
end

-- 不认识的事件报错。
check(not pcall(policy.decide, { kind = "nope" }, state()), "不认识的事件要报错")

-- 事件组装（nova_tree_keys.events）：普通的表当 ctx，不需要 rime 桩。
do
    local tree_keys = require("nova_tree_keys")
    local SEP = "\31"
    local function ctx_of(input, props, no_segment)
        local ctx = { input = input, props = props }
        ctx.composition = { back = function() if no_segment then return nil end return { _start = 0, _end = #input } end }
        function ctx:get_property(k) return self.props[k] or "" end
        function ctx:set_property(k, v) self.props[k] = v end
        return ctx
    end
    local tree = "1a0\t0\t5\tgvAdh\t归档" .. SEP .. "\t鬼当" .. SEP .. SEP .. "5\n0ta0\t5\t9\tannq\t按钮\n0a0\t9\t11\tgV\t归"
    local ctx = ctx_of("gvAdhannqgV", { nova_tree = tree, nova_resized = "5:gvAdhan\n", nova_bounds_used = "5:gvdh:annq\nbad\n" })
    eq(tree_keys.events.commit(ctx, "归档按钮归"), {
        kind = "commit", text = "归档按钮归", input = "gvAdhannqgV",
        blocks = { { code = "gvdh", text = "归档", from = 0, to = 5, chosen = true, aux = true, typo = false, kept = false },
                   { code = "annq", text = "按钮", from = 5, to = 9, chosen = false, aux = false, typo = true, kept = false },
                   { code = "", text = "归", from = 9, to = 11, chosen = false, aux = false, typo = false, kept = false } },
        resized = { { at = 5, prefix = "gvAdhan" } }, used = { { at = 5, left = "gvdh", right = "annq" } } },
        "events.commit")
    eq(tree_keys.events.commit(ctx_of("gvdh", { nova_tree = "1a0\t0\t4\tgvdh\t归档" }, true), "归档"),
        { kind = "commit", text = "归档", blocks = {}, resized = {}, used = {} }, "events.commit 没有段")
    -- 树比这一段长（空格上屏时退掉了末尾的字母）：段外的块不算。
    eq(#tree_keys.events.commit(ctx_of("gvdh", { nova_tree = "1a0\t0\t4\tgvdh\t归档\n0ta0\t4\t6\txq\txq" }), "归档").blocks, 1,
        "events.commit 段外的块不算")
    -- kept：[ 留下的（nova_shrunk 盖住这块、对应的字一样、键对得上）；replaced：同范围的换词记录、现在显示的是换上的词。
    local marks = ctx_of("vfjytjzogvdh", {
        nova_tree = "1a0\t0\t2\tvf\t震\n1a0\t2\t4\tjy\t惊\n1a0\t4\t8\ttjzo\t瘫坐\n1a0\t8\t12\tgvdh\t归档",
        nova_shrunk = "0:4:vfjy:震经\n",
        nova_replaced = "4:8:tjzo:探做\t瘫坐\n8:12:gvdh:鬼当\t贵党\n" })
    local blocks = tree_keys.events.commit(marks, "震惊瘫坐归档").blocks
    eq({ blocks[1].kept, blocks[2].kept, blocks[3].kept, blocks[4].kept }, { true, false, false, false },
        "events.commit kept：字一样才算")
    eq({ blocks[1].replaced, blocks[3].replaced, blocks[4].replaced }, { nil, "探做", nil },
        "events.commit replaced：现在显示的是换上的词才算")
    local stale = ctx_of("vfjytjzo", { nova_tree = "1a0\t0\t4\tvfjy\t震惊\n1a0\t4\t8\ttjzo\t瘫坐",
                                      nova_shrunk = "0:4:vfjx:震惊\n", nova_replaced = "4:8:tjzl:探做\t瘫坐\n" })
    blocks = tree_keys.events.commit(stale, "震惊瘫坐").blocks
    eq({ blocks[1].kept, blocks[2].replaced }, { false, nil }, "events.commit 键对不上的记录不算")
    local event = tree_keys.events.alternative(ctx_of("ubdk", { nova_tree = "0oa0\t0\t4\tubdk\t收到" }),
        { _start = 0, _end = 4 }, "首道", "收到", true)
    eq({ event.kind, event.code, event.replaced, event.text, #event.blocks, event.chosen },
        { "alternative", "ubdk", "收到", "首道", 1, true }, "events.alternative")
    event = tree_keys.events.alternative(ctx_of("ubdk", { nova_tree = "0oa0\t0\t4\tubdk\t收到" }), { _start = 0, _end = 4 }, "收到")
    eq({ event.replaced, event.chosen }, { nil, false }, "events.alternative 空格上屏")
    eq(tree_keys.events.replace("gvdhannq", { from = 0, to = 4, text = "鬼当" }, 0, { text = "归档", to = 4 }),
        { kind = "replace", old = { code = "gvdh", text = "鬼当", from = 0, to = 4 }, new = { text = "归档", from = 0, to = 4 } },
        "events.replace")
    blocks = { { from = 0, to = 4, text = "归档" }, { from = 4, to = 8, text = "按钮" } }
    eq(tree_keys.events.delete("gvdhannq", blocks, blocks[2]),
        { kind = "delete", first = 3, last = 4, syllables = { { pair = "gv", char = "归" }, { pair = "dh", char = "档" },
                                                             { pair = "an", char = "按" }, { pair = "nq", char = "钮" } } },
        "events.delete")
    eq(tree_keys.events.delete("gvdhannq", { { from = 0, to = 4, text = "归" }, blocks[2] }, blocks[2]), nil,
        "events.delete 取不出字时是 nil")
end

print(string.format("PASS %d learning-policy checks (nova_learn_policy)", n))
