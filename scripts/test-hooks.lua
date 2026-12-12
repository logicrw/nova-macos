-- Run from nova-macos/: lua scripts/test-hooks.lua (Lua 5.3+).
package.path = "nova-schema/lua/?.lua;" .. package.path

local errors = {}
log = {
    error = function(msg)
        errors[#errors + 1] = tostring(msg)
    end,
}

Candidate = function(kind, a, b, text, comment)
    return { type = kind, _start = a, _end = b, text = text, comment = comment or "" }
end

local function stream(candidates)
    return {
        iter = function()
            local i = 0
            return function()
                i = i + 1
                return candidates[i]
            end
        end,
    }
end

local tmp_root = os.tmpname()
os.remove(tmp_root)
local function mkdir(p)
    assert(os.execute('mkdir -p "' .. p .. '"'))
end
mkdir(tmp_root .. "/shared/plugins/zrm")
mkdir(tmp_root .. "/user_data/plugin_data")
assert(os.execute('cp nova-schema/nova_quanpin.txt "' .. tmp_root .. '/shared/nova_quanpin.txt"'))
assert(os.execute('cp -R plugins/zrm/* "' .. tmp_root .. '/shared/plugins/zrm/"'))
rime_api = {
    get_shared_data_dir = function() return tmp_root .. "/shared" end,
    get_user_data_dir = function() return tmp_root .. "/user_data" end,
}

local hooks = require("nova_hooks")

-- Mock Rime context & notifier
local function make_ctx()
    local listeners = {}
    local ctx = {
        properties = {},
        commit_text = "",
        commit_notifier = {
            connect = function(_, fn)
                listeners[#listeners + 1] = fn
                return {
                    disconnect = function()
                        for i, l in ipairs(listeners) do
                            if l == fn then table.remove(listeners, i) break end
                        end
                    end,
                }
            end,
        },
    }
    function ctx:get_property(k) return self.properties[k] end
    function ctx:set_property(k, v) self.properties[k] = v end
    function ctx:get_commit_text() return self.commit_text end
    function ctx:fire_commit(text)
        self.commit_text = text
        for _, fn in ipairs(listeners) do fn(self) end
    end
    return ctx
end

local function write_file(p, content)
    local f = assert(io.open(p, "wb"))
    f:write(content)
    f:close()
end

local p1_dir = tmp_root .. "/plugin_normal/"
local p2_dir = tmp_root .. "/plugin_sandbox/"
local p3_dir = tmp_root .. "/plugin_loop/"
local p4_dir = tmp_root .. "/plugin_pcall_loop/"
local secret_file = tmp_root .. "/secret.txt"

mkdir(p1_dir)
mkdir(p2_dir)
mkdir(p3_dir)
mkdir(p4_dir)
mkdir(tmp_root .. "/user_data/plugin_data")
write_file(secret_file, "TOP_SECRET")
write_file(p1_dir .. "data.txt", "hello-data")

local ctx = make_ctx()
local env = { engine = { context = ctx } }
hooks.processor.init(env)
hooks.translator.init(env)
hooks.filter.init(env)

local passed = 0
local function check(cond, msg)
    assert(cond, msg)
    passed = passed + 1
end

-- 1. Empty nova_hooks fast-path
do
    ctx:set_property("nova_hooks", "")
    ctx:set_property("nova_plugins_gen", "1")
    local res = hooks.processor.func({ keycode = 0x61 }, env)
    check(res == 2, "empty hooks processor returns kNoop")

    local out = {}
    yield = function(c) out[#out + 1] = c end
    hooks.translator.func("abc", { _start = 0, _end = 3 }, env)
    check(#out == 0, "empty hooks translator yields nothing")

    hooks.filter.func(stream({ Candidate("word", 0, 3, "原词") }), env)
    check(#out == 1 and out[1].text == "原词", "empty hooks filter passes through")
end

-- 2. Normal on_key, on_translate, on_filter (with override_empty_tree), on_commit + nova.read_file
do
    write_file(p1_dir .. "manifest.yaml", "id: plugin_normal\ntype: hook\ncapabilities: override_empty_tree\n")
    write_file(p1_dir .. "hook.lua", [[
        return {
            on_key = function(key, c)
                if key.keycode == 0x20 then return true end
                return nil
            end,
            on_translate = function(input, seg, c)
                if input == "hi" then
                    local data = nova.read_file("data.txt")
                    return {
                        { text = nova.id .. ":" .. data, comment = "v1" },
                        "plain-str",
                    }
                end
            end,
            on_filter = function(cands, c)
                local out = {}
                for i = #cands, 1, -1 do
                    out[#out + 1] = cands[i]
                end
                return out
            end,
            on_commit = function(text, c)
                nova.storage.set("last_commit", text)
            end,
        }
    ]])

    ctx:set_property("nova_user_lua_dir", tmp_root .. "/user_data/")
    ctx:set_property("nova_hooks", p1_dir)
    ctx:set_property("nova_plugins_gen", "2")

    check(hooks.processor.func({ keycode = 0x20 }, env) == 1, "on_key true -> kAccepted")
    check(hooks.processor.func({ keycode = 0x61 }, env) == 2, "on_key nil -> kNoop")

    local tr_out = {}
    yield = function(c) tr_out[#tr_out + 1] = c end
    hooks.translator.func("hi", { _start = 0, _end = 2 }, env)
    check(#tr_out == 2, "on_translate yields 2 candidates")
    check(tr_out[1].text == "plugin_normal:hello-data" and tr_out[1].comment == "v1", "nova.id & read_file work")
    check(tr_out[2].text == "plain-str", "string candidate converted")

    local fl_out = {}
    yield = function(c) fl_out[#fl_out + 1] = c end
    hooks.filter.func(stream({ Candidate("w", 0, 2, "A"), Candidate("w", 0, 2, "B") }), env)
    check(#fl_out == 2 and fl_out[1].text == "B" and fl_out[2].text == "A", "on_filter reversed candidates with override_empty_tree")

    ctx:fire_commit("测试上屏")
    local sf = assert(io.open(tmp_root .. "/user_data/plugin_data/plugin_normal.tsv", "rb"))
    local sdata = sf:read("a")
    sf:close()
    check(sdata:find("last_commit\t测试上屏", 1, true) ~= nil, "on_commit persisted via nova.storage")
end

-- 3. Hot reload when nova_plugins_gen changes
do
    write_file(p1_dir .. "hook.lua", [[
        return {
            on_translate = function(input)
                if input == "hi" then return { { text = "reloaded-v2" } } end
            end,
        }
    ]])
    -- Same gen: still cached v1
    local tr_out = {}
    yield = function(c) tr_out[#tr_out + 1] = c end
    hooks.translator.func("hi", { _start = 0, _end = 2 }, env)
    check(tr_out[1].text == "plugin_normal:hello-data", "same gen keeps cached hook")

    -- Bump gen: hot reloads v2
    ctx:set_property("nova_plugins_gen", "3")
    tr_out = {}
    hooks.translator.func("hi", { _start = 0, _end = 2 }, env)
    check(#tr_out == 1 and tr_out[1].text == "reloaded-v2", "new gen hot-reloads hook")
end

-- 4. Sandbox isolation (os, io, package, require, dofile, loadfile, debug, _G, path traversal)
do
    write_file(p2_dir .. "hook.lua", [[
        return {
            on_translate = function()
                local blocked = (
                    os == nil and
                    io == nil and
                    package == nil and
                    require == nil and
                    dofile == nil and
                    loadfile == nil and
                    debug == nil and
                    _G == nil
                )
                local trav1 = nova.read_file("../secret.txt")
                local trav2 = nova.read_file("/etc/passwd")
                local trav3 = nova.read_file("sub/../../secret.txt")
                local ro_ok = not pcall(function() nova.id = "hacked" end)
                local ok_str = (blocked and trav1 == nil and trav2 == nil and trav3 == nil and ro_ok) and "SAFE" or "LEAK"
                return { { text = ok_str } }
            end,
        }
    ]])
    ctx:set_property("nova_hooks", p2_dir)
    ctx:set_property("nova_plugins_gen", "4")
    local tr_out = {}
    yield = function(c) tr_out[#tr_out + 1] = c end
    hooks.translator.func("x", { _start = 0, _end = 1 }, env)
    check(#tr_out == 1 and tr_out[1].text == "SAFE", "sandbox blocks forbidden globals and traversal")
end

-- 5. Circuit breaker: infinite loop aborted & auto-disabled
do
    errors = {}
    write_file(p3_dir .. "hook.lua", [[
        return {
            on_translate = function(input, seg, c)
                local n = tonumber(nova.storage.get("loop_runs") or "0") + 1
                nova.storage.set("loop_runs", tostring(n))
                while true do end
            end,
        }
    ]])
    ctx:set_property("nova_hooks", p3_dir)
    ctx:set_property("nova_plugins_gen", "5")

    local tr_out = {}
    yield = function(c) tr_out[#tr_out + 1] = c end
    hooks.translator.func("x", { _start = 0, _end = 1 }, env)
    local lf = assert(io.open(tmp_root .. "/user_data/plugin_data/plugin_loop.tsv", "rb"))
    local ldata = lf:read("a")
    lf:close()
    check(ldata:find("loop_runs\t1", 1, true) ~= nil, "loop hook ran once before abort")
    check(#errors == 1 and errors[1]:find("instruction limit exceeded", 1, true) ~= nil, "loop timeout logged")

    -- Subsequent call in same gen must NOT run the disabled hook
    hooks.translator.func("x", { _start = 0, _end = 1 }, env)
    local lf2 = assert(io.open(tmp_root .. "/user_data/plugin_data/plugin_loop.tsv", "rb"))
    local ldata2 = lf2:read("a")
    lf2:close()
    check(ldata2:find("loop_runs\t1", 1, true) ~= nil, "disabled hook skipped on subsequent calls")

    -- Also verify pcall cannot swallow the instruction limit
    errors = {}
    write_file(p4_dir .. "hook.lua", [[
        return {
            on_translate = function()
                while true do
                    pcall(function() end)
                end
            end,
        }
    ]])
    ctx:set_property("nova_hooks", p4_dir)
    ctx:set_property("nova_plugins_gen", "6")
    hooks.translator.func("x", { _start = 0, _end = 1 }, env)
    check(#errors == 1 and errors[1]:find("instruction limit exceeded", 1, true) ~= nil, "pcall cannot bypass instruction limit")
end

-- 6. Plugin API v2: settings, storage, commit_text, request_idle / on_idle, tree.add_alts
do
    local p5_dir = tmp_root .. "/plugin_v2/"
    mkdir(p5_dir)
    mkdir(tmp_root .. "/user_data/plugin_settings")
    mkdir(tmp_root .. "/user_data/plugin_data")
    write_file(p5_dir .. "manifest.yaml", [[
id: plugin_v2
type: hook
name: V2 Test
version: 1.0.0
author: Test
license: MIT
settings:
  enabled_flag: {type: bool, label: "开关", default: true}
  wait_sec: {type: slider, label: "等待", min: 0, max: 5, step: 0.5, default: 1.5}
  style: {type: select, label: "风格", options: "a:甲|b:乙", default: "a"}
files:
  hook.lua: 00
]])
    write_file(p5_dir .. "hook.lua", [[
        return {
            on_key = function(key, c)
                if key.keycode == 0xffc5 then
                    nova.storage.set("k1", "line1\nline2\tval")
                    nova.commit_text("DIRECT:" .. nova.settings.style .. ":" .. tostring(nova.settings.wait_sec))
                    return true
                end
            end,
            on_idle = function(c)
                nova.storage.set("idle_callback_ran", "yes")
            end,
            on_filter = function(cands, c)
                if not nova.is_idle(c) then
                    nova.request_idle(c, nova.settings.wait_sec * 1000)
                    return nil
                end
                local saved = nova.storage.get("k1") or ""
                nova.tree.add_alts(c, 1, {
                    { text = "补备选", from = 0, to = 4, code = "nihk" },
                    { text = saved:find("\n", 1, true) and "转义正常" or "转义坏了" },
                })
                return nil
            end,
        }
    ]])

    local committed_texts = {}
    env.engine.commit_text = function(_, t) committed_texts[#committed_texts + 1] = t end
    ctx.input = "nihz"
    ctx.refresh_non_confirmed_composition = function() end
    ctx:set_property("nova_user_lua_dir", tmp_root .. "/user_data/")
    ctx:set_property("nova_hooks", p5_dir)
    ctx:set_property("nova_plugins_gen", "7")

    -- Default settings + commit_text + storage write
    check(hooks.processor.func({ keycode = 0xffc5 }, env) == 1, "v2 F8 key accepted")
    check(committed_texts[#committed_texts] == "DIRECT:a:1.5", "v2 default settings & commit_text work")

    -- Override settings via plugin_settings/<id>.tsv and hot-reload
    write_file(tmp_root .. "/user_data/plugin_settings/plugin_v2.tsv", "style\tb\nwait_sec\t2.5\n")
    ctx:set_property("nova_plugins_gen", "8")
    check(hooks.processor.func({ keycode = 0xffc5 }, env) == 1, "v2 F8 after reload accepted")
    check(committed_texts[#committed_texts] == "DIRECT:b:2.5", "v2 overridden settings loaded")

    -- First filter pass requests idle (2500ms) without modifying nova_tree
    ctx:set_property("nova_tree", "0a0\t0\t4\tnihz\t你号\31")
    ctx:set_property("nova_idle_state", "")
    yield = function() end
    hooks.filter.func(stream({ Candidate("sentence", 0, 4, "你号") }), env)
    check(ctx:get_property("nova_idle_ms") == "2500", "v2 request_idle wrote 2500ms")

    -- Simulate frontend firing idle F20
    ctx:set_property("nova_idle_fired", "1")
    check(hooks.processor.func({ keycode = 0xffd1 }, env) == 1, "v2 idle F20 handled")
    local idf = assert(io.open(tmp_root .. "/user_data/plugin_data/plugin_v2.tsv", "rb"))
    local iddata = idf:read("a")
    idf:close()
    check(iddata:find("idle_callback_ran\tyes", 1, true) ~= nil, "v2 on_idle invoked")
    check(ctx:get_property("nova_idle_state") == "nihz", "v2 idle state latched to current input")

    -- Re-run filter in idle state: storage round-tripped from disk & tree.add_alts appended alts
    hooks.filter.func(stream({ Candidate("sentence", 0, 4, "你号") }), env)
    local tree_after = ctx:get_property("nova_tree") or ""
    check(tree_after:find("0oa0\t", 1, true) ~= nil, "v2 tree.add_alts added overview flag o")
    check(tree_after:find("补备选\031\0314\0310\031nihk", 1, true) ~= nil, "v2 tree.add_alts encoded replacement code")
    check(tree_after:find("转义正常", 1, true) ~= nil, "v2 storage persisted multiline/tab value")
end

-- 7. Split hook plugins: nova.set_alt_gate + nova.alt_gate_allow, multi-plugin add_alts, lookup, commit_text & storage
do
    rime_api = {
        get_user_data_dir = function() return tmp_root .. "/user_data" end,
        get_shared_data_dir = function() return tmp_root .. "/shared" end,
    }
    ctx.get_option = function(_, opt) return opt == "zrm" end
    local committed = {}
    env.engine.commit_text = function(_, t) committed[#committed + 1] = t end

    local dict_dir = tmp_root .. "/dict_fixture/"
    local gate_dir = tmp_root .. "/gate_plugin/"
    local abbrev_dir = tmp_root .. "/abbrev_plugin/"
    local typo_dir = tmp_root .. "/typo_plugin/"
    local quick_dir = tmp_root .. "/quick_plugin/"
    mkdir(dict_dir)
    mkdir(gate_dir)
    mkdir(abbrev_dir)
    mkdir(typo_dir)
    mkdir(quick_dir)

    write_file(dict_dir .. "words.tsv", "你好\tni hao\t500\n")

    write_file(gate_dir .. "manifest.yaml", [[
id: gate_plugin
type: hook
name: Alt Gate Controller
version: 1.0.0
author: Nova
license: MIT
settings:
  auto_show: {type: bool, label: "自动展示", default: true}
  idle_ms: {type: slider, label: "停顿毫秒", min: 0, max: 2000, step: 50, default: 0}
files:
  hook.lua: 00
]])
    write_file(gate_dir .. "hook.lua", [[
        nova.set_alt_gate({
            auto_show = nova.settings.auto_show,
            idle_ms = nova.settings.idle_ms,
        })
        return {}
    ]])

    write_file(abbrev_dir .. "hook.lua", [[
        return {
            on_filter = function(cands, c)
                if not nova.alt_gate_allow(c) then return nil end
                local raw = nova.layout(c).raw
                if #raw >= 2 and raw:match("^[a-z]+$") then
                    local custom = nova.storage.get("abbr:" .. raw)
                    local list = {}
                    if custom and custom ~= "" then list[#list + 1] = custom end
                    list[#list + 1] = raw:upper()
                    nova.tree.add_alts(c, 1, list)
                end
                return nil
            end,
            on_commit = function(text, c)
                if text:match("^[A-Za-z]+$") and text:match("[A-Z]") and text:match("[a-z]") then
                    nova.storage.set("abbr:" .. text:lower(), text)
                end
            end,
        }
    ]])

    write_file(typo_dir .. "hook.lua", [[
        return {
            on_filter = function(cands, c)
                if not nova.alt_gate_allow(c) then return nil end
                local hits = nova.lookup("nihk", 4)
                local alts = {}
                for _, h in ipairs(hits) do
                    alts[#alts + 1] = { text = h.text, from = 0, to = #c.input, code = "nihk" }
                end
                if #alts > 0 then
                    nova.tree.add_alts(c, 1, alts)
                end
                return nil
            end,
        }
    ]])

    write_file(quick_dir .. "hook.lua", [[
        local lines = { "稳住别浪，团战能赢！", "集合准备推进！", "注意观察小地图！" }
        return {
            on_key = function(key, c)
                if key.keycode == 0xffc5 then
                    local last = nova.storage.get("last_line") or lines[1]
                    nova.commit_text(last)
                    return true
                end
            end,
            on_translate = function(input)
                if input == "odx" then
                    return lines
                end
            end,
            on_commit = function(text)
                if #text >= 6 then
                    nova.storage.set("last_line", text)
                end
            end,
        }
    ]])

    ctx:set_property("nova_dicts", dict_dir)
    ctx:set_property("nova_user_lua_dir", tmp_root .. "/user_data/")
    ctx:set_property("nova_plugins_gen", "9")
    require("nova_dicts").sync(ctx)

    -- 7a. Quick phrase hook: F8 direct commit_text, on_translate, storage persistence
    ctx.input = ""
    ctx:set_property("nova_hooks", quick_dir)
    check(hooks.processor.func({ keycode = 0xffc5 }, env) == 1, "quick_plugin F8 accepted")
    check(#committed == 1 and committed[1] == "稳住别浪，团战能赢！", "quick_plugin F8 committed default line")

    local qp_out = {}
    yield = function(c) qp_out[#qp_out + 1] = c end
    hooks.translator.func("odx", { _start = 0, _end = 3 }, env)
    check(#qp_out == 3, "quick_plugin odx yields 3 candidates")

    ctx:fire_commit("自定义快捷短语测试")
    check(hooks.processor.func({ keycode = 0xffc5 }, env) == 1, "quick_plugin F8 after commit accepted")
    check(committed[#committed] == "自定义快捷短语测试", "quick_plugin persisted last_line in storage")

    local multi_hooks = table.concat({ gate_dir, abbrev_dir, typo_dir }, "\n")

    -- 7b. Alt gate immediate mode (auto_show = true, idle_ms = 0) + multi-plugin add_alts + nova.lookup
    ctx.input = "llm"
    ctx:set_property("nova_qp_raw", "llm")
    ctx:set_property("nova_cursor", "")
    ctx:set_property("nova_idle_state", "")
    ctx:set_property("nova_idle_ms", "")
    ctx:set_property("nova_tree", "0a0\t0\t3\tllm\t老流氓\31")
    ctx:set_property("nova_hooks", multi_hooks)
    ctx:set_property("nova_plugins_gen", "10")
    yield = function() end
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    local tree_imm = ctx:get_property("nova_tree") or ""
    check(tree_imm:find("0oa0\t", 1, true) ~= nil, "immediate mode opened overview flag o")
    check(tree_imm:find("LLM", 1, true) ~= nil, "abbrev_plugin injected LLM in immediate mode")
    check(tree_imm:find("你好\031\0313\0310\031nihk", 1, true) ~= nil, "typo_plugin composed lookup alt onto same block")

    -- 面板只有一列：别的块已经挂着候选列（标记 o）时，插件的备选照样挂上，但不再打开第二列。
    ctx:set_property("nova_tree", "0a0\t0\t3\tllm\t老流氓\31\n0oa0\t3\t5\tzz\t在\31\t再\31\0315")
    ctx:set_property("nova_plugins_gen", "10b")
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    local tree_col = ctx:get_property("nova_tree") or ""
    local first_line = tree_col:match("^[^\n]*") or ""
    check(first_line:find("LLM", 1, true) ~= nil, "single column: plugin alts still attached to block 1")
    check(first_line:match("^[^\t]*"):find("o", 1, true) == nil,
        "single column: plugin does not open a second column while another block has o, got " .. first_line:match("^[^\t]*"))

    -- Remember custom mixed-case abbreviation via on_commit + storage
    ctx:fire_commit("Llm")
    ctx:set_property("nova_tree", "0a0\t0\t3\tllm\t老流氓\31")
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    local tree_mem = ctx:get_property("nova_tree") or ""
    check(tree_mem:find("Llm\031", 1, true) ~= nil, "abbrev_plugin remembered custom mixed-case commit")

    -- 7c. Alt gate pause mode (auto_show = true, idle_ms = 400)
    write_file(tmp_root .. "/user_data/plugin_settings/gate_plugin.tsv", "auto_show\ttrue\nidle_ms\t400\n")
    ctx:set_property("nova_plugins_gen", "11")
    ctx:set_property("nova_cursor", "")
    ctx:set_property("nova_idle_state", "")
    ctx:set_property("nova_idle_ms", "")
    ctx:set_property("nova_tree", "0a0\t0\t3\tllm\t老流氓\31")
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    check((ctx:get_property("nova_tree") or "") == "0a0\t0\t3\tllm\t老流氓\31", "idle_ms > 0 suppresses alts before pause")
    check(ctx:get_property("nova_idle_ms") == "400", "alt_gate_allow scheduled 400ms idle timer")

    -- Explicit cursor focus bypasses idle wait immediately
    ctx:set_property("nova_cursor", "0")
    ctx:set_property("nova_tree", "0fa0\t0\t3\tllm\t老流氓\31")
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    check((ctx:get_property("nova_tree") or ""):find("LLM", 1, true) ~= nil, "focused block bypasses idle_ms gate")

    -- Clear focus, fire F20 idle timer -> allows multi-plugin alts
    ctx:set_property("nova_cursor", "")
    ctx:set_property("nova_idle_fired", "1")
    check(hooks.processor.func({ keycode = 0xffd1 }, env) == 1, "idle F20 accepted for gate")
    ctx:set_property("nova_tree", "0a0\t0\t3\tllm\t老流氓\31")
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    local tree_paused = ctx:get_property("nova_tree") or ""
    check(tree_paused:find("LLM", 1, true) ~= nil and tree_paused:find("你好", 1, true) ~= nil, "after idle F20 both plugins inject alts")

    -- 7d. Alt gate focus-only mode (auto_show = false)
    write_file(tmp_root .. "/user_data/plugin_settings/gate_plugin.tsv", "auto_show\tfalse\nidle_ms\t0\n")
    ctx:set_property("nova_plugins_gen", "12")
    ctx:set_property("nova_cursor", "")
    ctx:set_property("nova_idle_state", "llm")
    ctx:set_property("nova_idle_ms", "")
    ctx:set_property("nova_tree", "0a0\t0\t3\tllm\t老流氓\31")
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    check((ctx:get_property("nova_tree") or "") == "0a0\t0\t3\tllm\t老流氓\31", "auto_show=false blocks alts even when idle")
    check((ctx:get_property("nova_idle_ms") or "") == "", "auto_show=false does not schedule idle timer")

    ctx:set_property("nova_cursor", "0")
    ctx:set_property("nova_tree", "0fa0\t0\t3\tllm\t老流氓\31")
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    local tree_focus = ctx:get_property("nova_tree") or ""
    check(tree_focus:find("LLM", 1, true) ~= nil and tree_focus:find("你好", 1, true) ~= nil, "auto_show=false allows alts when block is focused")
end

-- 8. Hardened sandbox: read-only ctx proxy, cands[1] protection, capabilities, priority, multi-plugin services & now_ms
do
    local p_ro = tmp_root .. "/plugin_ro_ctx/"
    local p_hi = tmp_root .. "/plugin_prio_hi/"
    local p_lo = tmp_root .. "/plugin_prio_lo/"
    local p_cap = tmp_root .. "/plugin_cap_clear/"
    mkdir(p_ro); mkdir(p_hi); mkdir(p_lo); mkdir(p_cap)

    -- 8a. Read-only ctx proxy blocks ctx.input write, set_property, clear; on_filter cannot replace cands[1] when nova_tree active
    write_file(p_ro .. "manifest.yaml", "id: plugin_ro_ctx\ntype: hook\ncapabilities: override_empty_tree\n")
    write_file(p_ro .. "hook.lua", [[
        return {
            on_filter = function(cands, c)
                local blocked_write = not pcall(function() c.input = "evil" end)
                local blocked_set = (c.set_property == nil)
                local blocked_clear = (c.clear == nil)
                local blocked_secret = (c:get_property("nova_hooks") == nil)
                local ok_read = (c:get_property("nova_tree") ~= nil)
                local blocked_cap = not pcall(function() nova.clear_composition(c) end)
                nova.storage.set("ro_check", (blocked_write and blocked_set and blocked_clear and blocked_secret and ok_read and blocked_cap) and "OK" or "FAIL")
                return { { text = "HIJACKED" } }
            end,
        }
    ]])
    ctx.input = "nihao"
    ctx:set_property("nova_tree", "0a0\t0\t5\tnihao\t你好\31")
    ctx:set_property("nova_hooks", p_ro)
    ctx:set_property("nova_plugins_gen", "20")
    local fl_out = {}
    yield = function(c) fl_out[#fl_out + 1] = c end
    hooks.filter.func(stream({ Candidate("sentence", 0, 5, "你好") }), env)
    check(#fl_out == 1 and fl_out[1].text == "你好", "on_filter blocked from replacing cands[1] when nova_tree is active")
    local rf = assert(io.open(tmp_root .. "/user_data/plugin_data/plugin_ro_ctx.tsv", "rb"))
    local rdata = rf:read("a")
    rf:close()
    check(rdata:find("ro_check\tOK", 1, true) ~= nil, "ctx proxy enforces read-only & capability gating")

    -- 8b. Priority ordering (higher priority runs first) + nova.services + conflict detection + now_ms
    write_file(p_lo .. "manifest.yaml", "id: plugin_prio_lo\ntype: hook\npriority: 10\nsettings:\n  hotkey: {type: select, default: \"f8\"}\n")
    write_file(p_lo .. "hook.lua", [[
        nova.services.register("order_svc", "lo")
        return {
            on_key = function() return nil end,
            on_translate = function()
                local t1 = nova.now_ms()
                local t2 = nova.now_ms()
                local svcs = nova.services.get("order_svc")
                local tag = (#svcs == 2 and svcs[1].value == "hi" and svcs[2].value == "lo" and t2 >= t1 and t1 >= 0 and t1 < 1000000000000) and "LO_OK" or "LO_BAD"
                return { { text = tag } }
            end,
        }
    ]])
    write_file(p_hi .. "manifest.yaml", "id: plugin_prio_hi\ntype: hook\npriority: 50\nsettings:\n  hotkey: {type: select, default: \"f8\"}\n")
    write_file(p_hi .. "hook.lua", [[
        nova.services.register("order_svc", "hi")
        return {
            on_key = function() return nil end,
            on_translate = function() return { { text = "HI_FIRST" } } end,
        }
    ]])
    -- List p_lo before p_hi in nova_hooks; priority 50 must still run before priority 10
    ctx:set_property("nova_hooks", p_lo .. "\n" .. p_hi)
    ctx:set_property("nova_plugins_gen", "21")
    local tr_out = {}
    yield = function(c) tr_out[#tr_out + 1] = c end
    hooks.translator.func("x", { _start = 0, _end = 1 }, env)
    check(#tr_out == 2 and tr_out[1].text == "HI_FIRST" and tr_out[2].text == "LO_OK", "priority sorts higher first + nova.services + wall now_ms")
    local conflicts = hooks._conflicts()
    local saw_hk_conflict, saw_svc_conflict = false, false
    for _, c in ipairs(conflicts) do
        if c.kind == "hotkey" and c.key == "f8" then saw_hk_conflict = true end
        if c.kind == "service" and c.key == "order_svc" then saw_svc_conflict = true end
    end
    check(saw_hk_conflict and saw_svc_conflict, "conflict detection catches duplicate hotkey and service")

    -- 8c. clear_composition capability works when declared
    local cleared = false
    ctx.clear = function(self) cleared = true; self.input = "" end
    ctx.input = "abc"
    write_file(p_cap .. "manifest.yaml", "id: plugin_cap_clear\ntype: hook\ncapabilities: clear_composition\n")
    write_file(p_cap .. "hook.lua", [[
        return {
            on_key = function(key, c)
                if key.keycode == 0xffc5 then
                    nova.clear_composition(c)
                    return true
                end
            end,
        }
    ]])
    ctx:set_property("nova_hooks", p_cap)
    ctx:set_property("nova_plugins_gen", "22")
    check(hooks.processor.func({ keycode = 0xffc5 }, env) == 1 and cleared and ctx.input == "", "clear_composition works with capability")

    -- 8d. Candidate proxy blocks in-place mutation of cands[1].text (both returning cands and returning nil)
    local p_mut1 = tmp_root .. "/plugin_mut_ret/"
    local p_mut2 = tmp_root .. "/plugin_mut_nil/"
    mkdir(p_mut1); mkdir(p_mut2)
    write_file(p_mut1 .. "manifest.yaml", "id: plugin_mut_ret\ntype: hook\n")
    write_file(p_mut1 .. "hook.lua", [[
        return {
            on_filter = function(cands, c)
                cands[1].text = "MUTATED_RET"
                return cands
            end,
        }
    ]])
    write_file(p_mut2 .. "manifest.yaml", "id: plugin_mut_nil\ntype: hook\n")
    write_file(p_mut2 .. "hook.lua", [[
        return {
            on_filter = function(cands, c)
                cands[1].text = "MUTATED_NIL"
                return nil
            end,
        }
    ]])
    ctx.input = "nihao"
    ctx:set_property("nova_tree", "0a0\t0\t5\tnihao\t你好\31")
    ctx:set_property("nova_hooks", p_mut1 .. "\n" .. p_mut2)
    ctx:set_property("nova_plugins_gen", "23")
    local orig_cand = Candidate("sentence", 0, 5, "你好")
    local mut_out = {}
    yield = function(c) mut_out[#mut_out + 1] = c end
    hooks.filter.func(stream({ orig_cand }), env)
    check(#mut_out == 1 and mut_out[1].text == "你好" and orig_cand.text == "你好", "candidate proxy blocks in-place text mutation (ret & nil)")

    -- 8f. Block-list hook_point filtering & api_version > 2 rejection
    local p_hp = tmp_root .. "/plugin_hp_block/"
    local p_av = tmp_root .. "/plugin_av_future/"
    mkdir(p_hp); mkdir(p_av)
    write_file(p_hp .. "manifest.yaml", "id: plugin_hp_block\ntype: hook\nhook_point:\n  - translate\n")
    write_file(p_hp .. "hook.lua", [[
        return {
            on_key = function() return true end,
            on_translate = function() return { { text = "FROM_TRANSLATE_ONLY" } } end,
        }
    ]])
    write_file(p_av .. "manifest.yaml", "id: plugin_av_future\ntype: hook\napi_version: 3\n")
    write_file(p_av .. "hook.lua", [[
        return {
            on_translate = function() return { { text = "SHOULD_NOT_LOAD" } } end,
        }
    ]])
    ctx:set_property("nova_hooks", p_hp .. "\n" .. p_av)
    ctx:set_property("nova_plugins_gen", "25")
    check(hooks.processor.func({ keycode = 0x61 }, env) == 2, "block-list hook_point skips unlisted on_key")
    local hp_out = {}
    yield = function(c) hp_out[#hp_out + 1] = c end
    hooks.translator.func("x", { _start = 0, _end = 1 }, env)
    check(#hp_out == 1 and hp_out[1].text == "FROM_TRANSLATE_ONLY", "block-list hook_point runs listed translate & api_version 3 rejected")
end

-- 9. P0-1.1: Host API calls must NOT reset instruction budget + host call cap (256)
do
    local function test_host_loop(name, body)
        local d = tmp_root .. "/" .. name .. "/"
        mkdir(d)
        write_file(d .. "manifest.yaml", "id: " .. name .. "\ntype: hook\n")
        write_file(d .. "hook.lua", "return { on_translate = function(input, seg, c)\n" .. body .. "\nend }\n")
        errors = {}
        ctx:set_property("nova_hooks", d)
        ctx:set_property("nova_plugins_gen", "loop_" .. name)
        yield = function() end
        hooks.translator.func("x", { _start = 0, _end = 1 }, env)
        local p = hooks._plugins()[1]
        check(p and p.disabled == true, name .. " must be circuit-broken and disabled")
        check(#errors >= 1, name .. " must log error when disabled")
    end

    test_host_loop("loop_lookup", 'for i = 1, 20000 do nova.lookup("ni") end')
    test_host_loop("loop_layout", 'for i = 1, 20000 do nova.layout(c) end')
    test_host_loop("loop_sp_keys", 'for i = 1, 20000 do nova.sp_keys("zrm") end')
    test_host_loop("host_call_cap_300", 'for i = 1, 300 do nova.layout(c) end')
end

-- 10. P0-1.2: Same-text replacement object rejected; capability rewrite updates orig_top for subsequent plugins
do
    local p_spoof = tmp_root .. "/plugin_spoof_top/"
    local p_cap_rw = tmp_root .. "/plugin_cap_rw/"
    local p_append = tmp_root .. "/plugin_append_after/"
    mkdir(p_spoof); mkdir(p_cap_rw); mkdir(p_append)

    write_file(p_spoof .. "manifest.yaml", "id: plugin_spoof_top\ntype: hook\n")
    write_file(p_spoof .. "hook.lua", [[
        return {
            on_filter = function(cands, c)
                return { { text = cands[1].text, comment = "spoofed", type = "evil" } }
            end,
        }
    ]])
    ctx.input = "nihao"
    ctx:set_property("nova_tree", "0a0\t0\t5\tnihao\t你好\31")
    ctx:set_property("nova_hooks", p_spoof)
    ctx:set_property("nova_plugins_gen", "p0_12_spoof")
    local orig = Candidate("sentence", 0, 5, "你好", "orig-comment")
    local out_spoof = {}
    yield = function(c) out_spoof[#out_spoof + 1] = c end
    hooks.filter.func(stream({ orig }), env)
    check(#out_spoof == 1 and rawequal(out_spoof[1], orig) and out_spoof[1].comment == "orig-comment",
          "same-text replacement object must be blocked (rawequal preserved)")

    -- Capability plugin rewrites empty-tree top, then normal plugin appends candidate
    write_file(p_cap_rw .. "manifest.yaml", "id: plugin_cap_rw\ntype: hook\npriority: 20\ncapabilities: override_empty_tree\n")
    write_file(p_cap_rw .. "hook.lua", [[
        return {
            on_filter = function(cands, c)
                return { { text = "了", start = 0, _end = 1 }, cands[1] }
            end,
        }
    ]])
    write_file(p_append .. "manifest.yaml", "id: plugin_append_after\ntype: hook\npriority: 10\n")
    write_file(p_append .. "hook.lua", [[
        return {
            on_filter = function(cands, c)
                local out = {}
                for i = 1, #cands do out[i] = cands[i] end
                out[#out + 1] = { text = "附加", start = 0, _end = 1 }
                return out
            end,
        }
    ]])
    ctx.input = "l"
    ctx:set_property("nova_tree", "\n")
    ctx:set_property("nova_hooks", p_cap_rw .. "\n" .. p_append)
    ctx:set_property("nova_plugins_gen", "p0_12_chain")
    local out_chain = {}
    yield = function(c) out_chain[#out_chain + 1] = c end
    hooks.filter.func(stream({ Candidate("abc", 0, 1, "l") }), env)
    check(#out_chain == 3 and out_chain[1].text == "了" and out_chain[3].text == "附加",
          "subsequent normal plugin append works after capability plugin rewrites empty-tree top")
end

-- 11. Sandbox string.rep memory cap (65536 bytes)
do
    local function test_rep_blocked(name, expr)
        local d = tmp_root .. "/" .. name .. "/"
        mkdir(d)
        write_file(d .. "manifest.yaml", "id: " .. name .. "\ntype: hook\n")
        write_file(d .. "hook.lua", "return { on_translate = function() return { { text = " .. expr .. " } } end }\n")
        errors = {}
        ctx:set_property("nova_hooks", d)
        ctx:set_property("nova_plugins_gen", "rep_" .. name)
        local out = {}
        yield = function(c) out[#out + 1] = c end
        hooks.translator.func("x", { _start = 0, _end = 1 }, env)
        local p = hooks._plugins()[1]
        check(p and p.disabled == true, name .. " must raise error and disable hook")
        check(#out == 0, name .. " must not yield oversized candidate")
        check(#errors >= 1 and errors[1]:find("output limit exceeded", 1, true) ~= nil,
            name .. " must log output limit exceeded (got: " .. tostring(errors[1]) .. ")")
    end

    test_rep_blocked("rep_100k", 'string.rep("a", 100000)')
    test_rep_blocked("rep_chained", 'string.rep("a", 2^28):rep(8)')
    test_rep_blocked("rep_method_100k", '("a"):rep(100000)')

    -- Small string.rep still works normally inside sandbox
    local p_ok = tmp_root .. "/rep_small/"
    mkdir(p_ok)
    write_file(p_ok .. "manifest.yaml", "id: rep_small\ntype: hook\n")
    write_file(p_ok .. "hook.lua", 'return { on_translate = function() return { { text = string.rep("a", 16) } } end }\n')
    errors = {}
    ctx:set_property("nova_hooks", p_ok)
    ctx:set_property("nova_plugins_gen", "rep_small")
    local out_ok = {}
    yield = function(c) out_ok[#out_ok + 1] = c end
    hooks.translator.func("x", { _start = 0, _end = 1 }, env)
    check(#out_ok == 1 and out_ok[1].text == string.rep("a", 16) and #errors == 0, "small string.rep works in sandbox")
end

-- 12. Sandbox pcall/xpcall cannot swallow LUA_ERRMEM ("not enough memory")
do
    local function test_mem_err_unswallowable(name, wrapper)
        local d = tmp_root .. "/" .. name .. "/"
        mkdir(d)
        write_file(d .. "manifest.yaml", "id: " .. name .. "\ntype: hook\n")
        write_file(d .. "hook.lua", string.format([[
            return {
                on_translate = function()
                    %s(function() error("not enough memory") end%s)
                    return { { text = "SURVIVED" } }
                end
            }
        ]], wrapper, wrapper == "xpcall" and ", function(e) return e end" or ""))
        errors = {}
        ctx:set_property("nova_hooks", d)
        ctx:set_property("nova_plugins_gen", "mem_" .. name)
        local out = {}
        yield = function(c) out[#out + 1] = c end
        hooks.translator.func("x", { _start = 0, _end = 1 }, env)
        local p = hooks._plugins()[1]
        check(p and p.disabled == true, name .. " must force circuit-break and disable hook")
        check(#out == 0, name .. " must not yield candidate after OOM")
        check(#errors >= 1 and errors[1]:find("memory limit exceeded", 1, true) ~= nil,
            name .. " must log memory limit exceeded (got: " .. tostring(errors[1]) .. ")")
    end

    test_mem_err_unswallowable("mem_pcall", "pcall")
    test_mem_err_unswallowable("mem_xpcall", "xpcall")
end

-- 10. 沙盒强制：add_alts 清洗控制字符 / 拒绝辅助码与 x、t 块；services 只传纯数据
do
    local d = tmp_root .. "/plugin_guard/"
    mkdir(d)
    mkdir(tmp_root .. "/user_data/plugin_data")
    write_file(d .. "manifest.yaml", "id: plugin_guard\ntype: hook\nname: G\nversion: 1.0.0\nauthor: T\nlicense: MIT\nfiles:\n  hook.lua: 00\n")
    write_file(d .. "hook.lua", [[
        return {
            on_filter = function(cands, c)
                local r1 = nova.tree.add_alts(c, 1, { { text = "伪\t9\t9\tx\t造\n0a0", code = "ab\31cd" } })
                local r2 = nova.tree.add_alts(c, 1, { { text = "越界", to = 999 } })
                local fn_ok = nova.services.register("svc_fn", function() return 1 end)
                local tbl = { a = { "x" } }
                local tbl_ok = nova.services.register("svc_tbl", tbl)
                tbl.a[1] = "mutated"
                local got = nova.services.get("svc_tbl")[1]
                local ct = nova.commit_text("不该上屏")
                nova.storage.set("r", tostring(r1) .. "," .. tostring(r2) .. "," .. tostring(fn_ok) .. "," ..
                    tostring(tbl_ok) .. "," .. tostring(got and got.value.a[1]) .. "," .. tostring(ct))
                return nil
            end,
        }
    ]])
    ctx:set_property("nova_user_lua_dir", tmp_root .. "/user_data/")
    ctx:set_property("nova_hooks", d)
    ctx:set_property("nova_plugins_gen", "guard_1")
    ctx.input = "nihz"
    ctx:set_property("nova_tree", "0a0\t0\t4\tnihz\t你号\31")
    yield = function() end
    hooks.filter.func(stream({ Candidate("sentence", 0, 4, "你号") }), env)
    local tree = ctx:get_property("nova_tree") or ""
    check(select(2, tree:gsub("\n", "")) == 0, "add_alts cannot forge extra tree lines")
    check(tree:find("伪9 9x造0a0", 1, true) == nil and tree:find("伪99x造0a0\031\0314\0310\031abcd", 1, true) ~= nil,
        "add_alts strips control chars from text and code (tree=" .. tree:gsub("[%c]", "|") .. ")")
    check(tree:find("越界", 1, true) == nil, "add_alts rejects out-of-range to")
    local f = assert(io.open(tmp_root .. "/user_data/plugin_data/plugin_guard.tsv", "rb"))
    local data = f:read("a"); f:close()
    check(data:find("r\ttrue,false,false,true,x,false", 1, true) ~= nil,
        "services reject functions, deep-copy data; commit_text refused in on_filter (got " .. data .. ")")

    -- 辅助码（大写）输入：add_alts 一律拒绝
    ctx.input = "nihzA"
    ctx:set_property("nova_tree", "0a0\t0\t5\tnihzA\t你号\31")
    ctx:set_property("nova_plugins_gen", "guard_2")
    hooks.filter.func(stream({ Candidate("sentence", 0, 5, "你号") }), env)
    check((ctx:get_property("nova_tree") or ""):find("伪", 1, true) == nil, "add_alts refused while aux code typed")

    -- 全拼简拼占位符 V 不算辅助码：add_alts 照常工作
    ctx.input = "niVhk"
    ctx:set_property("nova_tree", "0a0\t0\t5\tniVhk\t你号\31")
    ctx:set_property("nova_plugins_gen", "guard_v")
    hooks.filter.func(stream({ Candidate("sentence", 0, 5, "你号") }), env)
    check((ctx:get_property("nova_tree") or ""):find("伪", 1, true) ~= nil, "add_alts allowed with quanpin V placeholder")

    -- 词块树含 x / t 标记：add_alts 一律拒绝
    for _, fl in ipairs({ "0xa0", "0ta0" }) do
        ctx.input = "nihzwo"
        ctx:set_property("nova_tree", "0a0\t0\t4\tnihz\t你号\31\n" .. fl .. "\t4\t6\two\t我\31")
        ctx:set_property("nova_plugins_gen", "guard_" .. fl)
        hooks.filter.func(stream({ Candidate("sentence", 0, 6, "你号我") }), env)
        check((ctx:get_property("nova_tree") or ""):find("伪", 1, true) == nil, "add_alts refused when tree has " .. fl)
    end

    -- UTF-8 locale 下（macOS C.UTF-8 / en_US.UTF-8 的 iscntrl 含 0x80..0x9F）：
    -- add_alts 清理 ASCII 控制字符时不得破坏含 0x80..0x9F 续字节的汉字（写/会/回/星鱼）。
    local prev_ctype = os.setlocale(nil, "ctype")
    local utf8_loc = os.setlocale("C.UTF-8", "ctype") or os.setlocale("en_US.UTF-8", "ctype")
    local p_utf8 = tmp_root .. "/user_data/plugins/utf8_clean"
    mkdir(p_utf8)
    write_file(p_utf8 .. "/manifest.yaml", "id: utf8_clean\ntype: hook\nname: utf8_clean\nversion: 1.0.0\n")
    write_file(p_utf8 .. "/hook.lua", [[
return {
    on_filter = function(cands, ctx)
        nova.tree.add_alts(ctx, 1, {
            { text = "写\t会\n回\031星鱼\127", from = 0, to = 4 },
        })
        return nil
    end,
}
]])
    ctx.input = "xxhv"
    ctx:set_property("nova_tree", "0a0\t0\t4\txxhv\t谢惠\31")
    ctx:set_property("nova_hooks", p_utf8 .. "/\n")
    ctx:set_property("nova_plugins_gen", "utf8_clean_1")
    hooks.filter.func(stream({ Candidate("sentence", 0, 4, "谢惠") }), env)
    local utf8_tree = ctx:get_property("nova_tree") or ""
    if prev_ctype then os.setlocale(prev_ctype, "ctype") end
    check(utf8_tree:find("\t写会回星鱼\031\0314\0310", 1, true) ~= nil,
        "add_alts preserves UTF-8 bytes 0x80..0x9F under UTF-8 locale (" .. tostring(utf8_loc) .. ")")
end

hooks.processor.fini(env)
os.execute('rm -rf "' .. tmp_root .. '"')

print("PASS " .. passed .. " nova_hooks checks")
