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

-- 7. Official built-in plugins smoke test: game-banter & shuangpin-pro
do
    rime_api = {
        get_user_data_dir = function() return tmp_root .. "/user_data" end,
        get_shared_data_dir = function() return "nova-schema" end,
    }
    ctx.get_option = function(_, opt) return opt == "zrm" end
    local committed = {}
    env.engine.commit_text = function(_, t) committed[#committed + 1] = t end

    -- game-banter: F8 direct commit + odx candidate list
    ctx.input = ""
    ctx:set_property("nova_hooks", "plugins/game-banter/")
    ctx:set_property("nova_plugins_gen", "9")
    check(hooks.processor.func({ keycode = 0xffc5 }, env) == 1, "game-banter F8 accepted")
    check(#committed == 1 and #committed[1] > 6, "game-banter F8 committed witty banter")

    local gb_out = {}
    yield = function(c) gb_out[#gb_out + 1] = c end
    hooks.translator.func("odx", { _start = 0, _end = 3 }, env)
    check(#gb_out == 6, "game-banter odx yields 6 candidates")

    -- shuangpin-pro: abbreviation + pause gating + 0s immediate mode
    write_file(tmp_root .. "/user_data/plugin_settings/shuangpin-pro.tsv", "idle_delay\t0.0\n")
    ctx.input = "llm"
    ctx:set_property("nova_qp_raw", "llm")
    ctx:set_property("nova_tree", "0a0\t0\t3\tllm\t老流氓\31")
    ctx:set_property("nova_hooks", "plugins/shuangpin-pro/")
    ctx:set_property("nova_plugins_gen", "10")
    yield = function() end
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    local sp_tree = ctx:get_property("nova_tree") or ""
    check(sp_tree:find("LLM", 1, true) ~= nil, "shuangpin-pro injected LLM abbreviation into tree")

    -- Remember custom casing on commit ("LlmCustom")
    ctx:fire_commit("LlmCustom")
    ctx:set_property("nova_tree", "0a0\t0\t3\tllm\t老流氓\31")
    hooks.filter.func(stream({ Candidate("sentence", 0, 3, "老流氓") }), env)
    local sp_tree2 = ctx:get_property("nova_tree") or ""
    check(sp_tree2:find("LlmCustom", 1, true) ~= nil, "shuangpin-pro remembered custom abbreviation from commit")
end

hooks.processor.fini(env)
os.execute('rm -rf "' .. tmp_root .. '"')

print("PASS " .. passed .. " nova_hooks checks")
