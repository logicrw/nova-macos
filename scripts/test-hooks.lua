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

local tmp_root = os.tmpname()
os.remove(tmp_root)
local function mkdir(p)
    assert(os.execute('mkdir -p "' .. p .. '"'))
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

-- 2. Normal on_key, on_translate, on_filter, on_commit + nova.read_file
do
    write_file(p1_dir .. "hook.lua", [[
        local commits = {}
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
                c:set_property("last_commit", text)
            end,
        }
    ]])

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
    check(#fl_out == 2 and fl_out[1].text == "B" and fl_out[2].text == "A", "on_filter reversed candidates")

    ctx:fire_commit("测试上屏")
    check(ctx:get_property("last_commit") == "测试上屏", "on_commit fired")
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
                local n = tonumber(c:get_property("loop_runs") or "0") + 1
                c:set_property("loop_runs", tostring(n))
                while true do end
            end,
        }
    ]])
    ctx:set_property("loop_runs", "0")
    ctx:set_property("nova_hooks", p3_dir)
    ctx:set_property("nova_plugins_gen", "5")

    local tr_out = {}
    yield = function(c) tr_out[#tr_out + 1] = c end
    hooks.translator.func("x", { _start = 0, _end = 1 }, env)
    check(ctx:get_property("loop_runs") == "1", "loop hook ran once before abort")
    check(#errors == 1 and errors[1]:find("instruction limit exceeded", 1, true) ~= nil, "loop timeout logged")

    -- Subsequent call in same gen must NOT run the disabled hook
    hooks.translator.func("x", { _start = 0, _end = 1 }, env)
    check(ctx:get_property("loop_runs") == "1", "disabled hook skipped on subsequent calls")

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
                c:set_property("idle_callback_ran", "yes")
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
    check(ctx:get_property("idle_callback_ran") == "yes", "v2 on_idle invoked")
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
        get_shared_data_dir = function() return "nova-schema" end,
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

hooks.processor.fini(env)
os.execute('rm -rf "' .. tmp_root .. '"')

print("PASS " .. passed .. " nova_hooks checks")
