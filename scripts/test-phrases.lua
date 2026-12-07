-- Run from nova-macos: lua scripts/test-phrases.lua (Lua 5.3+).
package.path = "nova-schema/lua/?.lua;" .. package.path

local tmp_root = os.tmpname()
os.remove(tmp_root)
local user_dir = tmp_root .. "/user"
local p1_dir = tmp_root .. "/p1/"
local p2_dir = tmp_root .. "/p2/"
assert(os.execute(string.format('mkdir -p "%s" "%s" "%s"', user_dir, p1_dir, p2_dir)))

local function write_file(path, content)
    local f = assert(io.open(path, "w"))
    f:write(content)
    f:close()
end

rime_api = {
    get_user_data_dir = function() return user_dir end,
    get_shared_data_dir = function() return "nova-schema" end,
}
log = { error = error }
Candidate = function(kind, a, b, text, comment)
    return { type = kind, start = a, _end = b, text = text, comment = comment }
end

write_file(user_dir .. "/nova_phrases.txt", table.concat({
    "# user phrases",
    "用户首选\tabc",
    "重复词\tabc",
    "仅用户\tuonly",
}, "\n") .. "\n")

write_file(p1_dir .. "phrases.tsv", table.concat({
    "# plugin 1",
    "重复词\tabc\t100",
    "插件一词\tabc",
    "仅插件一\tpone",
}, "\n") .. "\n")

write_file(p2_dir .. "phrases.tsv", table.concat({
    "# plugin 2",
    "插件一词\tabc",
    "插件二词\tabc",
    "仅插件二\tptwo",
}, "\n") .. "\n")

local phrases = require("nova_phrases")

local context = { options = { english = false }, properties = {} }
function context:get_option(k) return self.options[k] or false end
function context:get_property(k) return self.properties[k] end
function context:set_property(k, v) self.properties[k] = v end

local env = {
    engine = {
        context = context,
        schema = { config = { get_map = function() return nil end } },
    },
}

local function query(code)
    local seg = { start = 0, _end = #code, has_tag = function(_, tag) return tag == "abc" end }
    local out = {}
    yield = function(c) out[#out + 1] = c.text end
    phrases.func(code, seg, env)
    return out
end

local function assert_list(got, want, label)
    assert(#got == #want, string.format("%s: expected %d items, got %d (%s)",
        label, #want, #got, table.concat(got, ",")))
    for i = 1, #want do
        assert(got[i] == want[i], string.format("%s[%d]: expected %q, got %q", label, i, want[i], got[i]))
    end
end

-- 1. Init with two enabled phrase plugins.
context:set_property("nova_plugins_gen", "1")
context:set_property("nova_phrases_dirs", p1_dir .. "\n" .. p2_dir .. "\n" .. tmp_root .. "/missing/\n")
phrases.init(env)

assert_list(query("abc"), { "用户首选", "重复词", "插件一词", "插件二词" }, "user precedence + dedup")
assert_list(query("uonly"), { "仅用户" }, "user-only phrase")
assert_list(query("pone"), { "仅插件一" }, "plugin 1 phrase")
assert_list(query("ptwo"), { "仅插件二" }, "plugin 2 phrase")

-- 2. Turning plugin 1 off removes its phrases immediately without restart.
context:set_property("nova_plugins_gen", "2")
context:set_property("nova_phrases_dirs", p2_dir .. "\n")
assert_list(query("pone"), {}, "plugin 1 removed immediately")
assert_list(query("ptwo"), { "仅插件二" }, "plugin 2 still active")
assert_list(query("abc"), { "用户首选", "重复词", "插件一词", "插件二词" }, "p2 still has 插件一词 and 插件二词")

-- 3. Turning all plugins off removes all plugin phrases, keeps user phrases.
context:set_property("nova_plugins_gen", "3")
context:set_property("nova_phrases_dirs", "")
assert_list(query("ptwo"), {}, "plugin 2 removed immediately")
assert_list(query("abc"), { "用户首选", "重复词" }, "user phrases preserved")
assert_list(query("uonly"), { "仅用户" }, "user-only preserved")

-- 4. Bumping nova_plugins_gen with updated phrases.tsv reloads immediately.
write_file(p1_dir .. "phrases.tsv", "热更新词\thot\n日期 {{date}} {{weekday}}\tdyn\n")
context:set_property("nova_plugins_gen", "4")
context:set_property("nova_phrases_dirs", p1_dir .. "\n")
assert_list(query("hot"), { "热更新词" }, "hot reload on gen bump")
assert_list(query("pone"), {}, "old p1 phrase gone after reload")
local dyn = query("dyn")
assert(#dyn == 1 and dyn[1]:match("^日期 %d%d%d%d%-%d%d%-%d%d 星期"), "dynamic template expanded: " .. tostring(dyn[1]))

-- 5. Punct plugin symbols.yaml: inline list containing '#', block list, rejecting non-'/' keys, and English collision suppression
local punct_dir = tmp_root .. "/punct1/"
assert(os.execute('mkdir -p "' .. punct_dir .. '"'))
write_file(punct_dir .. "symbols.yaml", [[
name: should_be_ignored
'/fh': [ §, #, ※ ] # trailing comment
'/blk':
  - "★"
  - "☆"
'/pen': "✎"
'/k': "👌"
'/open': "x"
'/uu': "y"
]])
context:set_property("nova_punct_dirs", punct_dir .. "\n")
context:set_property("nova_plugins_gen", "5")
assert_list(query("ofh"), { "§", "#", "※" }, "punct inline list preserves '#' symbol")
assert_list(query("oblk"), { "★", "☆" }, "punct block list parsed")
assert_list(query("oname"), {}, "punct ignores non-'/' keys like name:")
assert_list(query("oopen"), {}, "punct ignores /o* category")
assert_list(query("ouu"), {}, "punct ignores /u* category")

-- English words ('open', 'ok') must not be beaten by punct symbols regardless of english option state.
context.options.english = true
assert_list(query("open"), {}, "punct suppresses 'open' when english=true")
assert_list(query("ok"), {}, "punct suppresses 'ok' when english=true")
assert_list(query("ofh"), { "§", "#", "※" }, "punct keeps 'ofh' when english=true")

context.options.english = false
assert_list(query("open"), {}, "punct suppresses 'open' when english=false")
assert_list(query("ok"), {}, "punct suppresses 'ok' when english=false")
assert_list(query("ofh"), { "§", "#", "※" }, "punct keeps 'ofh' when english=false")

-- 6. UTF-8 BOM stripping in symbols.yaml, phrases.tsv, and nova_phrases.txt
local bom = "\xef\xbb\xbf"
local punct_bom_dir = tmp_root .. "/punct_bom/"
assert(os.execute('mkdir -p "' .. punct_bom_dir .. '"'))
write_file(punct_bom_dir .. "symbols.yaml", bom .. "'/bomcat': [ \"①\", \"②\" ]\n'/sec': \"③\"\n")
context:set_property("nova_punct_dirs", punct_bom_dir .. "\n")
context:set_property("nova_plugins_gen", "6")
assert_list(query("obomcat"), { "①", "②" }, "BOM-prefixed symbols.yaml preserves first /... category")
assert_list(query("osec"), { "③" }, "BOM-prefixed symbols.yaml parses subsequent category")

write_file(p1_dir .. "phrases.tsv", bom .. "BOM插件词\tbomp\n")
write_file(user_dir .. "/nova_phrases.txt", bom .. "BOM用户词\tbomu\n")
context:set_property("nova_phrases_reload", "1")
context:set_property("nova_plugins_gen", "7")
assert_list(query("bomp"), { "BOM插件词" }, "BOM-prefixed phrases.tsv preserves first line")
assert_list(query("bomu"), { "BOM用户词" }, "BOM-prefixed nova_phrases.txt preserves first line")

-- 7. Graceful fallback when nova_english fails to load
do
    local orig_loaded_en = package.loaded["nova_english"]
    local orig_loaded_ph = package.loaded["nova_phrases"]
    local orig_preload_en = package.preload["nova_english"]
    package.loaded["nova_english"] = nil
    package.loaded["nova_phrases"] = nil
    package.preload["nova_english"] = function() error("boom") end

    local ok, phrases_no_en = pcall(require, "nova_phrases")
    assert(ok and type(phrases_no_en) == "table", "nova_phrases loads when nova_english fails: " .. tostring(phrases_no_en))
    context:set_property("nova_punct_dirs", punct_dir .. "\n")
    context:set_property("nova_plugins_gen", "8")
    phrases_no_en.init(env)
    local seg = { start = 0, _end = 3, has_tag = function(_, tag) return tag == "abc" end }
    local out = {}
    yield = function(c) out[#out + 1] = c.text end
    phrases_no_en.func("ofh", seg, env)
    assert_list(out, { "§", "#", "※" }, "nova_phrases works for symbols when nova_english missing")

    package.preload["nova_english"] = orig_preload_en
    package.loaded["nova_english"] = orig_loaded_en
    package.loaded["nova_phrases"] = orig_loaded_ph
end

os.execute(string.format('rm -rf "%s"', tmp_root))
print("PASS all phrase plugin tests")
