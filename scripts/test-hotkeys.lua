-- Run from nova-macos/: lua scripts/test-hotkeys.lua (Lua 5.3+).
package.path = "nova-schema/lua/?.lua;" .. package.path

local hotkeys = require("nova_hotkeys")

local LEFT, RIGHT = 0xff51, 0xff53
local TAB, ISO_LEFT_TAB = 0xff09, 0xfe20
local SPACE = 0x20
local MINUS, EQUAL = 0x2d, 0x3d
local BRACKET_LEFT, BRACKET_RIGHT = 0x5b, 0x5d
local COMMA, PERIOD = 0x2c, 0x2e
local SEMICOLON = 0x3b
local PAGE_UP, PAGE_DOWN = 0xff55, 0xff56
local F2 = 0xffbf

local function make_key(code, mods)
    mods = mods or {}
    return {
        keycode = code,
        shift = function() return mods.shift == true end,
        alt = function() return mods.alt == true end,
        ctrl = function() return mods.ctrl == true end,
    }
end

local function make_ctx()
    local ctx = { properties = {}, options = {} }
    function ctx:get_property(k) return self.properties[k] end
    function ctx:set_property(k, v) self.properties[k] = v end
    function ctx:get_option(k) return self.options[k] == true end
    function ctx:set_option(k, v) self.options[k] = v end
    return ctx
end

local passed = 0
local function check(cond, msg)
    assert(cond, msg)
    passed = passed + 1
end

local function check_action(key, ctx, exp_act, exp_step, exp_class, label)
    local act, step, class = hotkeys.action(key, ctx)
    check(act == exp_act, string.format("%s: expected action=%s got=%s", label, tostring(exp_act), tostring(act)))
    check(step == exp_step, string.format("%s: expected step=%s got=%s", label, tostring(exp_step), tostring(step)))
    check(class == exp_class, string.format("%s: expected class=%s got=%s", label, tostring(exp_class), tostring(class)))
end

local tmp_root = os.tmpname()
os.remove(tmp_root)
local p1_dir = tmp_root .. "/keymap1/"
assert(os.execute('mkdir -p "' .. p1_dir .. '"'))

local function write_file(p, content)
    local f = assert(io.open(p, "wb"))
    f:write(content)
    f:close()
end

-- 1. Default behavior when nova_keymap_dirs is empty
do
    local ctx = make_ctx()
    ctx:set_property("nova_keymap_dirs", "")
    ctx:set_property("nova_plugins_gen", "1")

    check_action(make_key(LEFT), ctx, "letter", -1, "plain", "default left")
    check_action(make_key(RIGHT), ctx, "letter", 1, "plain", "default right")
    check_action(make_key(LEFT, { alt = true }), ctx, "syllable", -1, "alt", "default alt+left")
    check_action(make_key(RIGHT, { ctrl = true }), ctx, "syllable", 1, "ctrl", "default ctrl+right")
    check_action(make_key(TAB), ctx, "focus", 1, "tab", "default tab")
    check_action(make_key(TAB, { shift = true }), ctx, "focus", -1, "tab", "default shift+tab")
    check_action(make_key(ISO_LEFT_TAB), ctx, "focus", -1, "tab", "default iso_left_tab")
    check_action(make_key(BRACKET_LEFT), ctx, "resize", -1, "brackets", "default [")
    check_action(make_key(BRACKET_RIGHT), ctx, "resize", 1, "brackets", "default ]")
    check_action(make_key(string.byte("h"), { ctrl = true }), ctx, nil, nil, nil, "default ctrl+h unbound")
end

-- 2. kb_<action>_<preset> options still work when nova_keymap_dirs is empty
do
    local ctx = make_ctx()
    ctx:set_property("nova_keymap_dirs", "")
    ctx:set_property("nova_plugins_gen", "1")
    ctx:set_option("kb_resize_comma", true)

    check_action(make_key(COMMA), ctx, "resize", -1, "comma", "kb_resize_comma ,")
    check_action(make_key(PERIOD), ctx, "resize", 1, "comma", "kb_resize_comma .")
    check_action(make_key(BRACKET_LEFT), ctx, nil, -1, "brackets", "kb_resize_comma disables [")
end

-- 3. Load temp keys.yaml with preset override + custom bindings
do
    write_file(p1_dir .. "keys.yaml", [[
# custom keymap
focus: alt
bindings:
  ctrl+h: focus:-1
  ctrl+l: focus:1
  alt+left: syllable:-1
]])
    local ctx = make_ctx()
    ctx:set_property("nova_keymap_dirs", p1_dir .. "\n")
    ctx:set_property("nova_plugins_gen", "2")

    -- Preset override: focus: alt
    check_action(make_key(RIGHT, { alt = true }), ctx, "focus", 1, "alt", "plugin focus: alt right")
    -- Tab is no longer focus when focus is overridden
    check_action(make_key(TAB), ctx, nil, 1, "tab", "plugin focus override disables tab")
    -- Explicit bindings take precedence over preset overrides
    check_action(make_key(LEFT, { alt = true }), ctx, "syllable", -1, "alt", "explicit binding beats preset")
    -- Custom bindings
    check_action(make_key(string.byte("h"), { ctrl = true }), ctx, "focus", -1, "custom", "custom ctrl+h")
    check_action(make_key(string.byte("l"), { ctrl = true }), ctx, "focus", 1, "custom", "custom ctrl+l")
    -- Unoverridden defaults still work
    check_action(make_key(LEFT), ctx, "letter", -1, "plain", "plugin keeps default letter")
    check_action(make_key(BRACKET_LEFT), ctx, "resize", -1, "brackets", "plugin keeps default resize")

    -- 4. Hot-reload when nova_plugins_gen changes
    write_file(p1_dir .. "keys.yaml", [[
resize: comma
bindings:
  ctrl+j: focus:1
]])
    -- Without bumping gen, cached bindings remain
    check_action(make_key(string.byte("h"), { ctrl = true }), ctx, "focus", -1, "custom", "cached before gen bump")

    -- Bump nova_plugins_gen -> reloads keys.yaml
    ctx:set_property("nova_plugins_gen", "3")
    check_action(make_key(string.byte("h"), { ctrl = true }), ctx, nil, nil, nil, "reloaded removes ctrl+h")
    check_action(make_key(string.byte("j"), { ctrl = true }), ctx, "focus", 1, "custom", "reloaded adds ctrl+j")
    check_action(make_key(COMMA), ctx, "resize", -1, "comma", "reloaded resize: comma")
    check_action(make_key(TAB), ctx, "focus", 1, "tab", "reloaded restores default focus tab")

    -- Clearing nova_keymap_dirs + bumping gen restores all defaults
    ctx:set_property("nova_keymap_dirs", "")
    ctx:set_property("nova_plugins_gen", "4")
    check_action(make_key(string.byte("j"), { ctrl = true }), ctx, nil, nil, nil, "cleared removes ctrl+j")
    check_action(make_key(BRACKET_LEFT), ctx, "resize", -1, "brackets", "cleared restores [")

    -- 5. Mode switching, paging, first/last character commit, and Rule 3.1 modifier/indent enforcement
    write_file(p1_dir .. "keys.yaml", [[
bindings:
  ctrl+space: toggle_ascii
  ctrl+.: toggle_punct
  alt+space: toggle_full_shape
  ctrl+minus: page:-1
  ctrl+equal: page:1
  ctrl+bracketleft: select_char:-1
  ctrl+bracketright: select_char:1
  pgup: page:-1
  pgdn: page:1
  f2: toggle_ascii
  shift+space: toggle_full_shape
  shift+a: commit
  ;: toggle_punct
  minus: page:-1
]] .. "\tctrl+k: commit\n")
    ctx:set_property("nova_keymap_dirs", p1_dir .. "\n")
    ctx:set_property("nova_plugins_gen", "5")

    check_action(make_key(SPACE, { ctrl = true }), ctx, "toggle_ascii", 1, "custom", "binding ctrl+space")
    check_action(make_key(PERIOD, { ctrl = true }), ctx, "toggle_punct", 1, "custom", "binding ctrl+.")
    check_action(make_key(SPACE, { alt = true }), ctx, "toggle_full_shape", 1, "custom", "binding alt+space")
    check_action(make_key(MINUS, { ctrl = true }), ctx, "page", -1, "custom", "binding ctrl+minus page:-1")
    check_action(make_key(EQUAL, { ctrl = true }), ctx, "page", 1, "custom", "binding ctrl+equal page:1")
    check_action(make_key(BRACKET_LEFT, { ctrl = true }), ctx, "select_char", -1, "custom", "binding ctrl+bracketleft select_char:-1")
    check_action(make_key(BRACKET_RIGHT, { ctrl = true }), ctx, "select_char", 1, "custom", "binding ctrl+bracketright select_char:1")
    check_action(make_key(PAGE_UP), ctx, "page", -1, "custom", "binding pgup page:-1")
    check_action(make_key(PAGE_DOWN), ctx, "page", 1, "custom", "binding pgdn page:1")
    check_action(make_key(F2), ctx, "toggle_ascii", 1, "custom", "binding bare f2 toggle_ascii")
    -- Rule 3.1 negative assertions: shift-only, bare printable, and tab-indented bindings must be ignored
    check_action(make_key(SPACE, { shift = true }), ctx, nil, nil, nil, "reject shift+space")
    check_action(make_key(string.byte("a"), { shift = true }), ctx, nil, nil, nil, "reject shift+a")
    check_action(make_key(SEMICOLON), ctx, nil, nil, nil, "reject bare semicolon")
    check_action(make_key(MINUS), ctx, nil, nil, nil, "reject bare minus")
    check_action(make_key(string.byte("k"), { ctrl = true }), ctx, nil, nil, nil, "reject tab-indented ctrl+k")

    -- 6. New 6 binding actions + conflict detection
    write_file(p1_dir .. "keys.yaml", [[
bindings:
  ctrl+m: commit
  alt+1: select_num:1
  ctrl+d: delete_word
  ctrl+a: home
  ctrl+e: end
  ctrl+n: cycle_alt:1
  ctrl+p: cycle_alt:-1
]])
    local p2_dir = tmp_root .. "/p2/"
    assert(os.execute('mkdir -p "' .. p2_dir .. '"'))
    write_file(p2_dir .. "keys.yaml", [[
bindings:
  ctrl+m: commit
]])
    ctx:set_property("nova_keymap_dirs", p1_dir .. "\n" .. p2_dir .. "\n")
    ctx:set_property("nova_plugins_gen", "6")

    check_action(make_key(string.byte("m"), { ctrl = true }), ctx, "commit", 1, "custom", "binding ctrl+m commit")
    check_action(make_key(string.byte("1"), { alt = true }), ctx, "select_num", 1, "custom", "binding alt+1 select_num:1")
    check_action(make_key(string.byte("d"), { ctrl = true }), ctx, "delete_word", 1, "custom", "binding ctrl+d delete_word")
    check_action(make_key(string.byte("a"), { ctrl = true }), ctx, "home", 1, "custom", "binding ctrl+a home")
    check_action(make_key(string.byte("e"), { ctrl = true }), ctx, "end", 1, "custom", "binding ctrl+e end")
    check_action(make_key(string.byte("n"), { ctrl = true }), ctx, "cycle_alt", 1, "custom", "binding ctrl+n cycle_alt:1")
    check_action(make_key(string.byte("p"), { ctrl = true }), ctx, "cycle_alt", -1, "custom", "binding ctrl+p cycle_alt:-1")
    local conflicts = hotkeys._conflicts()
    assert(#conflicts == 1 and conflicts[1].kind == "binding" and conflicts[1].key == "ctrl+m", "detected duplicate binding conflict on ctrl+m")
    passed = passed + 1

    -- 7. UTF-8 BOM-prefixed keys.yaml must not lose first line (bindings: or preset)
    write_file(p1_dir .. "keys.yaml", "\xEF\xBB\xBFbindings:\n  ctrl+h: focus:-1\n")
    write_file(p2_dir .. "keys.yaml", "\xEF\xBB\xBFfocus: alt\nbindings:\n  ctrl+l: focus:1\n")
    ctx:set_property("nova_keymap_dirs", p1_dir .. "\n" .. p2_dir .. "\n")
    ctx:set_property("nova_plugins_gen", "7")

    check_action(make_key(string.byte("h"), { ctrl = true }), ctx, "focus", -1, "custom", "BOM keys.yaml first-line bindings: ctrl+h")
    check_action(make_key(string.byte("l"), { ctrl = true }), ctx, "focus", 1, "custom", "BOM keys.yaml ctrl+l")
    check_action(make_key(RIGHT, { alt = true }), ctx, "focus", 1, "alt", "BOM keys.yaml first-line focus: alt")

    -- 8. Runtime action step validation skips invalid steps and warns
    local warnings = {}
    local prev_log = _G.log
    _G.log = { warning = function(msg) warnings[#warnings + 1] = msg end }
    write_file(p1_dir .. "keys.yaml", [[
bindings:
  alt+1: select_num
  alt+2: select_num:0
  alt+3: select_num:10
  alt+4: select_num:-1
  ctrl+j: page:0
  ctrl+k: page:5
  ctrl+l: page:-2
  ctrl+m: commit:1
  ctrl+u: toggle_ascii:0
  ctrl+y: home:-1
  ctrl+x: fly_to_moon
  ctrl+b: page
  ctrl+z: select_num:2
]])
    ctx:set_property("nova_keymap_dirs", p1_dir .. "\n")
    ctx:set_property("nova_plugins_gen", "8")

    check_action(make_key(string.byte("1"), { alt = true }), ctx, nil, nil, nil, "reject bare select_num")
    _G.log = prev_log
    check_action(make_key(string.byte("2"), { alt = true }), ctx, nil, nil, nil, "reject select_num:0")
    check_action(make_key(string.byte("3"), { alt = true }), ctx, nil, nil, nil, "reject select_num:10")
    check_action(make_key(string.byte("4"), { alt = true }), ctx, nil, nil, nil, "reject select_num:-1")
    check_action(make_key(string.byte("j"), { ctrl = true }), ctx, nil, nil, nil, "reject page:0")
    check_action(make_key(string.byte("k"), { ctrl = true }), ctx, nil, nil, nil, "reject page:5")
    check_action(make_key(string.byte("l"), { ctrl = true }), ctx, nil, nil, nil, "reject page:-2")
    check_action(make_key(string.byte("m"), { ctrl = true }), ctx, nil, nil, nil, "reject commit:1")
    check_action(make_key(string.byte("u"), { ctrl = true }), ctx, nil, nil, nil, "reject toggle_ascii:0")
    check_action(make_key(string.byte("y"), { ctrl = true }), ctx, nil, nil, nil, "reject home:-1")
    check_action(make_key(string.byte("x"), { ctrl = true }), ctx, nil, nil, nil, "reject unknown action")
    check_action(make_key(string.byte("b"), { ctrl = true }), ctx, "page", 1, "custom", "accept bare directional page")
    check_action(make_key(string.byte("z"), { ctrl = true }), ctx, "select_num", 2, "custom", "accept valid select_num:2")
    check(#warnings == 11, string.format("expected 11 warnings for invalid bindings, got %d", #warnings))
end

os.execute('rm -rf "' .. tmp_root .. '"')
print(string.format("PASS %d nova_hotkeys checks", passed))
