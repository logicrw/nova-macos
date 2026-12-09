-- Run from the repo root: lua scripts/test-learning.lua (Lua 5.3+).
-- 学词的特征测试：nova_tree_keys 上屏时把学到的词记进 nova_learned、学边界记进 nova_bounds，上屏时退回，删词，
-- 老用户迁移，上屏后退格作废。
-- 钉的是现在的规则（nova_learn_policy 文件头的七条，阶段 4a），看起来像缺陷的也照钉：哪条要改，先改这里再改代码。
-- 阶段 4a 起 librime 的用户词库关掉了：不再建 Memory、不再查辅助码、不再写用户词库、forget、finish_session；
-- nova_words.txt、nova_picked.txt 不再读写（文件留着；nova_picked.txt 只在迁移时读一次），用例里看它们原样不动。
--
-- 只从外部入口驱动：按键（nova_tree_keys.func，退格作废的用例还有 nova_pairs.func）和上屏通知（commit_notifier）。
-- 断言的是：
--   1. 一条按先后记下的轨迹：存储模块的写操作（nova_learned 的 put / reject / remove、nova_bounds 的 put / drop /
--      drop_block、nova_pairs 的 remove，在模块表上包一层记下来，模块本身不改）；ctx:select、engine:commit_text、
--      ctx:clear；log.error、log.info；调了 Memory 也记一笔（不该再调）。
--   2. nova_bounds.txt / nova_learned.txt 的内容（nil 表示文件不存在），nova_words.txt、nova_picked.txt 不存在；
--      删词的用例还看 nova_pairs.txt。
--   3. 用得到的 ctx 属性，含给 GPT-2 插件（nova_lm）的通知：nova_lm_forget（删词、退回的词）、nova_lm_chosen
--      （整段选的备选，上屏通知时还在）、nova_lm_undo（上屏后紧跟退格）。
-- 桩：
--   rime_api 的用户目录是临时目录，每个用例一个；os.time 是假时钟（nova_learned 记的时间就是它）；
--   每个用例把 nova_ 模块全部重新加载。
--   没有反查词典（ReverseLookup 是 nil）：老用户迁移推不出编码，什么都不迁、不建文件；迁移的用例自己装一个。
--   词块树（nova_tree）由用例直接写，等于 nova_sentences 这次画出来的树：第一个标记是 1 表示用户选过（固定段），
--   t 是打错键的原样字母块，f 是焦点，o 是挂候选列的块；键里有大写字母表示打过辅助码。
--   ctx:select(i)：记一笔，然后照 librime 的做法，选的候选盖住整段输入时就上屏它（走 commit_notifier）。
--   librime 自己上屏（Context::Commit）：设好上屏文字、发 commit_notifier、清空输入、发 update_notifier。
--   engine:commit_text 只记一笔，不发 commit_notifier（librime 也不发）。
package.path = "nova-schema/lua/?.lua;" .. package.path

local root = os.tmpname()
os.remove(root)
assert(os.execute("mkdir -p '" .. root .. "'"))
local dir = root
rime_api = {
    get_user_data_dir = function() return dir end,
    get_shared_data_dir = function() return root end,
}
-- 被换掉的原字是不是常用词（nova_learn 的 state.common，用 nova_sentences 的 is_common）要查词表：共享目录里放真的
-- nova_lexicon.txt（立刻 5871 次、收到 1823 次是常用词；首道 30 次不是，鬼当、李克不在里面）。
assert(os.execute("cp nova-schema/nova_lexicon.txt '" .. root .. "/'"))

local clock = 1000000
os.time = function() return clock end

local trace = {}
local function note(line) trace[#trace + 1] = line end

log = {
    error = function(msg) note("log.error " .. tostring(msg)) end,
    warning = function() end,
    info = function(msg) note("log.info " .. tostring(msg)) end,
}

-- 用户词库关掉了：不该再建 Memory。建了就记一笔，轨迹对不上。
Memory = function()
    note("Memory called")
    return {}
end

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

local B, L, W, P, R = "nova_bounds.txt", "nova_learned.txt", "nova_words.txt", "nova_picked.txt", "nova_pairs.txt"

-- 每个用例：新的用户目录、新加载的模块，存储模块的写操作记进轨迹，没有反查词典。
-- config.bounds_throws = k：前 k 次 bounds.put 记一笔后抛错（看出错时哪些还做、哪些不做）。
-- config.fails = { [轨迹的一行] = true }：存储模块的写操作记下这一行后抛错（「<这一行> 出错」）。
local tree_keys
local case_no = 0
local bounds_throws = 0
local function fresh(config)
    case_no = case_no + 1
    dir = root .. "/case" .. case_no
    assert(os.execute("mkdir -p '" .. dir .. "'"))
    for name in pairs(package.loaded) do
        if name:match("^nova_") then package.loaded[name] = nil end
    end
    ReverseLookup = nil
    tree_keys = require("nova_tree_keys")
    local bounds, learned = require("nova_bounds"), require("nova_learned")
    local pairs_store = require("nova_pairs")
    local fails = config and config.fails or {}
    local function traced(line)
        note(line)
        if fails[line] then error(line .. " 出错", 0) end
    end
    local put, drop, drop_block = bounds.put, bounds.drop, bounds.drop_block
    bounds_throws = config and config.bounds_throws or 0
    bounds.put = function(l, lt, r, rt)
        note(string.format("bounds.put %s %s %s %s", l, lt, r, rt))
        if bounds_throws > 0 then
            bounds_throws = bounds_throws - 1
            error("bounds.put 出错", 0)
        end
        return put(l, lt, r, rt)
    end
    bounds.drop = function(key)
        note("bounds.drop " .. key:gsub("\t", " "))
        return drop(key)
    end
    bounds.drop_block = function(code, text)
        traced(string.format("bounds.drop_block %s %s", code, text))
        return drop_block(code, text)
    end
    local lput, lreject, lremove = learned.put, learned.reject, learned.remove
    learned.put = function(code, text)
        traced(string.format("learned.put %s %s", code, text))
        return lput(code, text)
    end
    learned.reject = function(code, text)
        traced(string.format("learned.reject %s %s", code, text))
        return lreject(code, text)
    end
    learned.remove = function(code, text)
        traced(string.format("learned.remove %s %s", code, text))
        return lremove(code, text)
    end
    local rremove = pairs_store.remove
    pairs_store.remove = function(code, text)
        traced(string.format("pairs.remove %s %s", code, text))
        return rremove(code, text)
    end
    trace = {}
    clock = clock + 100
end

local function notifier()
    local list = {}
    return {
        connect = function(_, f)
            list[#list + 1] = f
            return { disconnect = function() end }
        end,
        fire = function(c) for _, f in ipairs(list) do f(c) end end,
    }
end

local function librime_commit(ctx, text)
    ctx.commit_text = text
    ctx.commit_notifier.fire(ctx)
    ctx.input = ""
    ctx.update_notifier.fire(ctx)
end

-- 一次输入：input 是引擎里的编码；opts.tree 是词块树；opts.cands 是候选菜单 { 文字, 起, 止 }；
-- opts.cursor 是 nova_cursor；opts.props 是别的属性。init 照真的那样连上两个通知。
-- opts.pairs：先 init nova_pairs（schema 里它是第一个处理器，上屏通知也先连上），退格作废的用例用。
local function start(input, opts)
    opts = opts or {}
    local ctx = { input = input, caret_pos = #input, options = { zrm = true },
                  properties = { nova_keymap_dirs = "", nova_plugins_gen = "learning" } }
    ctx.commit_notifier, ctx.update_notifier = notifier(), notifier()
    local cands = {}
    for _, c in ipairs(opts.cands or {}) do cands[#cands + 1] = { text = c[1], _start = c[2], _end = c[3] } end
    local seg = { _start = 0, _end = #input, selected_index = 0 }
    seg.menu = {
        prepare = function(_, n) return math.min(n, #cands) end,
        get_candidate_at = function(_, i) return cands[i + 1] end,
    }
    -- 段跟着输入走（librime 改了输入会重新分段）：光标处插入字母以后，段也到新的末尾。
    ctx.composition = { back = function()
        if ctx.input == "" then return nil end
        seg._end = #ctx.input
        return seg
    end }
    function ctx:get_property(k) return self.properties[k] or "" end
    function ctx:set_property(k, v) self.properties[k] = v end
    function ctx:get_option(k) return self.options[k] == true end
    function ctx:set_option(k, v) self.options[k] = v end
    function ctx:is_composing() return self.input ~= "" end
    function ctx:get_commit_text() return self.commit_text end
    function ctx:refresh_non_confirmed_composition() end
    function ctx:pop_input(n)
        self.input = self.input:sub(1, #self.input - n)
        seg._end = #self.input
    end
    function ctx:push_input(s)
        self.input = self.input .. s
        seg._end = #self.input
    end
    function ctx:clear()
        note("ctx:clear")
        self.input = ""
        self.update_notifier.fire(self)
    end
    function ctx:select(i)
        note("ctx:select " .. i)
        local cand = cands[i + 1]
        if cand and cand._start == 0 and cand._end == #self.input then librime_commit(self, cand.text) end
    end
    function ctx:commit() librime_commit(self, cands[1] and cands[1].text or self.input) end
    local env = { engine = { context = ctx,
                             schema = { config = { get_bool = function(_, k) return k == "nova_tree/enabled" end } } } }
    function env.engine.commit_text(_, text) note("commit_text " .. text) end
    if opts.pairs then require("nova_pairs").init(env) end
    tree_keys.init(env)
    ctx.properties.nova_tree = opts.tree or ""
    if opts.cursor then ctx.properties.nova_cursor = tostring(opts.cursor) end
    for k, v in pairs(opts.props or {}) do ctx.properties[k] = v end
    return ctx, env
end

local SPACE, DELETE, BRACKET_LEFT, BRACKET_RIGHT = 0x20, 0xffff, 0x5b, 0x5d
local UP, DOWN, LEFT, BACKSPACE = 0xff52, 0xff54, 0xff51, 0xff08
local function make_key(code, mods)
    mods = mods or {}
    local key = { keycode = code }
    function key:release() return false end
    function key:super() return false end
    function key:shift() return mods.shift == true end
    function key:alt() return mods.alt == true end
    function key:ctrl() return mods.ctrl == true end
    return key
end
local function press(env, code, mods)
    return tree_keys.func(make_key(code, mods), env)
end
local function digit(env, n) return press(env, 0x30 + n) end
-- 照处理器的先后：nova_pairs 先看这个键（开一本新账、退格时撤销），再交给 nova_tree_keys。
local function press_all(env, code, mods)
    local key = make_key(code, mods)
    assert(require("nova_pairs").func(key, env) == 2, "nova_pairs 不吃键")
    return tree_keys.func(key, env)
end

-- 树的一行：标记、起、止、键、文字、备选 { 文字, 止, 起 }。
local SEP = "\31"
local function block(flags, from, to, key, text, alts)
    local fields = { flags, tostring(from), tostring(to), key, text }
    for _, a in ipairs(alts or {}) do
        fields[#fields + 1] = a[1] .. SEP .. SEP .. a[2] .. (a[3] and (SEP .. a[3]) or "")
    end
    return table.concat(fields, "\t")
end
local function tree(...) return table.concat({ ... }, "\n") end

-- 记成学到的词：轨迹里的一行。
local function learnt(code, text) return "learned.put " .. code .. " " .. text end
-- nova_learned.txt 的一行：编码、文字、最近一次手动选的时间（默认是现在的假时钟）、被退回。
-- picks：手动选过的次数，1 次（默认）不写这一列。
local function row(code, text, time, rejected, picks)
    local fields = { code, text, tostring(time or clock), rejected and "1" or "0" }
    if picks and picks > 1 then fields[5] = tostring(picks) end
    return table.concat(fields, "\t") .. "\n"
end

local n = 0
local function check(cond, msg)
    if not cond then error(msg, 2) end
    n = n + 1
end
local function eq(got, want, msg)
    if got ~= want then
        error(string.format("%s\n  got:  %q\n  want: %q", msg, tostring(got), tostring(want)), 2)
    end
    n = n + 1
end

local function flatten(list, out)
    out = out or {}
    for _, item in ipairs(list) do
        if type(item) == "table" then flatten(item, out) else out[#out + 1] = item end
    end
    return out
end

local function expect(want, msg)
    want = flatten(want)
    local size = math.max(#want, #trace)
    for i = 1, size do
        if want[i] ~= trace[i] then
            local lines = { msg, string.format("  轨迹第 %d 行不同：got %s, want %s", i, tostring(trace[i]), tostring(want[i])),
                            "  got:" }
            for j, l in ipairs(trace) do lines[#lines + 1] = string.format("    %3d %s", j, l) end
            lines[#lines + 1] = "  want:"
            for j, l in ipairs(want) do lines[#lines + 1] = string.format("    %3d %s", j, l) end
            error(table.concat(lines, "\n"), 2)
        end
    end
    n = n + 1
    trace = {}
end

-- nova_bounds.txt、nova_learned.txt 的内容；nova_words.txt、nova_picked.txt 不再写，应当不存在
-- （预先放了这两个文件的用例自己看它们原样不动）。
local function files(b, l, msg)
    eq(read(B), b, msg .. "：nova_bounds.txt")
    eq(read(L), l, msg .. "：nova_learned.txt")
    eq(read(W), nil, msg .. "：nova_words.txt 不再写")
    eq(read(P), nil, msg .. "：nova_picked.txt 不再写")
end

local function run()
    -- 1. 普通上屏，没改过任何块：什么都不学。空格交给 librime 上屏（返回 2）。
    do
        fresh()
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0oa0", 0, 4, "gvdh", "归档", { { "鬼当", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } } })
        eq(press(env, SPACE), 2, "1 空格交给 librime")
        librime_commit(ctx, "归档按钮")
        expect({}, "1 普通上屏什么都不学")
        files(nil, nil, "1")
        eq(ctx:get_property("nova_tree"), "", "1 上屏后清掉树")
    end

    -- 1b. 空格上屏、末尾有半个音节（commit_before_pending）：前面完整的部分照「整段换备选」上屏，
    -- 但不是用户选的，整段文字本身不学（规则 2），只走 ctx:select 上屏；树上没有选过的块，上屏通知里也不学。
    do
        fresh()
        local ctx, env = start("gvdhx", {
            tree = tree(block("0oa0", 0, 4, "gvdh", "归档")),
            cands = { { "归档", 0, 4 } } })
        eq(press(env, SPACE), 1, "1b 空格由 nova_tree_keys 接")
        expect({ "ctx:select 0" }, "1b 末尾半个音节：整段文字不学")
        files(nil, nil, "1b")
        eq(ctx.input, "x", "1b 半个音节留下")
    end

    -- 1c. 有打错键的原样字母块：第一次空格只算改法，第二次空格前面的字照「整段换备选」上屏（同 1b，不学），
    -- 原样字母另外 commit_text。
    do
        fresh()
        local ctx, env = start("gvdhxq", {
            tree = tree(block("0oa0", 0, 4, "gvdh", "归档"), block("0ta0", 4, 6, "xq", "xq")),
            cands = { { "归档", 0, 4 } } })
        eq(press(env, SPACE), 1, "1c 第一次空格")
        expect({}, "1c 第一次空格不学")
        eq(ctx:get_property("nova_fix_full"), "gvdhxq", "1c 第一次空格记下 nova_fix_full")
        eq(press(env, SPACE), 1, "1c 第二次空格")
        expect({ "ctx:select 0", "commit_text xq" }, "1c 打错键的尾巴：整段文字不学")
        files(nil, nil, "1c")
    end

    -- 1d. 同 1b，树上有用户选过的块：整段文字不学，选过的块在上屏通知里照规则 3 学（规则 2），记进 nova_learned。
    do
        fresh()
        local ctx, env = start("gvdhannqx", {
            tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0oa0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } } })
        eq(press(env, SPACE), 1, "1d 空格由 nova_tree_keys 接")
        expect({ "ctx:select 0", learnt("gvdh", "归档") }, "1d 末尾半个音节：只学选过的块")
        files(nil, row("gvdh", "归档"), "1d")
        eq(ctx.input, "x", "1d 半个音节留下")
    end

    -- 1e. 同 1c，树上有用户选过的块：上屏通知里只看已经上屏的这一段（打错键的尾巴不在里面），选过的块照学。
    do
        fresh()
        local _, env = start("gvdhxq", {
            tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0ta0", 4, 6, "xq", "xq")),
            cands = { { "归档", 0, 4 } } })
        press(env, SPACE)
        expect({}, "1e 第一次空格不学")
        press(env, SPACE)
        expect({ "ctx:select 0", learnt("gvdh", "归档"), "commit_text xq" }, "1e 打错键的尾巴：只学选过的块")
        files(nil, row("gvdh", "归档"), "1e")
    end

    -- 2a. 在树里把「鬼当」整块换成 2 字词「归档」再上屏：选词当下不学，只记下这个范围原来显示的字（nova_replaced）；
    -- 上屏时问一次原字是不是 gvdh 学到的词（不是），换上的「归档」一次就记进 nova_learned（阶段 4a 去掉了
    -- 「2 字换词要选满 2 次」，规则 4）。不记 nova_bounds（规则 1）。过一会儿再选一次：时间刷新，还是一行。
    do
        fresh()
        local opts = {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "归档", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 }
        local ctx, env = start("gvdhannq", opts)
        eq(digit(env, 1), 1, "2a 选词")
        expect({}, "2a 选词当下不学")
        check(ctx:get_property("nova_pins"):find("0:4:gvdh:h:归档\n", 1, true), "2a 选的词固定下来")
        eq(ctx:get_property("nova_cursor"), "5", "2a 选整块后焦点挪到下一块")
        eq(ctx:get_property("nova_focus_next"), "4:gvdhannq", "2a 记下下一块的起点")
        eq(ctx:get_property("nova_replaced"), "0:4:gvdh:鬼当\t归档\n", "2a 记下原来显示的字")
        -- nova_sentences 按固定段重新画树：选过的块标 1。
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮"))
        librime_commit(ctx, "归档按钮")
        expect({ learnt("gvdh", "归档") }, "2a 第 1 次上屏就记")
        files(nil, row("gvdh", "归档"), "2a 第 1 次")
        eq(ctx:get_property("nova_replaced"), "", "2a 上屏后清掉 nova_replaced")

        clock = clock + 5
        ctx, env = start("gvdhannq", opts)
        digit(env, 1)
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮"))
        librime_commit(ctx, "归档按钮")
        expect({ learnt("gvdh", "归档") }, "2a 第 2 次上屏：再记一次")
        files(nil, row("gvdh", "归档", nil, false, 2), "2a 第 2 次：时间刷新、还是一行、次数 2")
    end

    -- 2b. 选过的块（没有换词记录）在右边：只记这个词，不带左邻块记 nova_bounds（规则 1）。
    do
        fresh()
        local ctx = start("gvdhannq", {
            tree = tree(block("0a0", 0, 4, "gvdh", "归档"), block("1a0", 4, 8, "annq", "按钮")) })
        librime_commit(ctx, "归档按钮")
        expect({ learnt("annq", "按钮") }, "2b 不带左邻块")
        files(nil, row("annq", "按钮"), "2b")
    end

    -- 2c. 没有邻块、满 3 个音节：不再从中间拆成两半记 nova_bounds（规则 1），整段记成学到的词。
    do
        fresh()
        local ctx = start("vfjytjzo", { tree = tree(block("1a0", 0, 8, "vfjytjzo", "震惊瘫坐")) })
        librime_commit(ctx, "震惊瘫坐")
        expect({ learnt("vfjytjzo", "震惊瘫坐") }, "2c 4 个音节不拆")
        files(nil, row("vfjytjzo", "震惊瘫坐"), "2c")

        fresh()
        ctx = start("xmuiqi", { tree = tree(block("1a0", 0, 6, "xmuiqi", "显示器")) })
        librime_commit(ctx, "显示器")
        expect({ learnt("xmuiqi", "显示器") }, "2c 3 个音节不拆")
        files(nil, row("xmuiqi", "显示器"), "2c 3 个音节")
    end

    -- 2d. 没有邻块、只有 2 个音节：不记 nova_bounds，只记词。
    do
        fresh()
        local ctx = start("gvdh", { tree = tree(block("1a0", 0, 4, "gvdh", "归档")) })
        librime_commit(ctx, "归档")
        expect({ learnt("gvdh", "归档") }, "2d 2 个音节没有邻块")
        files(nil, row("gvdh", "归档"), "2d")
    end

    -- 3a. 只改一个字、右邻块 2 个音节以上：什么都不留（规则 1：不记 nova_bounds；规则 3：单独一个单音节块不学）。
    do
        fresh()
        local ctx = start("lqannq", { tree = tree(block("1a0", 0, 2, "lq", "刘"), block("0a0", 2, 6, "annq", "按钮")) })
        librime_commit(ctx, "刘按钮")
        expect({}, "3a 单字 + 右邻 2 音节")
        files(nil, nil, "3a")
    end

    -- 3b. 右邻块只有 1 个音节：同样什么都不留。
    do
        fresh()
        local ctx = start("like", { tree = tree(block("1a0", 0, 2, "li", "立"), block("0a0", 2, 4, "ke", "刻")) })
        librime_commit(ctx, "立刻")
        expect({}, "3b 单字 + 右邻 1 音节")
        files(nil, nil, "3b")
    end

    -- 4. 相邻两块都选过、含单音节块：拼成一段记成学到的词（规则 3），不记 nova_bounds（规则 1）。
    do
        fresh()
        local ctx = start("likeuo", { tree = tree(block("1a0", 0, 2, "li", "李"), block("1a0", 2, 4, "ke", "克"),
                                                 block("0a0", 4, 6, "uo", "说")) })
        librime_commit(ctx, "李克说")
        expect({ learnt("like", "李克") }, "4 相邻选过的单字拼成一段")
        files(nil, row("like", "李克"), "4")
    end

    -- 4b. 相邻选过的块全是 2 个音节以上：各记各的，不拼（规则 3）。
    do
        fresh()
        local ctx = start("gvdhannq", { tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("1a0", 4, 8, "annq", "按钮")) })
        librime_commit(ctx, "归档按钮")
        expect({ learnt("gvdh", "归档"), learnt("annq", "按钮") }, "4b 各记各的")
        files(nil, row("gvdh", "归档") .. row("annq", "按钮"), "4b")
    end

    -- 4c. 含单音节块的一串超过 6 个音节：整串不学（规则 3）。
    do
        fresh()
        local ctx = start("gvdhannqfhzlgv", { tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("1a0", 4, 8, "annq", "按钮"),
                                                         block("1a0", 8, 12, "fhzl", "放在"), block("1a0", 12, 14, "gv", "归")) })
        librime_commit(ctx, "归档按钮放在归")
        expect({}, "4c 拼起来超过 6 个音节")
        files(nil, nil, "4c")
    end

    -- 4d. 全是 2 个音节的一串超过 6 个音节：各块各自学（6 个音节的上限只管拼出来的词）。
    do
        fresh()
        local ctx = start("gvdhannqfhzlxmui", { tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("1a0", 4, 8, "annq", "按钮"),
                                                           block("1a0", 8, 12, "fhzl", "放在"), block("1a0", 12, 16, "xmui", "显示")) })
        librime_commit(ctx, "归档按钮放在显示")
        expect({ learnt("gvdh", "归档"), learnt("annq", "按钮"),
                 learnt("fhzl", "放在"), learnt("xmui", "显示") }, "4d 各块各自学")
        files(nil, row("gvdh", "归档") .. row("annq", "按钮") .. row("fhzl", "放在") .. row("xmui", "显示"), "4d")
    end

    -- 5a. 打过辅助码的块（键里有大写字母，没选过也算）：一次就记，不记 nova_bounds。记下的编码不带辅助码。
    do
        fresh()
        local ctx = start("gvAdhannq", {
            tree = tree(block("0a0", 0, 5, "gvAdh", "归档"), block("0a0", 5, 9, "annq", "按钮")) })
        librime_commit(ctx, "归档按钮")
        expect({ learnt("gvdh", "归档") }, "5a 打过辅助码的块")
        files(nil, row("gvdh", "归档"), "5a")
    end

    -- 5b. ] 并出来的块：按 ] 记下 nova_resized、nova_merged；nova_sentences 把并好的块当固定段画成选过的（标 1），
    -- 上屏时 learn_bounds 记这条边界，learn_words 只记词（规则 1），一次就记（规则 4）。
    do
        fresh()
        local ctx, env = start("lqrsbkdk", {
            tree = tree(block("0fa0", 0, 2, "lq", "刘"), block("0a0", 2, 4, "rs", "荣"), block("0a0", 4, 8, "bkdk", "报道")),
            cands = { { "刘荣报道", 0, 8 } }, cursor = 2 })
        eq(press(env, BRACKET_RIGHT), 1, "5b 按 ]")
        expect({}, "5b 按 ] 当下不学")
        eq(ctx:get_property("nova_resized"), "4:lqrsbk\n", "5b nova_resized")
        eq(ctx:get_property("nova_merged"), "0:4\n", "5b nova_merged")
        eq(ctx:get_property("nova_shrunk"), "", "5b 不是 [ 留下的")
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "lqrs", "刘荣"), block("0a0", 4, 8, "bkdk", "报道"))
        librime_commit(ctx, "刘荣报道")
        expect({ "bounds.put lqrs 刘荣 bkdk 报道", learnt("lqrs", "刘荣") }, "5b ] 并出来的块上屏")
        files("lqrs\t刘荣\tbkdk\t报道\n", row("lqrs", "刘荣"), "5b")
    end

    -- 5c. 学词不看 nova_merged：块没标选过、也没打辅助码时，nova_merged 对得上也不学。
    do
        fresh()
        local ctx = start("lqrsbkdk", {
            tree = tree(block("0a0", 0, 4, "lqrs", "刘荣"), block("0a0", 4, 8, "bkdk", "报道")),
            props = { nova_merged = "0:4\n" } })
        librime_commit(ctx, "刘荣报道")
        expect({}, "5c 只有 nova_merged 不学")
        files(nil, nil, "5c")
    end

    -- 6. 不学：这段里有打错键的块、简拼、字数和音节数对不上、超过 6 个音节。
    do
        local cases = {
            { "6 打错键的块", "gvdhannq", tree(block("1ta0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")), "归档按钮" },
            { "6 简拼", "gVdhannq", tree(block("1a0", 0, 4, "gVdh", "归档"), block("0a0", 4, 8, "annq", "按钮")), "归档按钮" },
            { "6 字数对不上", "gvdhannq", tree(block("1a0", 0, 4, "gvdh", "归"), block("0a0", 4, 8, "annq", "按钮")), "归按钮" },
            { "6 超过 6 个音节", "gvdhannqfhzlgv",
              tree(block("1a0", 0, 14, "gvdhannqfhzlgv", "归档按钮放在归")), "归档按钮放在归" },
        }
        for _, c in ipairs(cases) do
            fresh()
            local ctx = start(c[2], { tree = c[3] })
            librime_commit(ctx, c[4])
            expect({}, c[1])
            files(nil, nil, c[1])
        end
    end

    -- 6b. 右邻块是打错键的块：这段只有 2 个音节，词照记。
    do
        fresh()
        local ctx = start("lqgvdhxq", { tree = tree(block("0a0", 0, 2, "lq", "刘"), block("1a0", 2, 6, "gvdh", "归档"),
                                                   block("0ta0", 6, 8, "xq", "xq")) })
        librime_commit(ctx, "刘归档xq")
        expect({ learnt("gvdh", "归档") }, "6b 右邻打错键、2 个音节")
        files(nil, row("gvdh", "归档"), "6b")
    end

    -- 6c. 右邻块是打错键的块、这段满 3 个音节：不再从中间拆（规则 1），只记词。
    do
        fresh()
        local ctx = start("xmuiqixq", { tree = tree(block("1a0", 0, 6, "xmuiqi", "显示器"), block("0ta0", 6, 8, "xq", "xq")) })
        librime_commit(ctx, "显示器xq")
        expect({ learnt("xmuiqi", "显示器") }, "6c 右邻打错键、3 个音节")
        files(nil, row("xmuiqi", "显示器"), "6c")
    end

    -- 6d. 一串相邻的选过的块里有一块是简拼：整串不学，别的块也不学（现有的排除条件照整串算，保守）。
    do
        fresh()
        local ctx = start("gvdhaVnq", { tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("1a0", 4, 8, "aVnq", "按钮")) })
        librime_commit(ctx, "归档按钮")
        expect({}, "6d 一串里有简拼")
        files(nil, nil, "6d")
    end

    -- 7. 上屏文字和树对不上：learn_bounds、learn_words 都不做事。
    do
        fresh()
        local ctx = start("gvdhannq", {
            tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")),
            props = { nova_resized = "4:gvdhan\n", nova_bounds_used = "4:gvdh:annq\n" } })
        librime_commit(ctx, "鬼当按钮")
        expect({}, "7 上屏文字和树对不上")
        files(nil, nil, "7")
    end

    -- 7b. 对得上是指上屏文字以树上的字结尾（前面多出来的不管）。
    do
        fresh()
        local ctx = start("gvdhannq", { tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")) })
        librime_commit(ctx, "前面归档按钮")
        expect({ learnt("gvdh", "归档") }, "7b 以树上的字结尾")
        files(nil, row("gvdh", "归档"), "7b")
    end

    -- 8a. 老用户的 nova_words.txt（阶段 3 记的 2 字换词次数）：不再读写，原样留着；词照常一次就记。
    -- （阶段 3 这里钉的是查不到辅助码、用户词库写不进去、没有 Memory、用户词库抛错，阶段 4a 都没有了。）
    do
        fresh()
        write(W, "xmuipy\t显示屏\t1\n")
        local ctx = start("xmuipyannq", { tree = tree(block("1a0", 0, 6, "xmuipy", "显示屏"), block("0a0", 6, 10, "annq", "按钮")) })
        librime_commit(ctx, "显示屏按钮")
        expect({ learnt("xmuipy", "显示屏") }, "8a nova_words 不再读写")
        eq(read(W), "xmuipy\t显示屏\t1\n", "8a nova_words.txt 原样")
        eq(read(L), row("xmuipy", "显示屏"), "8a nova_learned.txt")
        eq(ctx:get_property("nova_tree"), "", "8a 上屏后照样清掉树")
    end

    -- 8b. 记进 nova_learned 时出错（写不进去、抛错）：打 log.error，不往外抛，树照样清掉。
    do
        fresh({ fails = { ["learned.put gvdh 归档"] = true } })
        local ctx = start("gvdh", { tree = tree(block("1a0", 0, 4, "gvdh", "归档")) })
        librime_commit(ctx, "归档")
        expect({ "learned.put gvdh 归档", "log.error nova_tree_keys: learned.put gvdh 归档 出错" }, "8b 记词出错")
        files(nil, nil, "8b")
        eq(ctx:get_property("nova_tree"), "", "8b 上屏后照样清掉树")
    end

    -- 8c. 不再建 Memory（用户词库关掉了）：init 不碰用户词库，学词照常。
    do
        fresh()
        local ctx = start("gvdhannq", { tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")) })
        expect({}, "8c init 不建 Memory、不迁移（没有反查词典）")
        eq(read(L), nil, "8c init 不建 nova_learned.txt")
        librime_commit(ctx, "归档按钮")
        expect({ learnt("gvdh", "归档") }, "8c 学词不碰用户词库")
        files(nil, row("gvdh", "归档"), "8c")
    end

    -- 8d. 同一组里前一个词记不进去：learn_words 停在出错处（同一组后面的词也不记），打 log.error，树照样清掉。
    do
        fresh({ fails = { ["learned.put gvdh 归档"] = true } })
        local ctx = start("gvdhannq", { tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("1a0", 4, 8, "annq", "按钮")) })
        librime_commit(ctx, "归档按钮")
        expect({ "learned.put gvdh 归档", "log.error nova_tree_keys: learned.put gvdh 归档 出错" }, "8d 停在出错处")
        files(nil, nil, "8d")
        eq(ctx:get_property("nova_tree"), "", "8d 上屏后照样清掉树")
    end

    -- 8e. 上屏通知里学边界出错：打 log.error，学词照做（两步各自兜住错误）。
    do
        fresh({ bounds_throws = 1 })
        local ctx = start("vfjytjzo", {
            tree = tree(block("1a0", 0, 4, "vfjy", "震惊"), block("0a0", 4, 8, "tjzo", "瘫坐")),
            props = { nova_resized = "4:vfjytj\n" } })
        librime_commit(ctx, "震惊瘫坐")
        expect({ "bounds.put vfjy 震惊 tjzo 瘫坐", "log.error nova_tree_keys: bounds.put 出错",
                 learnt("vfjy", "震惊") }, "8e 学边界出错不影响学词")
        files(nil, row("vfjy", "震惊"), "8e")
    end

    -- 9a/9b. commit_alternative：2 字词顶掉不同的首选（整段一块）：问一次原来显示的「收到」是不是 ubdk 学到的词（不是），
    -- 「首道」一次就记进 nova_learned，走 ctx:select（阶段 4a 去掉了「2 字两次」：第 1 次不再只记次数、绕开 ctx:select
    -- 直接 commit_text）。librime 上屏后上屏通知里照树学（树上没有选过的块，不学）。再选一次：时间刷新，还是一行。
    do
        fresh()
        local opts = { tree = tree(block("0oa0", 0, 4, "ubdk", "收到", { { "首道", 4 } })),
                       cands = { { "收到", 0, 4 }, { "首道", 0, 4 } } }
        local ctx, env = start("ubdk", opts)
        eq(digit(env, 1), 1, "9a 选备选")
        expect({ learnt("ubdk", "首道"), "ctx:select 1" }, "9a 2 字词一次就记")
        files(nil, row("ubdk", "首道"), "9a")
        eq(ctx.input, "", "9a 上屏后清空")

        clock = clock + 5
        ctx, env = start("ubdk", opts)
        eq(digit(env, 1), 1, "9b 再选一次")
        expect({ learnt("ubdk", "首道"), "ctx:select 1" }, "9b 再选一次")
        files(nil, row("ubdk", "首道", nil, false, 2), "9b 时间刷新、还是一行")
    end

    -- 9c. 3 字以上：一次就记，走 ctx:select。
    do
        fresh()
        local _, env = start("xmuiqi", {
            tree = tree(block("0oa0", 0, 6, "xmuiqi", "现实期", { { "显示器", 6 } })),
            cands = { { "现实期", 0, 6 }, { "显示器", 0, 6 } } })
        digit(env, 1)
        expect({ learnt("xmuiqi", "显示器"), "ctx:select 1" }, "9c 3 字一次就记")
        files(nil, row("xmuiqi", "显示器"), "9c")
    end

    -- 9d. 被换掉的词是 ubdk 学到的词（首道不是常用词）：先把它标成被退回（规则 5；阶段 3 是撤回：删 nova_picked、
    -- nova_words、用户词库），位置和时间不变；新词照学，走 ctx:select（阶段 4a 收尾：以前新词这次不学、不走 ctx:select、
    -- 直接 commit_text）。被退回的词告诉 nova_lm 从复制加分和个人记忆里清掉（nova_lm_forget）。
    do
        fresh()
        write(L, row("ubdk", "首道", 5))
        local ctx, env = start("ubdk", {
            tree = tree(block("0oa0", 0, 4, "ubdk", "首道", { { "收到", 4 } })),
            cands = { { "首道", 0, 4 }, { "收到", 0, 4 } } })
        digit(env, 1)
        expect({ "learned.reject ubdk 首道", learnt("ubdk", "收到"), "ctx:select 1" }, "9d 退回旧词、新词照学、走 ctx:select")
        files(nil, row("ubdk", "首道", 5, true) .. row("ubdk", "收到"), "9d")
        eq(ctx:get_property("nova_lm_forget"), "首道\n", "9d 告诉 nova_lm 忘掉被退回的词")
    end

    -- 9d2. 同 9d，菜单里找不到换上的词：照旧自己 commit_text（统一的只是退回以后要不要 select）。
    do
        fresh()
        write(L, row("ubdk", "首道", 5))
        local _, env = start("ubdk", {
            tree = tree(block("0oa0", 0, 4, "ubdk", "首道", { { "收到", 4 } })),
            cands = { { "首道", 0, 4 } } })
        digit(env, 1)
        expect({ "learned.reject ubdk 首道", learnt("ubdk", "收到"), "commit_text 收到", "ctx:clear" },
            "9d2 退回旧词、新词照学、菜单里找不到就 commit_text")
        files(nil, row("ubdk", "首道", 5, true) .. row("ubdk", "收到"), "9d2")
    end

    -- 9d3. 被换掉的词是常用词（like 学到了「立刻」，立刻是常用词）：1.0.6 起常用词不再锁第 1 位，和别的学到的词一样
    -- 标被退回、告诉 nova_lm 忘掉；新词照学、走 ctx:select。
    do
        fresh()
        write(L, row("like", "立刻", 1))
        local ctx, env = start("like", {
            tree = tree(block("0oa0", 0, 4, "like", "立刻", { { "李克", 4 } })),
            cands = { { "立刻", 0, 4 }, { "李克", 0, 4 } } })
        digit(env, 1)
        expect({ "learned.reject like 立刻", learnt("like", "李克"), "ctx:select 1" }, "9d3 原字是常用词：照样退回、新词照学")
        files(nil, row("like", "立刻", 1, true) .. row("like", "李克"), "9d3 立刻标成被退回")
        eq(ctx:get_property("nova_lm_forget"), "立刻\n", "9d3 告诉 nova_lm 忘掉")
    end

    -- 9d4. 用户选的整段备选，nova_lm 在上屏通知里要知道它是用户明确选的（nova_lm_chosen = 上屏的文字）；
    -- 上屏以后清掉。空格上屏的两条路不是用户选的，不设。
    do
        fresh()
        local ctx, env = start("ubdk", {
            tree = tree(block("0oa0", 0, 4, "ubdk", "收到", { { "首道", 4 } })),
            cands = { { "收到", 0, 4 }, { "首道", 0, 4 } } })
        -- 照 schema 的先后：nova_lm_filter 是过滤器，上屏通知比处理器（nova_tree_keys）后连上。
        local seen = {}
        ctx.commit_notifier:connect(function(c) seen[#seen + 1] = c:get_property("nova_lm_chosen") end)
        digit(env, 1)
        eq(table.concat(seen, ","), "首道", "9d4 上屏通知时 nova_lm_chosen 是选的词")
        eq(ctx:get_property("nova_lm_chosen"), "", "9d4 上屏以后清掉")
        fresh()
        ctx, env = start("gvdhx", {
            tree = tree(block("0oa0", 0, 4, "gvdh", "归档")),
            cands = { { "归档", 0, 4 } } })
        seen = {}
        ctx.commit_notifier:connect(function(c) seen[#seen + 1] = c:get_property("nova_lm_chosen") end)
        eq(press(env, SPACE), 1, "9d4 空格上屏、末尾半个音节")
        eq(table.concat(seen, ","), "", "9d4 空格上屏不设 nova_lm_chosen")
        -- 菜单里找不到、自己 commit_text：不经过上屏通知，事后也清掉。
        fresh()
        ctx, env = start("xmuiqi", {
            tree = tree(block("0oa0", 0, 6, "xmuiqi", "现实期", { { "显示器", 6 } })),
            cands = { { "现实期", 0, 6 } } })
        digit(env, 1)
        eq(ctx:get_property("nova_lm_chosen"), "", "9d4 commit_text 以后也清掉")
    end

    -- 9e. 菜单里找不到这个词：记完词直接 commit_text（中间 learn_bounds、learn_words 照跑，这里对不上树、不做事）。
    do
        fresh()
        local _, env = start("xmuiqi", {
            tree = tree(block("0oa0", 0, 6, "xmuiqi", "现实期", { { "显示器", 6 } })),
            cands = { { "现实期", 0, 6 } } })
        digit(env, 1)
        expect({ learnt("xmuiqi", "显示器"), "commit_text 显示器", "ctx:clear" }, "9e 菜单里找不到")
        files(nil, row("xmuiqi", "显示器"), "9e")
    end

    -- 9f. 树上不止一块、备选盖住整段：被换掉的是整段原来显示的字（李克），2 字词也一次就记（规则 4）。
    do
        fresh()
        local _, env = start("like", {
            tree = tree(block("0a0", 0, 2, "li", "李"), block("0fa0", 2, 4, "ke", "克", { { "立刻", 4, 0 } })),
            cands = { { "李克", 0, 4 }, { "立刻", 0, 4 } }, cursor = 4 })
        digit(env, 1)
        expect({ learnt("like", "立刻"), "ctx:select 1" }, "9f 两块、2 字一次就记")
        files(nil, row("like", "立刻"), "9f")
    end

    -- 9g. 菜单里找不到、树对得上：commit_text 之前 learn_words 照树学（这里选过的单字两边都没有选过的块：不学），
    -- 整段的「李克」照记。
    do
        fresh()
        local _, env = start("like", {
            tree = tree(block("1a0", 0, 2, "li", "李"), block("0fa0", 2, 4, "ke", "克", { { "李克", 4, 0 } })),
            cands = { { "立刻", 0, 4 } }, cursor = 4 })
        digit(env, 1)
        expect({ learnt("like", "李克"), "commit_text 李克", "ctx:clear" }, "9g 菜单里找不到、树对得上")
        files(nil, row("like", "李克"), "9g")
    end

    -- 9h. 老用户 nova_words.txt 里有这个 2 字词的次数：不再读写，原样留着；选一次就记，走 ctx:select。
    do
        fresh()
        write(W, "xmpy\t显屏\t1\n")
        local _, env = start("xmpy", {
            tree = tree(block("0oa0", 0, 4, "xmpy", "现平", { { "显屏", 4 } })),
            cands = { { "现平", 0, 4 }, { "显屏", 0, 4 } } })
        digit(env, 1)
        expect({ learnt("xmpy", "显屏"), "ctx:select 1" }, "9h 不看 nova_words 的次数")
        eq(read(W), "xmpy\t显屏\t1\n", "9h nova_words.txt 原样")
        eq(read(L), row("xmpy", "显屏"), "9h nova_learned.txt")
    end

    -- 9i. 整段换备选时记词出错：打 log.error，不往按键处理外抛，照常走 ctx:select 上屏（规则 7）。
    do
        fresh({ fails = { ["learned.put xmuiqi 显示器"] = true } })
        local _, env = start("xmuiqi", {
            tree = tree(block("0oa0", 0, 6, "xmuiqi", "现实期", { { "显示器", 6 } })),
            cands = { { "现实期", 0, 6 }, { "显示器", 0, 6 } } })
        local ok, err = pcall(digit, env, 1)
        check(ok, "9i 错误不抛出去：" .. tostring(err))
        expect({ "learned.put xmuiqi 显示器", "log.error nova_tree_keys: learned.put xmuiqi 显示器 出错", "ctx:select 1" },
            "9i 出错照常上屏")
        files(nil, nil, "9i")
    end

    -- 9j. 菜单里找不到、照树学词时存储写入出错：打 log.error，照常 commit_text（规则 7）。
    do
        fresh({ fails = { ["learned.put like 李克"] = true } })
        local _, env = start("likeuo", {
            tree = tree(block("1a0", 0, 2, "li", "李"), block("1a0", 2, 4, "ke", "克"),
                        block("0fa0", 4, 6, "uo", "说", { { "李克说", 6, 0 } })),
            cands = { { "立刻说", 0, 6 } }, cursor = 6 })
        local ok, err = pcall(digit, env, 1)
        check(ok, "9j 错误不抛出去：" .. tostring(err))
        expect({ learnt("likeuo", "李克说"), "learned.put like 李克", "log.error nova_tree_keys: learned.put like 李克 出错",
                 "commit_text 李克说", "ctx:clear" }, "9j 照树学词出错照常上屏")
        files(nil, row("likeuo", "李克说"), "9j")
    end

    -- 9k. 菜单里找不到、learn_bounds 出错：打 log.error，照常 commit_text（规则 7）。
    do
        fresh({ bounds_throws = 1 })
        local _, env = start("like", {
            tree = tree(block("1a0", 0, 2, "li", "李"), block("0fa0", 2, 4, "ke", "克", { { "李克", 4, 0 } })),
            cands = { { "立刻", 0, 4 } }, cursor = 4, props = { nova_resized = "2:like\n" } })
        local ok, err = pcall(digit, env, 1)
        check(ok, "9k 错误不抛出去：" .. tostring(err))
        expect({ learnt("like", "李克"), "bounds.put li 李 ke 克", "log.error nova_tree_keys: bounds.put 出错",
                 "commit_text 李克", "ctx:clear" }, "9k learn_bounds 出错照常上屏")
    end

    -- 9l. 2 字换词记词时 nova_learned 出错：打 log.error，照常走 ctx:select 上屏（规则 7）。
    do
        fresh({ fails = { ["learned.put ubdk 首道"] = true } })
        local _, env = start("ubdk", {
            tree = tree(block("0oa0", 0, 4, "ubdk", "收到", { { "首道", 4 } })),
            cands = { { "收到", 0, 4 }, { "首道", 0, 4 } } })
        local ok, err = pcall(digit, env, 1)
        check(ok, "9l 错误不抛出去：" .. tostring(err))
        expect({ "learned.put ubdk 首道", "log.error nova_tree_keys: learned.put ubdk 首道 出错", "ctx:select 1" },
            "9l 记词出错照常上屏")
        files(nil, nil, "9l")
    end

    -- 9m. 退回旧词时 nova_learned 写不进去、抛错：打 log.error，新词照学，照常走 ctx:select 上屏（规则 7；阶段 4a 收尾
    -- 以前是新词不学、commit_text），首道那一条不动。nova_lm 照样要忘掉它（通知在写存储之前）。
    do
        fresh({ fails = { ["learned.reject ubdk 首道"] = true } })
        write(L, row("ubdk", "首道", 5))
        local ctx, env = start("ubdk", {
            tree = tree(block("0oa0", 0, 4, "ubdk", "首道", { { "收到", 4 } })),
            cands = { { "首道", 0, 4 }, { "收到", 0, 4 } } })
        local ok, err = pcall(digit, env, 1)
        check(ok, "9m 错误不抛出去：" .. tostring(err))
        expect({ "learned.reject ubdk 首道", "log.error nova_tree_keys: learned.reject ubdk 首道 出错",
                 learnt("ubdk", "收到"), "ctx:select 1" }, "9m 退回出错照常上屏")
        files(nil, row("ubdk", "首道", 5) .. row("ubdk", "收到"), "9m")
        eq(ctx:get_property("nova_lm_forget"), "首道\n", "9m 照样告诉 nova_lm")
    end

    -- 9n. 定学什么时就出错（不在任何 guard 里，这里是查 nova_learned 抛错）：commit_alternative 自己兜住，
    -- 打 log.error，照常 commit_text（规则 7）。
    do
        fresh()
        require("nova_learned").active = function() error("learned.active 出错", 0) end
        local _, env = start("ubdk", {
            tree = tree(block("0oa0", 0, 4, "ubdk", "收到", { { "首道", 4 } })),
            cands = { { "收到", 0, 4 }, { "首道", 0, 4 } } })
        local ok, err = pcall(digit, env, 1)
        check(ok, "9n 错误不抛出去：" .. tostring(err))
        expect({ "log.error nova_tree_keys: learned.active 出错", "commit_text 首道", "ctx:clear" }, "9n 定学什么时出错照常上屏")
        files(nil, nil, "9n")
    end

    -- 9o. 树上不止一块、整段原来显示的字（李克）是 like 学到的词：同样先把它标成被退回，新词照学、走 ctx:select
    -- （被换掉的是整段原来显示的字，和规则 4 同一个定义；阶段 4a 收尾以前是新词不学、commit_text）。
    do
        fresh()
        write(L, row("like", "李克", 5))
        local _, env = start("like", {
            tree = tree(block("0a0", 0, 2, "li", "李"), block("0fa0", 2, 4, "ke", "克", { { "立刻", 4, 0 } })),
            cands = { { "李克", 0, 4 }, { "立刻", 0, 4 } }, cursor = 4 })
        digit(env, 1)
        expect({ "learned.reject like 李克", learnt("like", "立刻"), "ctx:select 1" }, "9o 两块、退回整段原来的字")
        files(nil, row("like", "李克", 5, true) .. row("like", "立刻"), "9o")
    end

    -- 10a. 句子中间同范围整块换词、旧词是 gvdh 学到的词：选词当下什么都不做，上屏时那个范围仍是新词才把旧词
    -- 标成被退回，新词照学（规则 5；阶段 4a 收尾以前是新词这次不学）。
    do
        fresh()
        write(L, row("gvdh", "鬼当", 5))
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "归档", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 })
        eq(digit(env, 1), 1, "10a 选词")
        expect({}, "10a 选词当下不退回")
        files(nil, row("gvdh", "鬼当", 5), "10a 选词当下")
        check(ctx:get_property("nova_pins"):find("0:4:gvdh:h:归档\n", 1, true), "10a 照常固定新选的词")
        eq(ctx.input, "gvdhannq", "10a 没有上屏")
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮"))
        librime_commit(ctx, "归档按钮")
        expect({ "learned.reject gvdh 鬼当", learnt("gvdh", "归档") }, "10a 上屏时退回、新词照学")
        files(nil, row("gvdh", "鬼当", 5, true) .. row("gvdh", "归档"), "10a 上屏后")
        eq(ctx:get_property("nova_lm_forget"), "鬼当\n", "10a 告诉 nova_lm 忘掉被退回的词")
    end

    -- 10a2. 同 10a，被换掉的是常用词（学到过的「立刻」换成「李克」）：1.0.6 起照样退回，新词照学。
    do
        fresh()
        write(L, row("like", "立刻", 1))
        local ctx, env = start("likeuo", {
            tree = tree(block("0fa0", 0, 4, "like", "立刻", { { "李克", 4 } }), block("0a0", 4, 6, "uo", "说")),
            cands = { { "立刻说", 0, 6 } }, cursor = 4 })
        eq(digit(env, 1), 1, "10a2 选词")
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "like", "李克"), block("0a0", 4, 6, "uo", "说"))
        librime_commit(ctx, "李克说")
        expect({ "learned.reject like 立刻", learnt("like", "李克") }, "10a2 原字是常用词：照样退回、新词照学")
        files(nil, row("like", "立刻", 1, true) .. row("like", "李克"), "10a2 立刻标成被退回")
        eq(ctx:get_property("nova_lm_forget"), "立刻\n", "10a2 告诉 nova_lm 忘掉")
    end

    -- 10b. 选词以后按 Esc 取消：什么都不发生（规则 5）。
    do
        fresh()
        write(L, row("gvdh", "鬼当", 5))
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "归档", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 })
        digit(env, 1)
        ctx:clear()
        expect({ "ctx:clear" }, "10b Esc 取消")
        files(nil, row("gvdh", "鬼当", 5), "10b")
        eq(ctx:get_property("nova_replaced"), "", "10b 取消后清掉 nova_replaced")
    end

    -- 10c. 只换块里一个字（备选从块中间开始）：不退回，旧词是学到的词也一样。
    do
        fresh()
        write(L, row("gvdh", "鬼当", 5))
        local _, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "档", 4, 2 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 })
        digit(env, 1)
        expect({}, "10c 只换一个字不退回")
        files(nil, row("gvdh", "鬼当", 5), "10c")
    end

    -- 10d. 旧词已经是被退回的：不算「刚退回」，不再退回（文件里它那一行不动：位置、时间、标记都不变），
    -- 新词照常学（只有没被退回的学到的词被换掉时，新词才这次不学）。
    do
        fresh()
        write(L, row("gvdh", "鬼当", 5, true))
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "归档", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 })
        digit(env, 1)
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮"))
        librime_commit(ctx, "归档按钮")
        expect({ learnt("gvdh", "归档") }, "10d 已经被退回：不再退回，新词照学")
        files(nil, row("gvdh", "鬼当", 5, true) .. row("gvdh", "归档"), "10d")
    end

    -- 10e. 换词以后又用 [ 改了这个范围：换词记录作废，上屏时不退回（规则 5）；[ 留下的「归」不学（规则 2），只学边界。
    do
        fresh()
        write(L, row("gvdh", "鬼当", 5))
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "归档", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 })
        digit(env, 1)
        ctx.properties.nova_tree = tree(block("1fa0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮"))
        ctx.properties.nova_cursor = "4"
        eq(press(env, BRACKET_LEFT), 1, "10e 按 [")
        eq(ctx:get_property("nova_replaced"), "", "10e 换词记录作废")
        eq(ctx:get_property("nova_shrunk"), "0:2:gv:归\n", "10e 记下 [ 留下的")
        ctx.properties.nova_tree = tree(block("1a0", 0, 2, "gv", "归"), block("0a0", 2, 8, "dhannq", "档按钮"))
        librime_commit(ctx, "归档按钮")
        expect({ "bounds.put gv 归 dhannq 档按钮" }, "10e 不退回、只学边界")
        files("gv\t归\tdhannq\t档按钮\n", row("gvdh", "鬼当", 5), "10e")
    end

    -- 10f. 同一范围连着换：记最早的原字；换回原字就等于没换，记录去掉（之后照普通选过的词一次就记）。
    do
        fresh()
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "归档", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 })
        digit(env, 1)
        eq(ctx:get_property("nova_replaced"), "0:4:gvdh:鬼当\t归档\n", "10f 第一次换")
        ctx.properties.nova_tree = tree(block("1fa0", 0, 4, "gvdh", "归档", { { "贵党", 4 } }), block("0a0", 4, 8, "annq", "按钮"))
        ctx.properties.nova_cursor = "4"
        digit(env, 1)
        eq(ctx:get_property("nova_replaced"), "0:4:gvdh:鬼当\t贵党\n", "10f 再换：原字还是最早的")
        ctx.properties.nova_tree = tree(block("1fa0", 0, 4, "gvdh", "贵党", { { "鬼当", 4 } }), block("0a0", 4, 8, "annq", "按钮"))
        ctx.properties.nova_cursor = "4"
        digit(env, 1)
        eq(ctx:get_property("nova_replaced"), "", "10f 换回原字：记录去掉")
        expect({}, "10f 选词当下都不学")
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "gvdh", "鬼当"), block("0a0", 4, 8, "annq", "按钮"))
        librime_commit(ctx, "鬼当按钮")
        expect({ learnt("gvdh", "鬼当") }, "10f 换回原字后上屏：照普通选过的词记")
    end

    -- 10g. ↓/↑ 换词同样记原字：问一次原字是不是学到的词（不是），2 字词上屏一次就记（规则 4，阶段 4a）。
    do
        fresh()
        local ctx, env = start("ubdkannq", {
            tree = tree(block("0fa0", 0, 4, "ubdk", "收到"), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "收到按钮", 0, 8 } }, cursor = 4, props = { nova_focus_alts = "0:4:首道\n" } })
        eq(press(env, DOWN), 1, "10g 按 ↓")
        expect({}, "10g 换词当下不学")
        eq(ctx:get_property("nova_replaced"), "0:4:ubdk:收到\t首道\n", "10g 记下原来显示的字")
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "ubdk", "首道"), block("0a0", 4, 8, "annq", "按钮"))
        librime_commit(ctx, "首道按钮")
        expect({ learnt("ubdk", "首道") }, "10g 一次就记")
        files(nil, row("ubdk", "首道"), "10g")
    end

    -- 10h. 先选词、再 ↓ 换、再 ↑ 换回：换回时回到开始换词前的那份记录（原字仍是选词前的）。
    do
        fresh()
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "归档", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 })
        digit(env, 1)
        ctx.properties.nova_tree = tree(block("1fa0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮"))
        ctx.properties.nova_cursor = "4"
        ctx.properties.nova_focus_alts = "0:4:贵党\n"
        press(env, DOWN)
        eq(ctx:get_property("nova_replaced"), "0:4:gvdh:鬼当\t贵党\n", "10h ↓：原字还是选词前的")
        press(env, UP)
        eq(ctx:get_property("nova_replaced"), "0:4:gvdh:鬼当\t归档\n", "10h ↑ 换回：回到换词前的记录")
        expect({}, "10h 都不学")
    end

    -- 10i. 改了这个范围里的字母：换词记录作废；改别处的字母：记录跟着平移。
    do
        fresh()
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "归档", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 })
        digit(env, 1)
        ctx.properties.nova_cursor = "6"
        press(env, string.byte("x"))
        eq(ctx.input, "gvdhanxnq", "10i 在后面插入字母")
        eq(ctx:get_property("nova_replaced"), "0:4:gvdh:鬼当\t归档\n", "10i 改别处：记录还在")
        ctx.properties.nova_cursor = "0"
        press(env, string.byte("x"))
        eq(ctx:get_property("nova_replaced"), "1:5:gvdh:鬼当\t归档\n", "10i 在前面插入：记录跟着平移")
        ctx.properties.nova_cursor = "3"
        press(env, string.byte("x"))
        eq(ctx:get_property("nova_replaced"), "", "10i 改这个范围里的字母：记录作废")
    end

    -- 10j. 换词后按 ] 并成更长的块：换词记录作废，并出来的块一次就记（规则 4）。
    do
        fresh()
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "鬼当", { { "归档", 4 } }), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 8 } }, cursor = 4 })
        digit(env, 1)
        ctx.properties.nova_tree = tree(block("1fa0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮"))
        ctx.properties.nova_cursor = "4"
        eq(press(env, BRACKET_RIGHT), 1, "10j 按 ]")
        eq(ctx:get_property("nova_replaced"), "", "10j 换词记录作废")
        ctx.properties.nova_tree = tree(block("1a0", 0, 6, "gvdhan", "归档按"), block("0a0", 6, 8, "nq", "钮"))
        librime_commit(ctx, "归档按钮")
        expect({ "bounds.put gvdhan 归档按 nq 钮", learnt("gvdhan", "归档按") }, "10j ] 并出来的块一次就记")
    end

    -- 10k. 辅助码筛出来的块、3 个音节的词：整块换掉也一次就记（规则 4）。
    do
        fresh()
        local ctx, env = start("gvAdhannq", {
            tree = tree(block("0fxa0", 0, 5, "gvAdh", "鬼当", { { "归档", 5 } }), block("0a0", 5, 9, "annq", "按钮")),
            cands = { { "鬼当按钮", 0, 9 } }, cursor = 5 })
        digit(env, 1)
        eq(ctx:get_property("nova_replaced"), "0:5:gvAdh:鬼当\t归档\n", "10k 辅助码块的换词记录")
        ctx.properties.nova_tree = tree(block("1a0", 0, 5, "gvAdh", "归档"), block("0a0", 5, 9, "annq", "按钮"))
        librime_commit(ctx, "归档按钮")
        expect({ learnt("gvdh", "归档") }, "10k 辅助码块一次就记")

        fresh()
        ctx, env = start("xmuiqiannq", {
            tree = tree(block("0fa0", 0, 6, "xmuiqi", "现实期", { { "显示器", 6 } }), block("0a0", 6, 10, "annq", "按钮")),
            cands = { { "现实期按钮", 0, 10 } }, cursor = 6 })
        digit(env, 1)
        ctx.properties.nova_tree = tree(block("1a0", 0, 6, "xmuiqi", "显示器"), block("0a0", 6, 10, "annq", "按钮"))
        librime_commit(ctx, "显示器按钮")
        expect({ learnt("xmuiqi", "显示器") }, "10k 3 个音节一次就记")
    end

    -- 11a. [ 调过的边界：按 [ 记下 nova_resized 和 [ 留下的部分（nova_shrunk）；上屏时 learn_bounds 记这条边界，
    -- [ 留下的「震惊」不是用户选的字，不学词（规则 2）。
    do
        fresh()
        local ctx, env = start("vfjytjzo", {
            tree = tree(block("0fa0", 0, 6, "vfjytj", "震惊叹"), block("0a0", 6, 8, "zo", "作")),
            cands = { { "震惊叹作", 0, 8 } }, cursor = 6 })
        eq(press(env, BRACKET_LEFT), 1, "11a 按 [")
        expect({}, "11a 按 [ 当下不学")
        eq(ctx:get_property("nova_resized"), "4:vfjytj\n", "11a nova_resized")
        eq(ctx:get_property("nova_shrunk"), "0:4:vfjy:震惊\n", "11a nova_shrunk")
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "vfjy", "震惊"), block("0a0", 4, 8, "tjzo", "瘫坐"))
        librime_commit(ctx, "震惊瘫坐")
        expect({ "bounds.put vfjy 震惊 tjzo 瘫坐" }, "11a [ 调过的边界上屏：只学边界")
        files("vfjy\t震惊\ttjzo\t瘫坐\n", nil, "11a")
    end

    -- 11g. [ 以后又在留下的块上选了字：算选过，照学（这里选的和显示的一样，没有换词记录）。
    do
        fresh()
        local ctx, env = start("vfjytjzo", {
            tree = tree(block("0fa0", 0, 6, "vfjytj", "震惊叹"), block("0a0", 6, 8, "zo", "作")),
            cands = { { "震惊叹作", 0, 8 } }, cursor = 6 })
        press(env, BRACKET_LEFT)
        ctx.properties.nova_tree = tree(block("1fa0", 0, 4, "vfjy", "震惊", { { "震惊", 4 } }), block("0a0", 4, 8, "tjzo", "瘫坐"))
        digit(env, 1)
        eq(ctx:get_property("nova_shrunk"), "", "11g 选了字：不再算 [ 留下的")
        eq(ctx:get_property("nova_replaced"), "", "11g 选的和显示的一样：没有换词记录")
        ctx.properties.nova_tree = tree(block("1a0", 0, 4, "vfjy", "震惊"), block("0a0", 4, 8, "tjzo", "瘫坐"))
        librime_commit(ctx, "震惊瘫坐")
        expect({ "bounds.put vfjy 震惊 tjzo 瘫坐", learnt("vfjy", "震惊") }, "11g [ 以后又选了字")
    end

    -- 11h. [ 以后在留下的块上按 ]：并出来的块算选过，照学。
    do
        fresh()
        local ctx, env = start("vfjytjzo", {
            tree = tree(block("0fa0", 0, 6, "vfjytj", "震惊叹"), block("0a0", 6, 8, "zo", "作")),
            cands = { { "震惊叹作", 0, 8 } }, cursor = 6 })
        press(env, BRACKET_LEFT)
        ctx.properties.nova_tree = tree(block("1fa0", 0, 4, "vfjy", "震惊"), block("0a0", 4, 8, "tjzo", "瘫坐"))
        press(env, BRACKET_RIGHT)
        eq(ctx:get_property("nova_shrunk"), "", "11h 按 ]：不再算 [ 留下的")
        eq(ctx:get_property("nova_resized"), "6:vfjytjzo\n", "11h nova_resized")
        ctx.properties.nova_tree = tree(block("1a0", 0, 6, "vfjytj", "震惊瘫"), block("0a0", 6, 8, "zo", "坐"))
        librime_commit(ctx, "震惊瘫坐")
        expect({ "bounds.put vfjytj 震惊瘫 zo 坐", learnt("vfjytj", "震惊瘫") }, "11h [ 以后又按 ]")
    end

    -- 11i. [ 以后在留下的块末尾打辅助码：算选过（打过辅助码），照学。
    do
        fresh()
        local ctx, env = start("vfjytjzo", {
            tree = tree(block("0fa0", 0, 6, "vfjytj", "震惊叹"), block("0a0", 6, 8, "zo", "作")),
            cands = { { "震惊叹作", 0, 8 } }, cursor = 6 })
        press(env, BRACKET_LEFT)
        eq(ctx:get_property("nova_cursor"), "4", "11i 光标停在留下的块末尾")
        press(env, string.byte("B"))
        eq(ctx.input, "vfjyBtjzo", "11i 辅助码插在块末尾")
        eq(ctx:get_property("nova_shrunk"), "", "11i 打了辅助码：不再算 [ 留下的")
        ctx.properties.nova_tree = tree(block("1a0", 0, 5, "vfjyB", "震惊"), block("0a0", 5, 9, "tjzo", "瘫坐"))
        librime_commit(ctx, "震惊瘫坐")
        expect({ learnt("vfjy", "震惊") }, "11i [ 以后又打了辅助码")
    end

    -- 11j. [ 以后只换了留下的块里一个字：换的那个字是选的，块里前面没换的字仍算 [ 留下的（保守）；
    -- 换的字是单独一个单音节块，不学（规则 3）。
    do
        fresh()
        local ctx, env = start("vfjytjzo", {
            tree = tree(block("0fa0", 0, 6, "vfjytj", "震惊叹"), block("0a0", 6, 8, "zo", "作")),
            cands = { { "震惊叹作", 0, 8 } }, cursor = 6 })
        press(env, BRACKET_LEFT)
        ctx.properties.nova_tree = tree(block("1fa0", 0, 4, "vfjy", "震惊", { { "经", 4, 2 } }), block("0a0", 4, 8, "tjzo", "瘫坐"))
        digit(env, 1)
        eq(ctx:get_property("nova_shrunk"), "0:2:vf:震\n", "11j 前面没换的字仍算 [ 留下的")
        ctx.properties.nova_tree = tree(block("1a0", 0, 2, "vf", "震"), block("1a0", 2, 4, "jy", "经"),
                                        block("0a0", 4, 8, "tjzo", "瘫坐"))
        librime_commit(ctx, "震经瘫坐")
        expect({ "bounds.put jy 经 tjzo 瘫坐" }, "11j 只学边界")
        files("jy\t经\ttjzo\t瘫坐\n", nil, "11j")
    end

    -- 11b. nova_resized 里的边界前面的输入变了、或者边界不在块边上：不记。
    do
        fresh()
        local ctx = start("vfjytjzo", {
            tree = tree(block("0a0", 0, 4, "vfjy", "震惊"), block("0a0", 4, 8, "tjzo", "瘫坐")),
            props = { nova_resized = "4:vfjyxx\n2:vf\n" } })
        librime_commit(ctx, "震惊瘫坐")
        expect({}, "11b 边界对不上不记")
        files(nil, nil, "11b")
    end

    -- 11c. nova_bounds_used 对上的条目、边界还在、两侧都没选过：不动（字不同也不动）。
    do
        fresh()
        write(B, "vfjy\t震惊\ttjzo\t瘫坐\n")
        local ctx = start("vfjytjzo", {
            tree = tree(block("0a0", 0, 4, "vfjy", "真惊"), block("0a0", 4, 8, "tjzo", "瘫坐")),
            props = { nova_bounds_used = "4:vfjy:tjzo\n" } })
        librime_commit(ctx, "真惊瘫坐")
        expect({}, "11c 边界还在、没选过")
        files("vfjy\t震惊\ttjzo\t瘫坐\n", nil, "11c")
    end

    -- 11d. 边界还在、一侧选过：字跟着换（同一串编码只留一条）；learn_words 只记词（规则 1）。
    do
        fresh()
        write(B, "vfjy\t震惊\ttjzo\t瘫坐\n")
        local ctx = start("vfjytjzo", {
            tree = tree(block("1a0", 0, 4, "vfjy", "真惊"), block("0a0", 4, 8, "tjzo", "瘫坐")),
            props = { nova_bounds_used = "4:vfjy:tjzo\n" } })
        librime_commit(ctx, "真惊瘫坐")
        expect({ "bounds.put vfjy 真惊 tjzo 瘫坐", learnt("vfjy", "真惊") }, "11d 边界还在、一侧选过")
        files("vfjy\t真惊\ttjzo\t瘫坐\n", row("vfjy", "真惊"), "11d")
    end

    -- 11e. 边界被改掉（那个位置不再是块边界）：drop。
    do
        fresh()
        write(B, "vfjy\t震惊\ttjzo\t瘫坐\n")
        local ctx = start("vfjytjzo", {
            tree = tree(block("0a0", 0, 8, "vfjytjzo", "震惊瘫坐")),
            props = { nova_bounds_used = "4:vfjy:tjzo\n" } })
        librime_commit(ctx, "震惊瘫坐")
        expect({ "bounds.drop vfjy tjzo" }, "11e 边界被改掉")
        files("", nil, "11e")
    end

    -- 11f. 同时有 nova_bounds_used 和 nova_resized：先处理对上的旧条目，再记新调的边界。
    do
        fresh()
        write(B, "vfjy\t震惊\ttjzo\t瘫坐\n")
        local ctx = start("vfjytjzo", {
            tree = tree(block("0a0", 0, 2, "vf", "震"), block("0a0", 2, 8, "jytjzo", "惊瘫坐")),
            props = { nova_bounds_used = "4:vfjy:tjzo\n", nova_resized = "2:vfjy\n" } })
        librime_commit(ctx, "震惊瘫坐")
        expect({ "bounds.drop vfjy tjzo", "bounds.put vf 震 jytjzo 惊瘫坐" }, "11f 先 used 后 resized")
        files("vf\t震\tjytjzo\t惊瘫坐\n", nil, "11f")
    end

    -- 12a. 删词（Shift+Delete），焦点块：从这块起往右盖住它的更长的词（到 6 个音节），2 个音节起的从 nova_learned 删
    -- （文字是现在显示的字、编码对上才删；阶段 4a 以前是 forget 用户词库、删 nova_words、nova_picked，先 finish_session）；
    -- 每个跨度都删 nova_bounds 里左块或右块是它的条目，2 个音节的还删 nova_pairs（规则 6）；
    -- 删到了东西才设 nova_redecode、nova_flush。这一块上的换词记录作废。
    do
        fresh()
        write(L, row("gvdh", "归档", 5) .. row("gvdk", "归档", 5) .. row("gvdhannq", "归档按钮", 5) .. row("annq", "按钮", 5))
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } }, cursor = 4,
            props = { nova_replaced = "0:4:gvdh:鬼当\t归档\n4:8:annq:暗扭\t按钮\n" } })
        eq(press(env, DELETE, { shift = true }), 1, "12a Shift+Delete")
        expect({ "learned.remove gvdh 归档", "bounds.drop_block gvdh 归档", "pairs.remove gvdh 归档",
                 "learned.remove gvdhan 归档按", "bounds.drop_block gvdhan 归档按",
                 "learned.remove gvdhannq 归档按钮", "bounds.drop_block gvdhannq 归档按钮" }, "12a 删焦点块")
        files(nil, row("gvdk", "归档", 5) .. row("annq", "按钮", 5), "12a 剩下同字不同码的和「按钮」")
        eq(ctx:get_property("nova_redecode"), "0:4:gvdhannq", "12a nova_redecode")
        eq(ctx:get_property("nova_flush"), "1", "12a nova_flush")
        eq(ctx:get_property("nova_pins"), "4:8:annq:s:按钮\n", "12a 其他块固定")
        eq(ctx:get_property("nova_replaced"), "4:8:annq:暗扭\t按钮\n", "12a 这一块的换词记录作废、别的留着")
        -- 告诉 nova_lm 把同样这些词（从 nova_learned 删的那些跨度）从复制加分和个人记忆里清掉。
        eq(ctx:get_property("nova_lm_forget"), "归档\n归档按\n归档按钮\n", "12a 告诉 nova_lm 忘掉删的词")
    end

    -- 12b. 没有焦点：删最后一块，盖住它的词从最左边的起点开始。删光了留空文件。
    do
        fresh()
        write(L, row("gvdhannq", "归档按钮", 5) .. row("annq", "按钮", 5))
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } } })
        press(env, DELETE, { shift = true })
        expect({ "learned.remove gvdhannq 归档按钮", "bounds.drop_block gvdhannq 归档按钮",
                 "learned.remove dhannq 档按钮", "bounds.drop_block dhannq 档按钮",
                 "learned.remove annq 按钮", "bounds.drop_block annq 按钮", "pairs.remove annq 按钮" },
            "12b 删最后一块")
        files(nil, "", "12b")
        eq(ctx:get_property("nova_redecode"), "4:8:gvdhannq", "12b nova_redecode")
        eq(ctx:get_property("nova_flush"), "1", "12b nova_flush")
    end

    -- 12c. 老用户的 nova_words.txt、nova_picked.txt 里有这个词：删词不再碰它们（原样留着），也不算删到了东西；
    -- nova_learned 里没有：不重新解码。
    do
        fresh()
        write(W, "gvdh\t归档\t1\n")
        write(P, "归档\n")
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } }, cursor = 4 })
        eq(press(env, DELETE, { shift = true }), 1, "12c Shift+Delete")
        expect({ "learned.remove gvdh 归档", "bounds.drop_block gvdh 归档", "pairs.remove gvdh 归档",
                 "learned.remove gvdhan 归档按", "bounds.drop_block gvdhan 归档按",
                 "learned.remove gvdhannq 归档按钮", "bounds.drop_block gvdhannq 归档按钮" }, "12c 不碰 nova_words、nova_picked")
        eq(read(W), "gvdh\t归档\t1\n", "12c nova_words.txt 原样")
        eq(read(P), "归档\n", "12c nova_picked.txt 原样")
        eq(read(L), nil, "12c 没建 nova_learned.txt")
        eq(ctx:get_property("nova_redecode"), "", "12c 不重新解码")
        eq(ctx:get_property("nova_flush"), "", "12c 不设 nova_flush")
        -- nova_lm 的记忆里可能有（Lua 这边看不到）：照样告诉它，下一个键时它清掉。
        eq(ctx:get_property("nova_lm_forget"), "归档\n归档按\n归档按钮\n", "12c 照样告诉 nova_lm")
    end

    -- 12d. 单个音节的块：它自己只删 nova_bounds 里的边界，不碰 nova_learned（学到的词 2 个音节起）、nova_pairs。
    do
        fresh()
        write(B, "lq\t刘\tannq\t按钮\n")
        local ctx, env = start("gvdhlq", {
            tree = tree(block("0a0", 0, 4, "gvdh", "归档"), block("0fa0", 4, 6, "lq", "刘")),
            cands = { { "归档刘", 0, 6 } }, cursor = 6 })
        press(env, DELETE, { shift = true })
        expect({ "learned.remove gvdhlq 归档刘", "bounds.drop_block gvdhlq 归档刘",
                 "learned.remove dhlq 档刘", "bounds.drop_block dhlq 档刘", "pairs.remove dhlq 档刘",
                 "bounds.drop_block lq 刘" },
            "12d 单音节块")
        files("", nil, "12d 删掉左块是刘的边界")
        eq(ctx:get_property("nova_redecode"), "4:6:gvdhlq", "12d nova_redecode")
    end

    -- 12e. 删词时存储写入出错：打 log.error，不往按键处理外抛（阶段 4a 给 delete_word 加的兜底），按键照样算处理了；
    -- 出错以后的不再删，也不重新解码。
    do
        fresh({ fails = { ["learned.remove gvdh 归档"] = true } })
        write(L, row("gvdh", "归档", 5))
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } }, cursor = 4 })
        local ok, rc = pcall(press, env, DELETE, { shift = true })
        check(ok, "12e 错误不抛出去：" .. tostring(rc))
        eq(rc, 1, "12e 按键照样算处理了")
        expect({ "learned.remove gvdh 归档", "log.error nova_tree_keys: learned.remove gvdh 归档 出错" }, "12e 删词出错")
        files(nil, row("gvdh", "归档", 5), "12e 没删到")
        eq(ctx:get_property("nova_redecode"), "", "12e 不重新解码")
        eq(ctx:get_property("nova_flush"), "", "12e 不设 nova_flush")
        eq(ctx:get_property("nova_lm_forget"), "归档\n", "12e 出错之前的那个照样告诉了 nova_lm")
    end

    -- 12f. 只在 nova_bounds、nova_pairs 里删到了：删掉左块或右块是「编码 + 文字」的边界、同「编码 + 文字」的单字组词，
    -- 别的留着；重新解码（规则 6）。
    do
        fresh()
        write(B, "gvdh\t归档\tannq\t按钮\nlq\t刘\tannq\t按钮\nannq\t按钮\tgvdh\t归档\ngvdh\t鬼当\tbkdk\t报道\n")
        write(R, "gvdh\t归档\nubdk\t收到\ngvdh\t鬼当\n")
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } }, cursor = 4 })
        press(env, DELETE, { shift = true })
        eq(read(B), "lq\t刘\tannq\t按钮\ngvdh\t鬼当\tbkdk\t报道\n", "12f nova_bounds 删掉左块或右块是归档的")
        eq(read(R), "ubdk\t收到\ngvdh\t鬼当\n", "12f nova_pairs 删掉归档")
        eq(ctx:get_property("nova_redecode"), "0:4:gvdhannq", "12f 重新解码")
        eq(ctx:get_property("nova_flush"), "1", "12f 设 nova_flush")
    end

    -- 12g. 哪里都没删到东西：不重新解码，直接返回。
    do
        fresh()
        local ctx, env = start("gvdhannq", {
            tree = tree(block("0fa0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } }, cursor = 4 })
        eq(press(env, DELETE, { shift = true }), 1, "12g Shift+Delete")
        eq(ctx:get_property("nova_redecode"), "", "12g 不重新解码")
        eq(ctx:get_property("nova_flush"), "", "12g 不设 nova_flush")
        files(nil, nil, "12g")
        eq(read(R), nil, "12g nova_pairs.txt 没有建")
    end

    -- 13. 同一次上屏里同一个词只记一次。
    do
        fresh()
        local ctx = start("gvdhannqgvdh", { tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮"),
                                                       block("1a0", 8, 12, "gvdh", "归档")) })
        librime_commit(ctx, "归档按钮归档")
        expect({ learnt("gvdh", "归档") }, "13 同一个词只记一次")
        files(nil, row("gvdh", "归档"), "13")
    end

    -- 13b. 同一次上屏里同一个换词出现两次：只记一次。
    do
        fresh()
        local ctx = start("gvdhannqgvdh", {
            tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮"), block("1a0", 8, 12, "gvdh", "归档")),
            props = { nova_replaced = "0:4:gvdh:鬼当\t归档\n8:12:gvdh:鬼当\t归档\n" } })
        librime_commit(ctx, "归档按钮归档")
        expect({ learnt("gvdh", "归档") }, "13b 同一个换词只记一次")
        files(nil, row("gvdh", "归档"), "13b")
    end

    -- 14. nova_learned.txt 按最近一次手动选的先后排，最早的在前；再选一个已有的词：移到末尾、时间刷新、被退回的标记清掉。
    -- （阶段 3 这里钉的是查辅助码的顺序，阶段 4a 不再查辅助码。）
    do
        fresh()
        write(L, row("xyyu", "星语", 5, true) .. row("gvdh", "归档", 6))
        local ctx = start("xyyu", { tree = tree(block("1a0", 0, 4, "xyyu", "星语")) })
        librime_commit(ctx, "星语")
        expect({ learnt("xyyu", "星语") }, "14 再选已有的词")
        files(nil, row("gvdh", "归档", 6) .. row("xyyu", "星语", nil, false, 2), "14 移到末尾、时间刷新、清掉被退回")
    end

    -- M1. 老用户迁移：第一次 init（nova_learned.txt 和它的 .bak 都不在）时把 nova_picked.txt 里的词迁进 nova_learned。
    -- 编码靠反查词典（ReverseLookup("nova_wx")，读音是 `音节;辅助码`）逐字推；有多音字时查 nova_word_readings.txt，
    -- 只有一种读法才用；推不出（多音字不在表里或有几种读法、有字查不到）、单字的不迁。迁过来的时间是 0、没被退回，
    -- 先后照 nova_picked（重复的留最后一个）。只读 nova_picked.txt，不改它；同一个进程里只迁一次。
    do
        fresh()
        local readings = { ["刘"] = "lq;dw lq;wd lq~", ["荣"] = "rs;cm rs~", ["银"] = "yn;jb yn~",
                           ["行"] = "hh;xd hh~ xy;xd xy~", ["长"] = "ih;pd ih~ vh;pd vh~", ["大"] = "da;dr da~",
                           ["重"] = "vs;qk vs~ is;qk is~", ["庆"] = "qy;gg qy~" }
        ReverseLookup = function(name)
            note("ReverseLookup " .. name)
            return { lookup = function(_, char) return readings[char] or "" end }
        end
        local picked = "刘荣\n银行\n长大\n重庆\n刘\n刘x荣\n银行\n"
        write(P, picked)
        write("nova_word_readings.txt", "# 多音字词的读音\n银行\tynhh\n长大\tihda,vhda\n")
        local ctx = start("gvdh", { tree = tree(block("1a0", 0, 4, "gvdh", "归档")) })
        expect({ "ReverseLookup nova_wx",
                 "log.info nova_tree_keys: nova_picked.txt 迁进 nova_learned.txt 3 个，4 个推不出编码没迁" }, "M1 迁移")
        eq(read(L), row("lqrs", "刘荣", 0) .. row("ynhh", "银行", 0), "M1 迁过来的词")
        eq(read(P), picked, "M1 nova_picked.txt 原样")
        eq(read(W), nil, "M1 不建 nova_words.txt")
        -- 迁过来以后照常学：追加在后面。
        librime_commit(ctx, "归档")
        expect({ learnt("gvdh", "归档") }, "M1 迁移后照常学")
        eq(read(L), row("lqrs", "刘荣", 0) .. row("ynhh", "银行", 0) .. row("gvdh", "归档"), "M1 追加在后面")
        -- 同一个进程里再起一个会话：不再迁，反查词典也不再打开。
        start("gvdh", {})
        expect({}, "M1 同一个进程只迁一次")
    end

    -- M2. 重启（模块重新加载）时 nova_learned.txt 已经在：不再迁，nova_picked.txt 里后来多出来的词也不迁。
    -- 先看文件在不在，在就不打开反查词典。
    do
        fresh()
        ReverseLookup = function(name)
            note("ReverseLookup " .. name)
            return { lookup = function() return "lq~" end }
        end
        write(L, row("gvdh", "归档", 5))
        write(P, "刘刘\n")
        start("gvdh", {})
        expect({}, "M2 文件已在：不迁、不打开反查词典")
        eq(read(L), row("gvdh", "归档", 5), "M2 nova_learned.txt 不动")
        eq(read(P), "刘刘\n", "M2 nova_picked.txt 原样")
    end

    -- M3. 只有 nova_learned.txt.bak（Windows 上别的会话正写到一半，见 nova_store）：当作已经迁过，不迁、不建文件。
    do
        fresh()
        ReverseLookup = function(name)
            note("ReverseLookup " .. name)
            return { lookup = function() return "lq~" end }
        end
        write(L .. ".bak", row("gvdh", "归档", 5))
        write(P, "刘刘\n")
        start("gvdh", {})
        expect({}, "M3 有 .bak：不迁、不打开反查词典")
        eq(read(L), nil, "M3 不建 nova_learned.txt")
        eq(read(L .. ".bak"), row("gvdh", "归档", 5), "M3 .bak 不动")
        eq(read(P), "刘刘\n", "M3 nova_picked.txt 原样")
    end

    -- M4. 有反查词典、没有 nova_picked.txt（新用户）：写一个空的 nova_learned.txt，之后不再迁。
    do
        fresh()
        ReverseLookup = function(name)
            note("ReverseLookup " .. name)
            return { lookup = function() return "" end }
        end
        start("gvdh", {})
        expect({ "ReverseLookup nova_wx",
                 "log.info nova_tree_keys: nova_picked.txt 迁进 nova_learned.txt 0 个，0 个推不出编码没迁" }, "M4 新用户")
        eq(read(L), "", "M4 空的 nova_learned.txt")
        eq(read(P), nil, "M4 不建 nova_picked.txt")
    end

    -- M5. 迁移出错（反查词典抛错）：init 兜住、打 log.error，不建文件，照常打字学词。
    -- 这之后一学到词 nova_learned.txt 就在了，下次启动不会再迁（nova_picked 里的词就迁不过来了）。
    do
        fresh()
        ReverseLookup = function(name)
            note("ReverseLookup " .. name)
            return { lookup = function() error("反查出错", 0) end }
        end
        write(P, "刘荣\n")
        local ctx = start("gvdh", { tree = tree(block("1a0", 0, 4, "gvdh", "归档")) })
        expect({ "ReverseLookup nova_wx", "log.error nova_tree_keys: 反查出错" }, "M5 迁移出错")
        eq(read(L), nil, "M5 不建 nova_learned.txt")
        librime_commit(ctx, "归档")
        expect({ learnt("gvdh", "归档") }, "M5 照常学词")
        eq(read(L), row("gvdh", "归档"), "M5 nova_picked 的词没迁过来")
        eq(read(P), "刘荣\n", "M5 nova_picked.txt 原样")
    end

    -- U1. 上屏后紧跟退格（不在组字）：撤销这次上屏对 nova_learned、nova_bounds 的改动，恢复到上屏前的样子
    -- （顺序、时间、被退回的标记都照原样，不经过存储模块的写操作）；退格照常交给应用（返回 2），只撤学习，
    -- 不碰已经上屏的文字。账在 nova_pairs 的按键处理里开（它是第一个处理器），上屏通知里记一笔（见 nova_undo）。
    do
        fresh()
        local learned0 = row("gvdh", "鬼当", 5) .. row("xyyu", "星语", 6, true)
        local bounds0 = "lq\t刘\tannq\t按钮\n"
        write(L, learned0)
        write(B, bounds0)
        local ctx, env = start("gvdhannq", {
            pairs = true,
            tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("1a0", 4, 8, "annq", "按钮")),
            props = { nova_replaced = "0:4:gvdh:鬼当\t归档\n", nova_resized = "4:gvdhan\n" } })
        eq(press_all(env, SPACE), 2, "U1 空格交给 librime")
        librime_commit(ctx, "归档按钮")
        expect({ "learned.reject gvdh 鬼当", "bounds.put gvdh 归档 annq 按钮", learnt("gvdh", "归档"), learnt("annq", "按钮") },
            "U1 上屏时学")
        files(bounds0 .. "gvdh\t归档\tannq\t按钮\n",
            row("gvdh", "鬼当", 5, true) .. row("xyyu", "星语", 6, true) .. row("gvdh", "归档") .. row("annq", "按钮"),
            "U1 上屏后")
        eq(ctx:get_property("nova_lm_undo"), "", "U1 上屏时不通知 nova_lm 撤销")
        eq(press_all(env, BACKSPACE), 2, "U1 退格交给应用")
        expect({}, "U1 撤销不走存储模块的写操作")
        files(bounds0, learned0, "U1 恢复到上屏前")
        -- 同时告诉 nova_lm 撤掉这次上屏记下的（它在下一个键时做，见 nova_lm.cc）。
        eq(ctx:get_property("nova_lm_undo"), "1", "U1 通知 nova_lm 撤销")
        -- 撤过一次，账就作废了：再按退格什么都不变，也不再通知（nova_lm 还没取走的那一个留着）。
        ctx.properties.nova_lm_undo = ""
        press_all(env, BACKSPACE)
        files(bounds0, learned0, "U1 再按退格不变")
        eq(ctx:get_property("nova_lm_undo"), "", "U1 再按退格不再通知")
    end

    -- U2. 上屏以后先按了别的键（这里是 ←）再退格：不撤（隔了别的键就不能再撤）。
    do
        fresh()
        write(L, row("gvdh", "归档", 5))
        local ctx, env = start("xmuiqi", { pairs = true, tree = tree(block("1a0", 0, 6, "xmuiqi", "显示器")) })
        press_all(env, SPACE)
        librime_commit(ctx, "显示器")
        expect({ learnt("xmuiqi", "显示器") }, "U2 上屏时学")
        press_all(env, LEFT)
        press_all(env, BACKSPACE)
        files(nil, row("gvdh", "归档", 5) .. row("xmuiqi", "显示器"), "U2 隔了别的键不撤")
        eq(ctx:get_property("nova_lm_undo"), "", "U2 不通知 nova_lm")
    end

    -- U3. 空格上屏前面完整的部分、末尾半个音节留在输入里：接着按退格是删这个字母（在组字），不撤。
    do
        fresh()
        local ctx, env = start("gvdhannqx", { pairs = true,
            tree = tree(block("1a0", 0, 4, "gvdh", "归档"), block("0oa0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } } })
        eq(press_all(env, SPACE), 1, "U3 空格由 nova_tree_keys 接")
        expect({ "ctx:select 0", learnt("gvdh", "归档") }, "U3 上屏时学")
        eq(ctx.input, "x", "U3 半个音节留下")
        press_all(env, BACKSPACE)
        eq(read(L), row("gvdh", "归档"), "U3 在组字时退格不撤")
    end

    -- U4. 整段换备选、菜单里找不到时 nova_tree_keys 自己 commit_text（不经过上屏通知），这一笔它自己记：紧跟的退格照样撤。
    do
        fresh()
        write(L, row("gvdh", "归档", 5))
        local _, env = start("xmuiqi", { pairs = true,
            tree = tree(block("0oa0", 0, 6, "xmuiqi", "现实期", { { "显示器", 6 } })),
            cands = { { "现实期", 0, 6 } } })
        eq(press_all(env, 0x31), 1, "U4 选备选")
        expect({ learnt("xmuiqi", "显示器"), "commit_text 显示器", "ctx:clear" }, "U4 记词、自己上屏")
        press_all(env, BACKSPACE)
        files(nil, row("gvdh", "归档", 5), "U4 撤回到上屏前")
    end

    -- U5. 整段换备选走 ctx:select（librime 上屏，经过上屏通知）：紧跟的退格照样撤。上屏前没有 nova_learned.txt 的，
    -- 撤完是一个空文件（内容一样，文件留着）。
    do
        fresh()
        local _, env = start("ubdk", { pairs = true,
            tree = tree(block("0oa0", 0, 4, "ubdk", "收到", { { "首道", 4 } })),
            cands = { { "收到", 0, 4 }, { "首道", 0, 4 } } })
        eq(press_all(env, 0x31), 1, "U5 选备选")
        expect({ learnt("ubdk", "首道"), "ctx:select 1" }, "U5 记词、走 ctx:select")
        eq(read(L), row("ubdk", "首道"), "U5 上屏后")
        press_all(env, BACKSPACE)
        files(nil, "", "U5 撤完是空文件")
    end

    -- U6. 账记着是哪个会话开的：会话 A 上屏，接着在会话 B 按退格，不撤。
    do
        fresh()
        local ctx, env = start("xmuiqi", { pairs = true, tree = tree(block("1a0", 0, 6, "xmuiqi", "显示器")) })
        press_all(env, SPACE)
        librime_commit(ctx, "显示器")
        local other_ctx, other = start("", { pairs = true })
        press_all(other, BACKSPACE)
        eq(read(L), row("xmuiqi", "显示器"), "U6 别的会话的退格不撤")
        eq(ctx:get_property("nova_lm_undo") .. other_ctx:get_property("nova_lm_undo"), "", "U6 两个会话都不通知 nova_lm")
    end

    -- U7. 上屏时什么都没学（存储没有可撤的），紧跟的退格照样通知 nova_lm：它可能记了这次上屏的词。
    do
        fresh()
        local ctx, env = start("gvdhannq", { pairs = true,
            tree = tree(block("0oa0", 0, 4, "gvdh", "归档"), block("0a0", 4, 8, "annq", "按钮")),
            cands = { { "归档按钮", 0, 8 } } })
        press_all(env, SPACE)
        librime_commit(ctx, "归档按钮")
        expect({}, "U7 什么都没学")
        press_all(env, BACKSPACE)
        eq(ctx:get_property("nova_lm_undo"), "1", "U7 照样通知 nova_lm")
    end
end

local ok, err = pcall(run)
os.execute("rm -rf '" .. root .. "'")
if not ok then error(err, 0) end
print(string.format("PASS %d learning checks (nova_tree_keys 学词)", n))
