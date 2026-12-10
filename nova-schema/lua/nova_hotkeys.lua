-- nova_hotkeys -- 输入中改错用的按键，在设置面板里换。
-- 四个动作，每个从一小组预设里选一种：
--   letter   光标逐个字母移动        plain（←/→，默认）、alt（Option/Alt+←/→）、ctrl（Ctrl+←/→）、shift（Shift+←/→）
--   syllable 光标按音节跳            plain、alt、ctrl、shift；默认 alt 和 ctrl 都认（Mac 用 Option，Windows 用 Ctrl）
--   focus    换焦点词块（往后/往前） tab（Tab/Shift+Tab，默认）、shift、alt、ctrl、plain
--   resize   伸缩焦点块（让出/并进） brackets（[ ]，默认）、comma（, .）、shift
-- 前端（Mac NovaSettings.swift、Windows NovaOptions.h）把选中的预设设成 Rime 选项 kb_<动作>_<预设>，
-- 同一动作的其余预设设成假；一个都没设时用默认。两个动作不会选到同一组键，前端负责；万一撞了，按上面的顺序先到先得。
-- nova_quanpin（全拼、别家双拼的拼音光标）和 nova_tree_keys 都用这里判断按的是哪个动作。

local LEFT, RIGHT = 0xff51, 0xff53
local UP, DOWN = 0xff52, 0xff54
local HOME, PAGE_UP, PAGE_DOWN, END = 0xff50, 0xff55, 0xff56, 0xff57
local TAB, ISO_LEFT_TAB = 0xff09, 0xfe20
local RETURN, BACKSPACE, DELETE, ESCAPE, SPACE = 0xff0d, 0xff08, 0xffff, 0xff1b, 0x20
local COMMA, PERIOD, BRACKET_LEFT, BRACKET_RIGHT = 0x2c, 0x2e, 0x5b, 0x5d

local ORDER = { "letter", "syllable", "focus", "resize" }
local PRESETS = {
    letter = { "plain", "alt", "ctrl", "shift" },
    syllable = { "plain", "alt", "ctrl", "shift" },
    focus = { "tab", "shift", "alt", "ctrl", "plain" },
    resize = { "brackets", "comma", "shift" },
}
local PRESET_SET = {}
for name, list in pairs(PRESETS) do
    local set = {}
    for _, p in ipairs(list) do set[p] = true end
    PRESET_SET[name] = set
end

local BINDING_ACTIONS = {
    letter = true,
    syllable = true,
    focus = true,
    resize = true,
    toggle_ascii = true,
    toggle_punct = true,
    toggle_full_shape = true,
    page = true,
    select_char = true,
    commit = true,
    select_num = true,
    delete_word = true,
    home = true,
    ["end"] = true,
    cycle_alt = true,
    -- 编辑动作（给 emacs 键位这类插件绑，见 nova_tree_keys 的 edit_action）：
    -- 删光标前/后一个字母、清空输入、删到末尾、交换光标两侧的字母、删光标前/后的一个词块。
    backspace = true,
    delete_char = true,
    cancel = true,
    kill_line = true,
    transpose = true,
    kill_block = true,
}

local DIRECTIONAL_ACTIONS = {
    letter = true,
    syllable = true,
    focus = true,
    resize = true,
    page = true,
    select_char = true,
    cycle_alt = true,
    kill_block = true,
}

local DEFAULT = {
    letter = { plain = true },
    syllable = { alt = true, ctrl = true },
    focus = { tab = true },
    resize = { brackets = true },
}

local KEY_CODES = {
    left = LEFT, right = RIGHT, up = UP, down = DOWN,
    home = HOME, ["end"] = END,
    page_up = PAGE_UP, pageup = PAGE_UP, pgup = PAGE_UP,
    page_down = PAGE_DOWN, pagedown = PAGE_DOWN, pgdn = PAGE_DOWN,
    tab = TAB, ["return"] = RETURN, enter = RETURN,
    backspace = BACKSPACE, delete = DELETE, del = DELETE,
    escape = ESCAPE, esc = ESCAPE, space = SPACE,
    comma = COMMA, period = PERIOD,
    bracketleft = BRACKET_LEFT, bracket_left = BRACKET_LEFT,
    bracketright = BRACKET_RIGHT, bracket_right = BRACKET_RIGHT,
    semicolon = 0x3b, minus = 0x2d, equal = 0x3d, slash = 0x2f, backslash = 0x5c,
    f1 = 0xffbe, f2 = 0xffbf, f3 = 0xffc0, f4 = 0xffc1,
    f5 = 0xffc2, f6 = 0xffc3, f7 = 0xffc4, f8 = 0xffc5,
    f9 = 0xffc6, f10 = 0xffc7, f11 = 0xffc8, f12 = 0xffc9,
}

local NO_MOD_KEYS = {
    left = true, right = true, up = true, down = true,
    home = true, ["end"] = true,
    page_up = true, pageup = true, pgup = true,
    page_down = true, pagedown = true, pgdn = true,
    delete = true, del = true,
    f1 = true, f2 = true, f3 = true, f4 = true,
    f5 = true, f6 = true, f7 = true, f8 = true,
    f9 = true, f10 = true, f11 = true, f12 = true,
}

local function make_sig(ctrl, alt, shift, code)
    if code == ISO_LEFT_TAB then
        code = TAB
        shift = true
    elseif code >= 0x41 and code <= 0x5a then
        code = code + 0x20
    end
    return (ctrl and "c" or "") .. (alt and "a" or "") .. (shift and "s" or "") .. ":" .. tostring(code)
end

local function key_sig(key)
    return make_sig(key:ctrl() and true or false, key:alt() and true or false, key:shift() and true or false, key.keycode)
end

local function trim(s)
    return (s:gsub("^[ \t]+", ""):gsub("[ \t]+$", ""))
end

local function unquote(s)
    if #s >= 2 then
        local first, last = s:sub(1, 1), s:sub(-1, -1)
        if (first == '"' and last == '"') or (first == "'" and last == "'") then
            return s:sub(2, -2)
        end
    end
    return s
end

local function parse_key_spec(spec)
    spec = trim(spec)
    if spec == "" then return nil, "empty key spec" end
    local ctrl, alt, shift = false, false, false
    local parts = {}
    if spec == "+" then
        parts[1] = "+"
    else
        local start = 1
        while true do
            local pos = spec:find("+", start, true)
            if not pos then
                parts[#parts + 1] = spec:sub(start)
                break
            end
            parts[#parts + 1] = spec:sub(start, pos - 1)
            start = pos + 1
        end
    end
    if #parts == 0 then return nil, "empty key spec" end
    for i = 1, #parts - 1 do
        local mod = trim(parts[i]):lower()
        if mod == "ctrl" or mod == "control" then
            ctrl = true
        elseif mod == "alt" or mod == "option" or mod == "opt" or mod == "meta" then
            alt = true
        elseif mod == "shift" then
            shift = true
        else
            return nil, "unknown modifier '" .. mod .. "'"
        end
    end
    local key_part = trim(parts[#parts])
    if key_part == "" then return nil, "missing key name" end
    local lower = key_part:lower()
    local code = KEY_CODES[lower]
    if not code and lower == "iso_left_tab" then
        code = ISO_LEFT_TAB
    end
    if not code and #key_part == 1 then
        local b = string.byte(key_part)
        if b >= 0x21 and b <= 0x7e then code = b end
    end
    if not code then return nil, "unparseable key '" .. key_part .. "'" end
    if not NO_MOD_KEYS[lower] and not (ctrl or alt) then
        return nil, "key '" .. spec .. "' requires ctrl or alt modifier"
    end
    return make_sig(ctrl, alt, shift, code), nil
end

local loaded_stamp = nil
local plugin_presets = {}
local plugin_bindings = {}
local plugin_preset_owners = {}
local plugin_binding_owners = {}
local conflicts = {}
-- 键位插件 keys.yaml 里写了 pending_punctuation: true 时打开标点暂存（nova_pending_punctuation.lua）。
local pending_punctuation = false
-- 写了 sp_mixed: true 时打开双拼简拼混输（nova_quanpin.lua 的滑动切分与纯简拼）。
local sp_mixed = false
-- 写了 sp_single_letter: true 时，双拼只打一个字母也显示候选（nova_sentences.lua）。
local sp_single_letter = false

local function plugin_id_from_dir(dir)
    local trimmed = dir:gsub("[/\\]+$", "")
    return trimmed:match("([^/\\]+)$") or trimmed
end

local function parse_action_spec(val)
    local colon = val:find(":", 1, true)
    local act, step_str
    if colon then
        act = val:sub(1, colon - 1)
        step_str = val:sub(colon + 1)
    else
        act = val
    end
    if not BINDING_ACTIONS[act] then
        return nil, nil, "unknown action '" .. act .. "'"
    end
    if act == "select_num" then
        if step_str and step_str:match("^[1-9]$") then
            return act, tonumber(step_str), nil
        end
        return nil, nil, "invalid step for '" .. act .. "'"
    elseif DIRECTIONAL_ACTIONS[act] then
        if not step_str then
            return act, 1, nil
        elseif step_str == "1" or step_str == "-1" then
            return act, tonumber(step_str), nil
        end
        return nil, nil, "invalid step for '" .. act .. "'"
    else
        if not step_str then
            return act, 1, nil
        end
        return nil, nil, "action '" .. act .. "' takes no step"
    end
end

local function load_keys_yaml(path, owner_id)
    local f = io.open(path, "rb")
    if not f then return end
    local content = f:read("*a")
    f:close()
    if not content then return end
    content = content:gsub("^\xEF\xBB\xBF", "")
    local in_bindings = false
    local line_no = 0
    for raw_line in content:gmatch("[^\n]+") do
        line_no = line_no + 1
        local line = raw_line:gsub("\r$", "")
        if not line:match("^[ \t]*$") and not line:match("^[ \t]*#") then
            line = line:gsub("[ \t]+#.*$", "")
            local indent, rest = line:match("^([ \t]*)(.*)$")
            if indent:find("\t", 1, true) then
                if log and log.warning then
                    log.warning(string.format("nova_hotkeys: ignoring tab-indented line %d in '%s'", line_no, owner_id))
                end
            else
                local k, v = rest:match("^([^:]+):(.*)$")
                if k then
                    k = unquote(trim(k))
                    local v_raw = trim(v)
                    v = unquote(v_raw)
                    if #indent == 0 then
                        if k == "bindings" and v_raw == "" then
                            in_bindings = true
                        else
                            in_bindings = false
                            if k == "pending_punctuation" and v == "true" then
                                pending_punctuation = true
                            end
                            if k == "sp_mixed" and v == "true" then
                                sp_mixed = true
                            end
                            if k == "sp_single_letter" and v == "true" then
                                sp_single_letter = true
                            end
                            if PRESET_SET[k] and PRESET_SET[k][v] then
                                if plugin_preset_owners[k] and plugin_preset_owners[k] ~= owner_id then
                                    conflicts[#conflicts + 1] = {
                                        kind = "preset",
                                        key = k,
                                        prev = plugin_preset_owners[k],
                                        curr = owner_id,
                                    }
                                    if log and log.warning then
                                        log.warning(string.format("nova_hotkeys: preset conflict on '%s' between '%s' and '%s'", k, plugin_preset_owners[k], owner_id))
                                    end
                                end
                                plugin_presets[k] = v
                                plugin_preset_owners[k] = owner_id
                            end
                        end
                    elseif in_bindings then
                        local sig, err = parse_key_spec(k)
                        local act, step, act_err = parse_action_spec(v)
                        if sig and act then
                            if plugin_binding_owners[sig] and plugin_binding_owners[sig] ~= owner_id then
                                conflicts[#conflicts + 1] = {
                                    kind = "binding",
                                    key = k,
                                    sig = sig,
                                    prev = plugin_binding_owners[sig],
                                    curr = owner_id,
                                }
                                if log and log.warning then
                                    log.warning(string.format("nova_hotkeys: keybinding conflict on '%s' between '%s' and '%s'", k, plugin_binding_owners[sig], owner_id))
                                end
                            end
                            plugin_bindings[sig] = {
                                action = act,
                                step = step,
                            }
                            plugin_binding_owners[sig] = owner_id
                        elseif log and log.warning then
                            local reason = err or act_err
                            log.warning(string.format("nova_hotkeys: ignoring invalid binding '%s: %s' in '%s' (%s)", k, v, owner_id, reason))
                        end
                    end
                end
            end
        end
    end
end

local function sync(ctx)
    local dirs = ctx and ctx:get_property("nova_keymap_dirs") or ""
    local gen = ctx and ctx:get_property("nova_plugins_gen") or ""
    local stamp = gen .. "\n" .. dirs
    if stamp == loaded_stamp then return end
    loaded_stamp = stamp
    plugin_presets = {}
    plugin_bindings = {}
    plugin_preset_owners = {}
    plugin_binding_owners = {}
    conflicts = {}
    pending_punctuation = false
    sp_mixed = false
    sp_single_letter = false
    if dirs == "" then return end
    for dir in dirs:gmatch("[^\r\n]+") do
        if dir ~= "" then
            local path = dir:match("[/\\]$") and dir or (dir .. "/")
            load_keys_yaml(path .. "keys.yaml", plugin_id_from_dir(path))
        end
    end
end

-- 按键属于哪组键（plain shift alt ctrl tab brackets comma），以及方向：往左/往前/让出是 -1。
local function key_class(key)
    local code = key.keycode
    local shift, alt, ctrl = key:shift(), key:alt(), key:ctrl()
    if code == LEFT or code == RIGHT then
        local step = code == LEFT and -1 or 1
        local count = (shift and 1 or 0) + (alt and 1 or 0) + (ctrl and 1 or 0)
        if count == 0 then return "plain", step end
        if count > 1 then return nil end
        return shift and "shift" or alt and "alt" or "ctrl", step
    end
    if code == TAB or code == ISO_LEFT_TAB then
        if alt or ctrl then return nil end
        return "tab", (shift or code == ISO_LEFT_TAB) and -1 or 1
    end
    if shift or alt or ctrl then return nil end
    if code == BRACKET_LEFT or code == BRACKET_RIGHT then return "brackets", code == BRACKET_LEFT and -1 or 1 end
    if code == COMMA or code == PERIOD then return "comma", code == COMMA and -1 or 1 end
    return nil
end

local function assigned(ctx, action, class)
    local any = false
    for _, preset in ipairs(PRESETS[action]) do
        if ctx and ctx:get_option("kb_" .. action .. "_" .. preset) then
            if preset == class then return true end
            any = true
        end
    end
    return not any and DEFAULT[action][class] == true
end

-- 返回 动作, 方向, 键组。键组是上面几组之一、但没分给任何动作时，动作为 nil。
local function action(key, ctx)
    sync(ctx)
    local binding = plugin_bindings[key_sig(key)]
    local class, step = key_class(key)
    if binding then
        return binding.action, binding.step, class or "custom"
    end
    if not class then return nil end
    for _, name in ipairs(ORDER) do
        if plugin_presets[name] == class then return name, step, class end
    end
    for _, name in ipairs(ORDER) do
        if not plugin_presets[name] and assigned(ctx, name, class) then
            return name, step, class
        end
    end
    return nil, step, class
end

local function punctuation_pending(ctx)
    sync(ctx)
    return pending_punctuation
end

local function mixed_shuangpin(ctx)
    sync(ctx)
    return sp_mixed
end

local function single_letter(ctx)
    sync(ctx)
    return sp_single_letter
end

return {
    action = action,
    pending_punctuation = punctuation_pending,
    sp_mixed = mixed_shuangpin,
    sp_single_letter = single_letter,
    _conflicts = function() return conflicts end,
}
