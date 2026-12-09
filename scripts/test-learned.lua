-- Run from the repo root: lua scripts/test-learned.lua (Lua 5.3+).
-- 学到的词（阶段 4a）的单测：
--   A. nova_learned 存储：文件格式、记词（put）、被退回（reject）、删词（remove）、同一段编码的先后、上限、读别的会话写的文件；
--   B. nova_undo：上屏后紧跟退格作废，恢复到上屏前的样子（顺序、时间、被退回都照原样），三个存储一起；按键怎么开账、撤账；
--   C. 老用户迁移：nova_learned.migrate（只读 nova_picked.txt、只跑一次）、nova_learn.migrate（反查词典 + nova_word_readings 推编码）；
--   D. nova_sentences 查一段编码的词时按位置规则并进学到的词（_words_from，翻译器是桩）：常用词第 1 位、学到的第 2 位起，
--      原首选不是常用词时学到的第 1 位，被退回的在原首选后面，辅助码筛选。
-- rime_api 是桩，用户目录、共享目录是临时目录；os.time 是假时钟；「重启」是把 nova_ 模块从 package.loaded 拿掉重新 require。
-- 常用词用真的 nova-schema/nova_lexicon.txt（收到 1823 次、首道 30 次，六榕、刘荣不在里面）。
package.path = "nova-schema/lua/?.lua;" .. package.path
local root = os.tmpname()
os.remove(root)
local dir, shared = root .. "/user", root .. "/shared"
assert(os.execute("mkdir -p '" .. dir .. "' '" .. shared .. "'"))
assert(os.execute("cp nova-schema/nova_lexicon.txt '" .. shared .. "/'"))
rime_api = { get_user_data_dir = function() return dir end, get_shared_data_dir = function() return shared end }

local clock = 1000000
os.time = function() return clock end
local function tick(seconds) clock = clock + seconds end

local logs = {}
log = { error = function(msg) logs[#logs + 1] = tostring(msg) end, info = function() end, warning = function() end }

local L, B, R, P = "nova_learned.txt", "nova_bounds.txt", "nova_pairs.txt", "nova_picked.txt"

local function read(name)
    local f = io.open(dir .. "/" .. name, "rb")
    if not f then return nil end
    local data = f:read("a")
    f:close()
    return data
end
local function write(name, data)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    f:write(data)
    f:close()
end
local function remove(name) os.remove(dir .. "/" .. name) end
local function lines(list) return table.concat(list, "\n") .. "\n" end

local function restart()
    for name in pairs(package.loaded) do
        if name:match("^nova_") then package.loaded[name] = nil end
    end
    return require("nova_learned"), require("nova_undo")
end

local n = 0
local function check(cond, msg)
    if not cond then error(msg, 2) end
    n = n + 1
end
local function eq(got, want, msg)
    if got ~= want then error(string.format("%s\n  got:  %q\n  want: %q", msg, tostring(got), tostring(want)), 2) end
    n = n + 1
end
-- lookup 的文字，被退回的后面加 !。
local function texts(list)
    local out = {}
    for _, e in ipairs(list or {}) do out[#out + 1] = e.text .. (e.rejected and "!" or "") end
    return table.concat(out, ",")
end

-- A. nova_learned 存储 ------------------------------------------------------
local function test_store()
    local learned = restart()
    remove(L)
    learned.refresh()
    check(not learned.has_any() and learned.lookup("lqrs") == nil, "A 空的")

    -- put：每行 编码<Tab>文字<Tab>时间<Tab>被退回，追加在末尾；索引马上能查到，generation 加一。
    local gen = learned.generation()
    learned.put("lqrs", "刘荣")
    eq(read(L), "lqrs\t刘荣\t1000000\t0\n", "A put 格式")
    check(learned.has_any() and learned.has("lqrs", "刘荣") and learned.active("lqrs", "刘荣")
        and learned.has_text("刘荣"), "A put 后查得到")
    check(learned.generation() > gen, "A put 后 generation 变")
    check(not learned.has("lqrs", "六榕") and not learned.has("lqrl", "刘荣") and not learned.has_text("六榕"),
        "A 反例：别的文字、别的编码查不到")
    -- 同一段编码几个词：最近选的在前。
    tick(10)
    learned.put("lqrs", "六榕")
    eq(read(L), lines({ "lqrs\t刘荣\t1000000\t0", "lqrs\t六榕\t1000010\t0" }), "A 第二个词追加")
    eq(texts(learned.lookup("lqrs")), "六榕,刘荣", "A 最近选的在前")
    tick(10)
    learned.put("lqrs", "刘荣")
    eq(read(L), lines({ "lqrs\t六榕\t1000010\t0", "lqrs\t刘荣\t1000020\t0" }), "A 再选一次：刷新时间、挪到末尾")
    eq(texts(learned.lookup("lqrs")), "刘荣,六榕", "A 再选一次排到前面")

    -- reject：标成被退回，位置和时间不变；被退回的排在没被退回的后面。
    tick(10)
    check(learned.reject("lqrs", "刘荣") == true, "A reject 返回 true")
    eq(read(L), lines({ "lqrs\t六榕\t1000010\t0", "lqrs\t刘荣\t1000020\t1" }), "A reject 只改标记")
    eq(texts(learned.lookup("lqrs")), "六榕,刘荣!", "A 被退回的在后")
    check(learned.has("lqrs", "刘荣") and not learned.active("lqrs", "刘荣"), "A 被退回：has 是、active 不是")
    check(learned.reject("lqrs", "刘荣") == false, "A 已经被退回：再 reject 返回 false")
    check(learned.reject("lqrs", "柳荣") == false, "A 反例：没有的词 reject 返回 false")
    eq(read(L), lines({ "lqrs\t六榕\t1000010\t0", "lqrs\t刘荣\t1000020\t1" }), "A 没 reject 到不改文件")
    -- 再被手动选中：清掉被退回、刷新时间、挪到末尾。
    learned.put("lqrs", "刘荣")
    eq(read(L), lines({ "lqrs\t六榕\t1000010\t0", "lqrs\t刘荣\t1000030\t0" }), "A 再选中清掉被退回")
    eq(texts(learned.lookup("lqrs")), "刘荣,六榕", "A 再选中排回前面")

    -- remove：删到了返回 true。
    check(learned.remove("lqrs", "刘荣") == true, "A remove")
    eq(read(L), "lqrs\t六榕\t1000010\t0\n", "A remove 后的文件")
    check(learned.remove("lqrs", "刘荣") == false, "A 再 remove 返回 false")
    check(not learned.has("lqrs", "刘荣") and not learned.has_text("刘荣"), "A remove 后查不到")
    check(learned.remove("lqrs", "六榕") and read(L) == "" and not learned.has_any(), "A 删光了留空文件")

    -- 非法的：单音节、字数对不上、大写、奇数长度、7 个音节、带控制字符，不写文件。
    remove(L)
    learned.put("lq", "刘")
    learned.put("lqrs", "刘")
    learned.put("LQrs", "刘荣")
    learned.put("lqr", "刘荣")
    learned.put("abcdefghijklmn", "一二三四五六七")
    learned.put("lqrs", "刘\t")
    learned.put("", "")
    eq(read(L), nil, "A 非法的不写文件")
    check(learned.reject("lq", "刘") == false and learned.remove("lq", "刘") == false, "A 非法的 reject/remove")
    learned.put("abcdefghijkl", "一二三四五六")
    eq(read(L), "abcdefghijkl\t一二三四五六\t1000030\t0\n", "A 6 个音节可以")

    -- 读入：非法行跳过，CRLF 可以，同一编码和文字只留最后一行、排在它的位置。
    learned = restart()
    write(L, lines({ "lqrs\t刘荣\t5\t0", "BAD", "lqrs\t刘荣\t5", "lqrs\t刘荣\tx\t0", "lqrs\t刘荣\t5\t2", "lq\t刘\t5\t0",
                     "gvdh\t归档\t6\t1\r", "lqrs\t刘荣\t7\t1", "" }))
    learned.refresh()
    eq(texts(learned.lookup("lqrs")), "刘荣!", "A 读入：同一条留最后一行")
    eq(texts(learned.lookup("gvdh")), "归档!", "A 读入：CRLF")
    check(learned.lookup("lq") == nil, "A 读入：单音节行跳过")
    learned.put("ubdk", "首道")
    eq(read(L), lines({ "gvdh\t归档\t6\t1", "lqrs\t刘荣\t7\t1", "ubdk\t首道\t1000030\t0" }), "A 写出时清掉非法行")
    -- 同一时间的几个词：文件里靠后的（后选的）在前。
    write(L, lines({ "lqrs\t刘荣\t0\t0", "lqrs\t六榕\t0\t0" }))
    learned = restart()
    learned.refresh()
    eq(texts(learned.lookup("lqrs")), "六榕,刘荣", "A 时间一样时按文件里的先后")

    -- 别的会话写的：查询只看内存；refresh 隔 3 秒才重读。
    learned = restart()
    write(L, "lqrs\t刘荣\t1\t0\n")
    learned.refresh()
    check(learned.has("lqrs", "刘荣"), "A refresh 读入")
    write(L, "lqrs\t六榕\t2\t0\n")
    gen = learned.generation()
    tick(2)
    learned.refresh()
    check(learned.has("lqrs", "刘荣") and learned.generation() == gen, "A 3 秒内不重读")
    tick(1)
    learned.refresh()
    check(not learned.has("lqrs", "刘荣") and learned.has("lqrs", "六榕") and learned.generation() > gen, "A 3 秒后重读")
    -- 写之前强制重读：别的会话刚写的不会被盖掉。
    write(L, lines({ "lqrs\t六榕\t2\t0", "gvdh\t归档\t3\t0" }))
    learned.put("ubdk", "首道")
    eq(read(L), lines({ "lqrs\t六榕\t2\t0", "gvdh\t归档\t3\t0", "ubdk\t首道\t" .. clock .. "\t0" }), "A 写前强制重读")

    -- 上限 5000：超过丢最早的（文件里最前面的）。
    local list = {}
    local letters = "abcdefghijklmnopqrstuvwxyz"
    for i = 0, 4999 do
        local code = letters:sub(i % 26 + 1, i % 26 + 1) .. letters:sub(i // 26 % 26 + 1, i // 26 % 26 + 1)
            .. letters:sub(i // 676 + 1, i // 676 + 1) .. "a"
        list[#list + 1] = code .. "\t" .. utf8.char(0x4e00 + i) .. "一\t" .. i .. "\t0"
    end
    write(L, lines(list))
    learned = restart()
    learned.put("zzzz", "最新")
    local data = read(L)
    eq(select(2, data:gsub("\n", "")), 5000, "A 上限 5000")
    check(not data:find("^aaaa\t") and data:find("\nzzzz\t最新\t", 1, true), "A 丢最早的")
    remove(L)
end

-- B. 上屏后退格作废 ---------------------------------------------------------
local function test_undo()
    local learned, undo = restart()
    local bounds, pairs_store = require("nova_bounds"), require("nova_pairs")
    local before_l = lines({ "lqrs\t刘荣\t100\t0", "ubdk\t首道\t200\t1", "gvdh\t归档\t300\t0" })
    local before_b = "he\t和\tugwz\t实际\n"
    local before_r = "xyyu\t星鱼\n"
    write(L, before_l)
    write(B, before_b)
    write(R, before_r)
    learned.refresh()

    -- 一个键里：退回一个、刷新一个、新记一个，再动边界和单字组词；上屏了；下一个键是退格：三个文件都回到原样。
    undo.begin(1)
    learned.reject("gvdh", "归档")
    learned.put("ubdk", "首道")
    learned.put("ubdk", "收到")
    bounds.put("lqrs", "刘荣", "bkdk", "报道")
    pairs_store.put("xyyu", "星雨")
    undo.committed()
    check(read(L) ~= before_l and read(B) ~= before_b and read(R) ~= before_r, "B 改过了")
    local gen = learned.generation()
    eq(undo.undo(1), 3, "B 撤了三个文件")
    eq(read(L), before_l, "B nova_learned 回到原样（顺序、时间、被退回）")
    eq(read(B), before_b, "B nova_bounds 回到原样")
    eq(read(R), before_r, "B nova_pairs 回到原样")
    check(learned.generation() > gen, "B 撤销后重建索引")
    -- 第二个返回值：这次退格是不是作废了一次上屏（账是这个会话开的、记过上屏），存储没改过（撤了 0 个文件）也算；
    -- nova_pairs 据此通知 nova_lm。
    undo.begin(1)
    undo.committed()
    local count, valid = undo.undo(1)
    eq(tostring(count) .. "/" .. tostring(valid), "0/true", "B 作废了一次没学到东西的上屏")
    undo.begin(1)
    eq(select(2, undo.undo(1)), nil, "B 没上屏：第二个返回值是 nil")
    undo.begin(1)
    undo.committed()
    eq(select(2, undo.undo(2)), nil, "B 别的会话：第二个返回值是 nil")
    eq(select(2, undo.undo(1)), nil, "B 账已经作废：第二个返回值是 nil")
    eq(texts(learned.lookup("ubdk")), "首道!", "B 索引跟着回去：被退回照旧")
    check(learned.active("gvdh", "归档") and not learned.has("ubdk", "收到"), "B 索引跟着回去")
    eq(pairs_store.lookup("xyyu"), "星鱼", "B 单字组词的索引跟着回去")
    local starting = bounds.starting_with("lq")
    check(starting == nil or #starting == 0, "B 边界的索引跟着回去")
    eq(undo.undo(1), 0, "B 撤过一次账就没了")

    -- 反例：没上屏（只记了账）不撤。
    undo.begin(1)
    learned.put("lqrs", "六榕")
    eq(undo.undo(1), 0, "B 没上屏不撤")
    check(learned.has("lqrs", "六榕"), "B 没上屏：改动留着")
    -- 反例：中间隔了别的键（开了新账）不撤。
    undo.begin(1)
    learned.put("lqrs", "柳荣")
    undo.committed()
    undo.begin(1)
    eq(undo.undo(1), 0, "B 隔了别的键不撤")
    check(learned.has("lqrs", "柳荣"), "B 隔了别的键：改动留着")
    -- 反例：别的会话的退格不撤这个会话的账。
    undo.begin(1)
    learned.put("lqrs", "溜溜")
    undo.committed()
    eq(undo.undo(2), 0, "B 别的会话不撤")
    check(learned.has("lqrs", "溜溜"), "B 别的会话：改动留着")
    -- 上屏了但没学到东西：撤了 0 个文件，什么都不写。
    local now = read(L)
    undo.begin(1)
    undo.committed()
    eq(undo.undo(1), 0, "B 没学到东西")
    eq(read(L), now, "B 没学到东西：文件不动")
    -- 一个键里同一个文件改两次：回到第一次改之前。
    undo.begin(1)
    learned.put("lqrs", "甲乙")
    learned.remove("lqrs", "溜溜")
    undo.committed()
    eq(undo.undo(1), 1, "B 同一个文件只记一份")
    eq(read(L), now, "B 回到这个键之前")
    -- 学词前文件还不存在：撤销后没有条目（空文件）。
    remove(L)
    learned = restart()
    undo = require("nova_undo")
    undo.begin(1)
    learned.put("lqrs", "刘荣")
    undo.committed()
    eq(undo.undo(1), 1, "B 原来没有文件")
    check(not learned.has_any() and (read(L) or "") == "", "B 原来没有文件：撤销后没有条目")
    remove(L)
    remove(B)
    remove(R)
end

-- B2. 按键：nova_pairs 的按键处理（第一个处理器）开账、撤账；上屏通知记上屏。 -------------------------
local function test_undo_keys()
    local learned = restart()
    local pairs_store = require("nova_pairs")
    local function notifier()
        local list = {}
        return { connect = function(_, f)
            list[#list + 1] = f
            return { disconnect = function() end }
        end, fire = function(c) for _, f in ipairs(list) do f(c) end end }
    end
    local ctx = { input = "", options = {}, properties = {} }
    ctx.commit_notifier, ctx.update_notifier = notifier(), notifier()
    function ctx:is_composing() return self.input ~= "" end
    function ctx:get_commit_text() return self.text end
    function ctx:get_option(k) return self.options[k] or false end
    function ctx:get_property(k) return self.properties[k] or "" end
    function ctx:set_property(k, v) self.properties[k] = v end
    local env = { engine = { context = ctx } }
    pairs_store.init(env)
    -- 学词的上屏通知（nova_tree_keys 连在 nova_pairs 后面）：上屏「刘荣」时记一个学到的词。
    ctx.commit_notifier:connect(function(c)
        if c.text == "刘荣" then learned.put("lqrs", "刘荣") end
    end)
    local function key(code, opts)
        opts = opts or {}
        local k = { keycode = code }
        function k:release() return opts.release or false end
        function k:ctrl() return opts.ctrl or false end
        function k:alt() return false end
        function k:super() return false end
        assert(pairs_store.func(k, env) == 2, "处理器不吃键")
    end
    local function type_commit(code, text)
        for i = 1, #code do
            key(code:byte(i))
            ctx.input = ctx.input .. code:sub(i, i)
        end
        key(0x20)
        ctx.text = text
        ctx.input = ""
        ctx.commit_notifier.fire(ctx)
        ctx.update_notifier.fire(ctx)
    end
    local BACKSPACE, SHIFT = 0xff08, 0xffe1

    remove(L)
    type_commit("lqrs", "刘荣")
    check(learned.has("lqrs", "刘荣"), "B2 上屏学到")
    key(SHIFT)                          -- 单按修饰键不算别的键
    key(0x20, { release = true })       -- 松开不算
    key(BACKSPACE)
    check(not learned.has("lqrs", "刘荣"), "B2 上屏后紧跟退格：作废")
    -- 同时通知 GPT-2 插件撤掉这次上屏记下的复制加分、个人记忆、上文（nova_lm 下一个键时取走、清掉这个属性）。
    eq(ctx:get_property("nova_lm_undo"), "1", "B2 作废时通知 nova_lm")
    ctx.properties.nova_lm_undo = ""
    -- 反例：隔了别的键。
    type_commit("lqrs", "刘荣")
    key(0x2c)                           -- 逗号（标点直接上屏，不在组字）
    key(BACKSPACE)
    check(learned.has("lqrs", "刘荣"), "B2 隔了别的键不作废")
    eq(ctx:get_property("nova_lm_undo"), "", "B2 不作废时不通知 nova_lm")
    -- 反例：退格在组字中（删的是拼音）。
    learned.remove("lqrs", "刘荣")
    type_commit("lqrs", "刘荣")
    ctx.input = "a"
    key(BACKSPACE)
    ctx.input = ""
    check(learned.has("lqrs", "刘荣"), "B2 组字中的退格不作废")
    -- 反例：带 Control 的退格不算。
    learned.remove("lqrs", "刘荣")
    type_commit("lqrs", "刘荣")
    key(BACKSPACE, { ctrl = true })
    check(learned.has("lqrs", "刘荣"), "B2 Control+退格不作废")
    -- 作废以后再退格：账已经没了，不再改。
    learned.remove("lqrs", "刘荣")
    type_commit("lqrs", "刘荣")
    key(BACKSPACE)
    learned.put("lqrs", "六榕")
    key(BACKSPACE)
    check(learned.has("lqrs", "六榕") and not learned.has("lqrs", "刘荣"), "B2 连按两次退格只撤一次")
    pairs_store.fini(env)
    remove(L)
    remove(R)
end

-- C. 老用户迁移 --------------------------------------------------------------
local function test_migrate()
    local learned = restart()
    remove(L)
    local picked = lines({ "刘荣", "归档", "长城", "六榕", "我", "归档" })
    write(P, picked)
    local codes = { ["刘荣"] = "lqrs", ["归档"] = "gvdh", ["我"] = "wo" }
    local asked = {}
    local moved, skipped = learned.migrate(function(text)
        asked[#asked + 1] = text
        return codes[text]
    end)
    eq(moved, 3, "C 迁了几个（归档出现两次各算一次）")
    eq(skipped, 3, "C 没迁的：推不出编码、单字")
    eq(read(L), lines({ "lqrs\t刘荣\t0\t0", "gvdh\t归档\t0\t0" }), "C 迁过来的时间是 0、先后照 nova_picked")
    eq(read(P), picked, "C nova_picked.txt 不改")
    learned.refresh()
    check(learned.active("lqrs", "刘荣") and learned.active("gvdh", "归档"), "C 迁完查得到")
    -- 只跑一次：文件在了就不再迁。
    write(P, "立刻\n")
    eq(learned.migrate(function() return "like" end), nil, "C 文件在了不再迁")
    eq(read(L), lines({ "lqrs\t刘荣\t0\t0", "gvdh\t归档\t0\t0" }), "C 不再迁：文件不动")
    -- .bak 在（别的会话写到一半）也算已经有了。
    remove(L)
    write(L .. ".bak", "lqrs\t刘荣\t0\t0\n")
    learned = restart()
    eq(learned.migrate(function() return "like" end), nil, "C .bak 在不迁")
    eq(read(L), nil, "C .bak 在：不建文件")
    remove(L .. ".bak")
    -- 没有 nova_picked.txt：建一个空文件，以后不再迁。
    remove(P)
    learned = restart()
    local m, s = learned.migrate(function() error("不该问") end)
    check(m == 0 and s == 0 and read(L) == "", "C 没有旧文件：建空文件")
    remove(L)

    -- nova_learn.migrate：反查词典（ReverseLookup("nova_wx")，读音 `音节;辅助码`）推编码，多音字查 nova_word_readings.txt。
    local readings = {
        ["刘"] = "lq;dw lq;wd lq~", ["荣"] = "rs;cm rs;mb rs~",
        ["六"] = "lq;wb lq~ lu;wb lu~", ["榕"] = "rs;mr rs~",
        ["长"] = "ih;pd ih~ vh;pd vh~", ["城"] = "ig;tu ig~",
        ["好"] = "hk;nv hk~", ["了"] = "lc;aa le;aa",
        ["银"] = "yn;jx", ["行"] = "hh;xi xy;xi",
    }
    local opened = {}
    ReverseLookup = function(name)
        opened[#opened + 1] = name
        return { lookup = function(_, char) return readings[char] or "" end }
    end
    local f = assert(io.open(shared .. "/nova_word_readings.txt", "w"))
    f:write("# 注释\n长城\tvhig\n银行\tynhh,ynxy\n")
    f:close()
    write(P, lines({ "刘荣", "长城", "六榕", "好了", "银行", "未知" }))
    remove(L)
    learned = restart()
    local learn = require("nova_learn")
    moved, skipped = learn.migrate()
    eq(opened[1], "nova_wx", "C 反查词典用 nova_wx")
    eq(moved, 2, "C 推得出：每个字一个音节（刘荣）、多音字词在表里只有一种读法（长城）")
    eq(skipped, 4, "C 推不出：多音字不在表里（六榕、好了）、表里有几种读法（银行）、查不到的字（未知）")
    eq(read(L), lines({ "lqrs\t刘荣\t0\t0", "vhig\t长城\t0\t0" }), "C 迁过来的")
    eq(learn.migrate(), nil, "C 一个进程里只跑一次")
    -- 已经迁过（文件在）：重启后不再迁，也不打开反查词典。
    opened = {}
    learned = restart()
    learn = require("nova_learn")
    eq(learn.migrate(), nil, "C 文件在了：不迁")
    eq(#opened, 0, "C 文件在了：不打开反查词典")
    -- 反查词典打不开：不迁，不建文件，不出错。
    remove(L)
    learned = restart()
    learn = require("nova_learn")
    ReverseLookup = function() error("打不开") end
    eq(learn.migrate(), nil, "C 反查词典打不开")
    eq(read(L), nil, "C 反查词典打不开：不建文件")
    ReverseLookup = nil
    os.remove(shared .. "/nova_word_readings.txt")
    remove(P)
end

-- D. nova_sentences 按位置规则并进学到的词 ------------------------------------
local function test_positions()
    local learned = restart()
    remove(L)
    local sentences = require("nova_sentences")
    -- 常用词（learned_order 的定义：nova_lexicon.txt 里 COMMON_COUNT 次以上的多字词）也给 nova_learn 用
    -- （换掉学过的词时，常用词不标被退回）。还没 init 时自己读词表。
    eq(table.concat({ tostring(sentences.is_common("收到")), tostring(sentences.is_common("立刻")),
                      tostring(sentences.is_common("首道")), tostring(sentences.is_common("刘荣")),
                      tostring(sentences.is_common("一")) }, ","),
        "true,true,false,false,false", "D is_common：收到、立刻是，首道（30 次）、不在词表的、单字不是")
    -- 翻译器桩：编码 → { {文字, 止, quality, 类型} ... }，照顺序给。
    local DATA = {}
    local queries = 0
    Segment = function(a, b) return { _start = a, _end = b } end
    Set = function(t) return t end
    Candidate = function(kind, a, b, text) return { type = kind, _start = a, _end = b, text = text } end
    Component = { Translator = function() return { query = function(_, key)
        queries = queries + 1
        local list, i = DATA[key] or {}, 0
        return { iter = function()
            return function()
                i = i + 1
                local c = list[i]
                if c then return { text = c[1], _end = c[2], quality = c[3], type = c[4] or "phrase" } end
            end, nil
        end }
    end } end }
    local function notifier() return { connect = function() return { disconnect = function() end } end } end
    local ctx = { input = "", properties = {}, options = {} }
    ctx.commit_notifier, ctx.update_notifier = notifier(), notifier()
    function ctx:get_property(k) return self.properties[k] end
    function ctx:set_property(k, v) self.properties[k] = v end
    function ctx:get_option(k) return self.options[k] or false end
    local env = { engine = { context = ctx, schema = { config = {
        get_double = function() return nil end, get_bool = function() return false end } } } }
    sentences.init(env)
    local function words(input, tokens, count)
        ctx.input = input
        env.cache, env.cache_size, env.raw, env.raw_size, env.orig, env.aux_chars = {}, 0, {}, 0, {}, {}
        learned.refresh()
        local by_end = sentences._words_from(env, tokens, 1)
        local list, scores = {}, {}
        for _, item in ipairs(by_end[count] or {}) do
            list[#list + 1] = item[1]
            scores[item[1]] = item[2]
        end
        return table.concat(list, ","), scores
    end

    DATA.ubdk = { { "收到", 4, 1.0008 }, { "受到", 4, 1.0005 }, { "瘦到", 4, 1.0 }, { "守道", 4, 1.0 }, { "首道", 4, 1.0 },
                  { "手", 2, 0.5006 } }
    DATA.lqrs = { { "六榕", 4, 1.0 }, { "六", 2, 0.5003 }, { "刘", 2, 0.5001 } }

    -- 没有学到的词：照翻译器的顺序。
    eq(words("ubdk", { "ub", "dk" }, 2), "收到,受到,瘦到,守道,首道", "D 没有学到的词")
    -- 原首选（收到）是常用词：它第 1 位，学到的首道第 2 位，分数比收到低。
    learned.put("ubdk", "首道")
    local list, scores = words("ubdk", { "ub", "dk" }, 2)
    eq(list, "收到,首道,受到,瘦到,守道", "D 常用词第 1 位、学到的第 2 位")
    check(scores["首道"] < scores["收到"], "D 第 2 位的分数比原首选低")
    -- 选多少次都不升第 1 位；几个学到的词，最近选的在前。
    tick(5)
    learned.put("ubdk", "守道")
    tick(5)
    learned.put("ubdk", "首道")
    learned.put("ubdk", "首道")
    eq(words("ubdk", { "ub", "dk" }, 2), "收到,首道,守道,受到,瘦到", "D 选多次仍是第 2 位，最近选的在前")
    tick(5)
    learned.put("ubdk", "守道")
    eq(words("ubdk", { "ub", "dk" }, 2), "收到,守道,首道,受到,瘦到", "D 最近选的在前")
    -- 学到的词是词表里也有的常用词（受到）：原首选照样第 1 位。
    tick(5)
    learned.put("ubdk", "受到")
    eq(words("ubdk", { "ub", "dk" }, 2), "收到,受到,守道,首道,瘦到", "D 学到的是常用词也只到第 2 位")

    -- 原首选（六榕）不是常用词：学到的刘荣第 1 位，分数比原首选高；原首选紧跟着。
    learned.put("lqrs", "刘荣")
    list, scores = words("lqrs", { "lq", "rs" }, 2)
    eq(list, "刘荣,六榕", "D 原首选不是常用词：学到的第 1 位")
    check(scores["刘荣"] > scores["六榕"], "D 第 1 位的分数比原首选高")
    -- 被退回：排到原首选后面。
    learned.reject("lqrs", "刘荣")
    list, scores = words("lqrs", { "lq", "rs" }, 2)
    eq(list, "六榕,刘荣", "D 被退回的在原首选后面")
    check(scores["刘荣"] < scores["六榕"], "D 被退回的分数比原首选低")
    -- 两个学到的、一个被退回：没被退回的在前，原首选，再是被退回的。
    tick(5)
    learned.put("lqrs", "柳荣")
    eq(words("lqrs", { "lq", "rs" }, 2), "柳荣,六榕,刘荣", "D 学到的、原首选、被退回的")
    -- 句子里的一段（lqrs 后面还有字）：同样的规则。
    DATA.lqrsbkdk = { { "六榕", 4, 0.5 }, { "六", 2, 0.25 } }
    eq(words("lqrsbkdk", { "lq", "rs", "bk", "dk" }, 2), "柳荣,六榕,刘荣", "D 句子里的一段同样排")
    -- 原首选不在词里（翻译器只给整句 sentence）：补进去，学到的在它前面。
    learned.remove("lqrs", "柳荣")
    learned.put("lqrs", "刘荣")
    DATA.lqrs = { { "六荣", 4, 1.0, "sentence" }, { "六", 2, 0.5003 } }
    eq(words("lqrs", { "lq", "rs" }, 2), "刘荣,六荣", "D 原首选只是整句：补进来")
    DATA.lqrs = { { "六榕", 4, 1.0 }, { "六", 2, 0.5003 }, { "刘", 2, 0.5001 } }

    -- 辅助码：打了辅助码的音节，学到的词对应的字要在「音节 + 辅助码」的翻译器结果里。
    learned.put("like", "李克")
    learned.put("like", "立刻")
    DATA.like = { { "立刻", 4, 1.0 }, { "李", 2, 0.5 } }
    DATA.liRke = { { "李克", 5, 1.0 }, { "李", 3, 0.5 } }
    DATA.liR = { { "李", 3, 0.5 }, { "里", 3, 0.4 } }
    DATA.liPke = { { "立刻", 5, 1.0 }, { "立", 3, 0.5 } }
    DATA.liP = { { "立", 3, 0.5 } }
    list = words("liRke", { "liR", "ke" }, 2)
    check(list:find("李克", 1, true) and not list:find("立刻", 1, true), "D 辅助码 R：李克进、立刻不进：" .. list)
    list = words("liPke", { "liP", "ke" }, 2)
    check(list:find("立刻", 1, true) and not list:find("李克", 1, true), "D 辅助码 P：立刻进、李克不进：" .. list)
    DATA.keR = {}
    DATA.likeR = { { "立", 2, 0.5 } }
    list = words("likeR", { "li", "keR" }, 2)
    check(not list:find("李克", 1, true) and not list:find("立刻", 1, true), "D 反例：辅助码对不上都不进：" .. list)

    -- 学到的词不做二次切分（lexicon_split）：翻译器整句里一段「切瓷器」不在词表里、后半截「瓷器」在，平常切成 1+2；
    -- 是学到的词（这里是被退回的，不会被换成首选）时整块保留。_build_tree 的候选是桩，没有分词信息，整段算一段。
    local function blocks_of(tree)
        local out = {}
        for line in (tree or ""):gmatch("[^\n]+") do
            local fields = {}
            for field in line:gmatch("[^\t]+") do fields[#fields + 1] = field end
            out[#out + 1] = fields[5]:match("^[^\31]*")
        end
        return table.concat(out, "|")
    end
    local function tree_of(input, tokens, text)
        ctx.input = input
        ctx.properties = {}
        env.cache, env.cache_size, env.raw, env.raw_size, env.orig, env.aux_chars = {}, 0, {}, 0, {}, {}
        env.weights, env.decoded, env.valid, env.fixes = {}, {}, {}, {}
        learned.refresh()
        local cand = { text = text, _end = #input, _start = 0, preedit = input }
        local tree = sentences._build_tree(env, tokens, { _start = 0, _end = #input }, cand, #input, false)
        return blocks_of(tree), tree or ""
    end
    DATA.qxciqi = { { "切瓷器", 6, 1.0, "sentence" } }
    eq(tree_of("qxciqi", { "qx", "ci", "qi" }, "切瓷器"), "切|瓷器", "D 反例：不是学到的词，照词表切成 1+2")
    learned.put("qxciqi", "切瓷器")
    learned.reject("qxciqi", "切瓷器")
    eq(tree_of("qxciqi", { "qx", "ci", "qi" }, "切瓷器"), "切瓷器", "D 学到的词不二次切分")
    -- 块上是学到的词（没被退回）：标 w，nova_lm_filter 不改它；被退回的不标。
    local _, tree = tree_of("qxciqi", { "qx", "ci", "qi" }, "切瓷器")
    local flags = tree:match("^([^\t]*)") or ""
    check(flags ~= "" and not flags:match("^[^a]*w"), "D 被退回的不标 w：" .. flags)
    learned.put("qxciqi", "切瓷器")
    local blocks
    blocks, tree = tree_of("qxciqi", { "qx", "ci", "qi" }, "切瓷器")
    flags = tree:match("^([^\t]*)") or ""
    check(blocks == "切瓷器" and flags:match("^[^a]*w"), "D 学到的词标 w：" .. tree)
    learned.remove("qxciqi", "切瓷器")

    -- 每键不读文件：学到的词查的是内存里的索引（同一个键里文件被别人改了也照旧）。
    write(L, "")
    ctx.input = "lqrs"
    env.cache, env.cache_size, env.raw, env.raw_size, env.orig, env.aux_chars = {}, 0, {}, 0, {}, {}
    local by_end = sentences._words_from(env, { "lq", "rs" }, 1)
    eq(by_end[2][1][1], "刘荣", "D 不在每次查词时读文件")
    remove(L)
end

local ok, err = pcall(function()
    test_store()
    test_undo()
    test_undo_keys()
    test_migrate()
    test_positions()
end)
os.execute("rm -rf '" .. root .. "'")
if not ok then error(err, 0) end
print(string.format("PASS %d learned checks (nova_learned, nova_undo, migrate, nova_sentences 位置规则)", n))
