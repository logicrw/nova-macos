-- Direct behavior tests for all 6 new hotkey actions in nova_tree_keys.lua
-- and all 9 hotkey actions in nova_table.lua.
-- Run from nova-macos/: lua scripts/test-hotkeys-behavior.lua (Lua 5.3+).
package.path = "nova-schema/lua/?.lua;" .. package.path

local errors = {}
log = {
    error = function(msg) errors[#errors + 1] = tostring(msg) end,
    warning = function(_) end,
}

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
local function read_file(p)
    local f = io.open(p, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local shared_dir = tmp_root .. "/shared"
local user_dir = tmp_root .. "/user"
local keymap_dir = tmp_root .. "/keymap/"
local table_dir = tmp_root .. "/table_plugin/"
mkdir(shared_dir)
mkdir(user_dir)
mkdir(keymap_dir)
mkdir(table_dir)

rime_api = {
    get_shared_data_dir = function() return shared_dir end,
    get_user_data_dir = function() return user_dir end,
}

Candidate = function(kind, a, b, text, comment)
    return { type = kind, _start = a, _end = b, text = text, comment = comment or "" }
end

-- Keymap plugin binding all 6 new actions + focus/page/select_char
write_file(keymap_dir .. "keys.yaml", [[
bindings:
  ctrl+m: commit
  alt+1: select_num:1
  alt+2: select_num:2
  ctrl+d: delete_word
  ctrl+a: home
  ctrl+e: end
  ctrl+n: cycle_alt:1
  ctrl+p: cycle_alt:-1
  ctrl+l: focus:1
  ctrl+h: focus:-1
  pgup: page:-1
  pgdn: page:1
  alt+bracketleft: select_char:-1
  alt+bracketright: select_char:1
]])

-- Shape/table fixture plugin
write_file(table_dir .. "manifest.yaml", [[
id: test-wubi
type: table
name: TestWubi
version: 1.0.0
max_code_len: 4
alphabet: abcdefghijklmnopqrstuvwxy
delimiter: ";"
]])

write_file(table_dir .. "table.tsv", table.concat({
    "aaaa\t工",
    "aaaa\t式",
    "aaaa\t恭",
    "bbbb\t了",
    "bbbb\t子",
    "cccc\t中国",
    "cccc\t中心",
}, "\n") .. "\n")

local tree_keys = require("nova_tree_keys")
local nova_table = require("nova_table")

local function make_key(code, mods)
    mods = mods or {}
    return {
        keycode = code,
        release = function() return mods.release == true end,
        super = function() return mods.super == true end,
        shift = function() return mods.shift == true end,
        alt = function() return mods.alt == true end,
        ctrl = function() return mods.ctrl == true end,
    }
end

local function make_env(opts)
    opts = opts or {}
    local committed_texts = {}
    local commit_calls = 0
    local clear_calls = 0
    local refresh_calls = 0
    local selected_indices = {}

    local cands = opts.cands or { { text = "归档按钮", _start = 0, _end = 8 } }
    local seg = {
        _start = 0,
        _end = #(opts.input or ""),
        selected_index = opts.selected_index or 0,
        menu = {
            prepare = function(_, n) return math.min(n, #cands) end,
            get_candidate_at = function(_, i) return cands[i + 1] end,
        },
    }

    local ctx = {
        input = opts.input or "",
        caret_pos = opts.caret_pos or #(opts.input or ""),
        properties = {
            nova_keymap_dirs = keymap_dir .. "\n",
            nova_plugins_gen = opts.gen or "1",
        },
        options = {
            zrm = true,
            ascii_mode = false,
            ascii_punct = false,
            full_shape = false,
        },
        composition = {
            back = function() return seg end,
        },
    }
    function ctx:get_property(k) return self.properties[k] end
    function ctx:set_property(k, v) self.properties[k] = v end
    function ctx:get_option(k) return self.options[k] == true end
    function ctx:set_option(k, v) self.options[k] = v end
    function ctx:is_composing() return self.input ~= "" end
    function ctx:commit()
        commit_calls = commit_calls + 1
        local c = cands[(seg.selected_index or 0) + 1]
        committed_texts[#committed_texts + 1] = c and c.text or self.input
        self.input = ""
        self.caret_pos = 0
    end
    function ctx:clear()
        clear_calls = clear_calls + 1
        self.input = ""
        self.caret_pos = 0
    end
    function ctx:refresh_non_confirmed_composition()
        refresh_calls = refresh_calls + 1
    end
    function ctx:select(i)
        selected_indices[#selected_indices + 1] = i
        local c = cands[i + 1]
        if c then committed_texts[#committed_texts + 1] = c.text end
    end
    function ctx:push_input(s)
        self.input = self.input .. s
        self.caret_pos = #self.input
    end
    function ctx:pop_input(n)
        self.input = self.input:sub(1, #self.input - n)
        self.caret_pos = #self.input
    end
    function ctx:get_selected_candidate()
        return cands[(seg.selected_index or 0) + 1]
    end

    -- 用户词库关掉了（阶段 4a），删词删的是 nova_learned.txt，不再有 Memory 桩。
    local env = {
        enabled = true,
        engine = {
            context = ctx,
            commit_text = function(_, text)
                committed_texts[#committed_texts + 1] = text
            end,
        },
    }
    local state = {
        committed_texts = committed_texts,
        selected_indices = selected_indices,
        commit_calls = function() return commit_calls end,
        clear_calls = function() return clear_calls end,
        refresh_calls = function() return refresh_calls end,
        seg = seg,
    }
    return env, ctx, state
end

local passed = 0
local failed = 0
local first_failure = nil

local function check(cond, msg)
    if cond then
        passed = passed + 1
    else
        failed = failed + 1
        if not first_failure then first_failure = msg end
        io.stderr:write("FAIL: " .. msg .. "\n")
    end
end

local SEP = string.char(31)
local function make_sample_tree(focused_idx)
    local f1 = focused_idx == 1 and "0fa0" or "0oa0"
    local f2 = focused_idx == 2 and "0fa0" or "0a0"
    return table.concat({
        f1 .. "\t0\t4\tgvdh\t归档" .. SEP .. "\t鬼当" .. SEP .. SEP .. "4\t贵党" .. SEP .. SEP .. "4",
        f2 .. "\t4\t8\tannq\t按钮" .. SEP .. "\t暗牛" .. SEP .. SEP .. "8",
    }, "\n")
end

-- ============================================================================
-- PART A: REAL nova_tree_keys.func(key, env) for ALL 6 new hotkey actions
-- ============================================================================

-- A1. commit (ctrl+m): unfocused with tree, focused inside, and empty tree
do
    local env, ctx, st = make_env({ input = "gvdhannq" })
    ctx:set_property("nova_tree", make_sample_tree(nil))
    local rc = tree_keys.func(make_key(string.byte("m"), { ctrl = true }), env)
    check(rc == 1, string.format("tree_keys commit unfocused: expected rc=1 got=%s", tostring(rc)))
    check(st.commit_calls() == 1 and st.committed_texts[1] == "归档按钮",
        string.format("tree_keys commit unfocused: expected commit '归档按钮' got calls=%d text=%s",
            st.commit_calls(), tostring(st.committed_texts[1])))

    -- Focused inside (cursor=4 < #input=8): must NOT insert literal 'm', must clear focus and commit!
    local env2, ctx2, st2 = make_env({ input = "gvdhannq" })
    ctx2:set_property("nova_tree", make_sample_tree(1))
    ctx2:set_property("nova_cursor", "4")
    local rc2 = tree_keys.func(make_key(string.byte("m"), { ctrl = true }), env2)
    check(rc2 == 1, string.format("tree_keys commit focused-inside: expected rc=1 got=%s", tostring(rc2)))
    check(st2.commit_calls() == 1 and st2.committed_texts[1] == "归档按钮",
        string.format("tree_keys commit focused-inside: expected commit '归档按钮' got calls=%d input='%s'",
            st2.commit_calls(), ctx2.input))
    check((ctx2:get_property("nova_cursor") or "") == "",
        string.format("tree_keys commit focused-inside: expected focus cleared got='%s'",
            tostring(ctx2:get_property("nova_cursor"))))

    -- Empty tree: commit still commits via ctx:commit()
    local env3, ctx3, st3 = make_env({ input = "gvdhannq" })
    ctx3:set_property("nova_tree", "")
    local rc3 = tree_keys.func(make_key(string.byte("m"), { ctrl = true }), env3)
    check(rc3 == 1 and st3.commit_calls() == 1,
        string.format("tree_keys commit empty-tree: expected rc=1 commit_calls=1 got rc=%s calls=%d",
            tostring(rc3), st3.commit_calls()))
end

-- A2. select_num:1 (alt+1): overview (unfocused) and focused block
do
    local env, ctx, st = make_env({ input = "gvdhannq" })
    ctx:set_property("nova_tree", make_sample_tree(nil))
    local rc = tree_keys.func(make_key(string.byte("1"), { alt = true }), env)
    check(rc == 1, string.format("tree_keys select_num:1 overview: expected rc=1 got=%s", tostring(rc)))
    local pins = ctx:get_property("nova_pins") or ""
    check(pins:find("0:4:gvdh:h:鬼当", 1, true) ~= nil,
        string.format("tree_keys select_num:1 overview: expected pin '0:4:gvdh:h:鬼当' got='%s'", pins))
    check(st.refresh_calls() == 1, "tree_keys select_num:1 overview: expected refresh")

    local env2, ctx2, st2 = make_env({ input = "gvdhannq" })
    ctx2:set_property("nova_tree", make_sample_tree(2))
    ctx2:set_property("nova_cursor", "8")
    local rc2 = tree_keys.func(make_key(string.byte("1"), { alt = true }), env2)
    check(rc2 == 1, string.format("tree_keys select_num:1 focused: expected rc=1 got=%s", tostring(rc2)))
    local pins2 = ctx2:get_property("nova_pins") or ""
    check(pins2:find("4:8:annq:h:暗牛", 1, true) ~= nil,
        string.format("tree_keys select_num:1 focused: expected pin '4:8:annq:h:暗牛' got='%s'", pins2))
    check(st2.refresh_calls() == 1, "tree_keys select_num:1 focused: expected refresh")
end

-- A3. delete_word (ctrl+d): focused block and unfocused (last block)
-- 阶段 4a：删的是学到的词（用户目录下的 nova_learned.txt），删到了才重新解码。
local LEARNED = user_dir .. "/nova_learned.txt"
local LEARNED_SEED = "gvdh\t归档\t5\t0\nannq\t按钮\t5\t0\n"
do
    write_file(LEARNED, LEARNED_SEED)
    local env, ctx = make_env({ input = "gvdhannq" })
    ctx:set_property("nova_tree", make_sample_tree(1))
    ctx:set_property("nova_cursor", "4")
    local rc = tree_keys.func(make_key(string.byte("d"), { ctrl = true }), env)
    check(rc == 1, string.format("tree_keys delete_word focused: expected rc=1 got=%s", tostring(rc)))
    local left = read_file(LEARNED)
    check(left == "annq\t按钮\t5\t0\n",
        string.format("tree_keys delete_word focused: expected 归档 removed from nova_learned got=%q", tostring(left)))
    check(ctx:get_property("nova_flush") == "1" and ctx:get_property("nova_redecode") == "0:4:gvdhannq",
        string.format("tree_keys delete_word focused: expected redecode 0:4 got='%s'",
            tostring(ctx:get_property("nova_redecode"))))

    -- Unfocused: deletes last block ("按钮")
    write_file(LEARNED, LEARNED_SEED)
    local env2, ctx2 = make_env({ input = "gvdhannq" })
    ctx2:set_property("nova_tree", make_sample_tree(nil))
    local rc2 = tree_keys.func(make_key(string.byte("d"), { ctrl = true }), env2)
    check(rc2 == 1, string.format("tree_keys delete_word unfocused: expected rc=1 got=%s", tostring(rc2)))
    left = read_file(LEARNED)
    check(left == "gvdh\t归档\t5\t0\n",
        string.format("tree_keys delete_word unfocused: expected 按钮 removed from nova_learned got=%q", tostring(left)))
    check(ctx2:get_property("nova_redecode") == "4:8:gvdhannq",
        string.format("tree_keys delete_word unfocused: expected redecode 4:8 got='%s'",
            tostring(ctx2:get_property("nova_redecode"))))

    -- 哪里都没删到（nova_learned 里没有这个词）：不重新解码。
    write_file(LEARNED, "")
    local env3, ctx3 = make_env({ input = "gvdhannq" })
    ctx3:set_property("nova_tree", make_sample_tree(1))
    ctx3:set_property("nova_cursor", "4")
    local rc3 = tree_keys.func(make_key(string.byte("d"), { ctrl = true }), env3)
    check(rc3 == 1 and (ctx3:get_property("nova_redecode") or "") == "" and (ctx3:get_property("nova_flush") or "") == "",
        string.format("tree_keys delete_word nothing learned: expected no redecode got rc=%s redecode='%s'",
            tostring(rc3), tostring(ctx3:get_property("nova_redecode"))))
    os.remove(LEARNED)
end

-- A4. home (ctrl+a) & A5. end (ctrl+e): including round-trip while focused inside!
do
    local env, ctx, st = make_env({ input = "gvdhannq" })
    ctx:set_property("nova_tree", make_sample_tree(nil))
    local rc_h = tree_keys.func(make_key(string.byte("a"), { ctrl = true }), env)
    check(rc_h == 1, string.format("tree_keys home: expected rc=1 got=%s", tostring(rc_h)))
    check(ctx:get_property("nova_cursor") == "0" and ctx.input == "gvdhannq",
        string.format("tree_keys home: expected nova_cursor='0' input='gvdhannq' got cursor='%s' input='%s'",
            tostring(ctx:get_property("nova_cursor")), ctx.input))

    -- Now at cursor=0 (focused & inside), press ctrl+e (end): must NOT insert 'e', must unfocus to #input!
    local rc_e = tree_keys.func(make_key(string.byte("e"), { ctrl = true }), env)
    check(rc_e == 1, string.format("tree_keys end from cursor 0: expected rc=1 got=%s", tostring(rc_e)))
    check(ctx:get_property("nova_cursor") == "" and ctx.input == "gvdhannq",
        string.format("tree_keys end from cursor 0: expected nova_cursor='' input='gvdhannq' got cursor='%s' input='%s'",
            tostring(ctx:get_property("nova_cursor")), ctx.input))
    check(st.refresh_calls() == 2, string.format("tree_keys home+end: expected 2 refreshes got=%d", st.refresh_calls()))

    -- Also test home from focused mid-cursor (cursor=4)
    ctx:set_property("nova_cursor", "4")
    local rc_h2 = tree_keys.func(make_key(string.byte("a"), { ctrl = true }), env)
    check(rc_h2 == 1 and ctx:get_property("nova_cursor") == "0" and ctx.input == "gvdhannq",
        string.format("tree_keys home from cursor 4: got rc=%s cursor='%s' input='%s'",
            tostring(rc_h2), tostring(ctx:get_property("nova_cursor")), ctx.input))
end

-- A6. cycle_alt:1 (ctrl+n) and cycle_alt:-1 (ctrl+p): focused inside AND focused at end!
do
    local env, ctx, st = make_env({ input = "gvdhannq" })
    ctx:set_property("nova_tree", make_sample_tree(1))
    ctx:set_property("nova_cursor", "4")
    ctx:set_property("nova_focus_alts", "0:4:鬼当\n0:4:贵党\n")

    local rc1 = tree_keys.func(make_key(string.byte("n"), { ctrl = true }), env)
    check(rc1 == 1 and ctx.input == "gvdhannq",
        string.format("tree_keys cycle_alt:1 step1: expected rc=1 input='gvdhannq' got rc=%s input='%s'",
            tostring(rc1), ctx.input))
    check((ctx:get_property("nova_pins") or ""):find("0:4:gvdh:h:鬼当", 1, true) ~= nil,
        string.format("tree_keys cycle_alt:1 step1: expected pin '鬼当' got='%s'", tostring(ctx:get_property("nova_pins"))))
    check((ctx:get_property("nova_cycle") or ""):match("^1:") ~= nil,
        string.format("tree_keys cycle_alt:1 step1: expected nova_cycle^1: got='%s'", tostring(ctx:get_property("nova_cycle"))))

    local rc2 = tree_keys.func(make_key(string.byte("n"), { ctrl = true }), env)
    check(rc2 == 1 and (ctx:get_property("nova_pins") or ""):find("0:4:gvdh:h:贵党", 1, true) ~= nil,
        string.format("tree_keys cycle_alt:1 step2: expected pin '贵党' got rc=%s pins='%s'",
            tostring(rc2), tostring(ctx:get_property("nova_pins"))))

    local rc3 = tree_keys.func(make_key(string.byte("p"), { ctrl = true }), env)
    check(rc3 == 1 and ctx.input == "gvdhannq" and (ctx:get_property("nova_pins") or ""):find("0:4:gvdh:h:鬼当", 1, true) ~= nil,
        string.format("tree_keys cycle_alt:-1 step1: expected pin '鬼当' got rc=%s input='%s' pins='%s'",
            tostring(rc3), ctx.input, tostring(ctx:get_property("nova_pins"))))

    local rc4 = tree_keys.func(make_key(string.byte("p"), { ctrl = true }), env)
    check(rc4 == 1 and (ctx:get_property("nova_cycle") or ""):match("^0:") ~= nil and
        (ctx:get_property("nova_pins") or ""):find("0:4:gvdh:s:归档", 1, true) ~= nil,
        string.format("tree_keys cycle_alt:-1 back-to-orig: expected cycle^0 & orig '归档' got rc=%s cycle='%s' pins='%s'",
            tostring(rc4), tostring(ctx:get_property("nova_cycle")), tostring(ctx:get_property("nova_pins"))))

    -- Also test cycle_alt when focused at end (cursor == #input, i.e. focused and not inside)!
    local env2, ctx2 = make_env({ input = "gvdhannq" })
    ctx2:set_property("nova_tree", make_sample_tree(2))
    ctx2:set_property("nova_cursor", "8")
    ctx2:set_property("nova_focus_alts", "4:8:暗牛\n")
    local rc5 = tree_keys.func(make_key(string.byte("n"), { ctrl = true }), env2)
    check(rc5 == 1 and ctx2:get_property("nova_cursor") == "8" and
        (ctx2:get_property("nova_pins") or ""):find("4:8:annq:h:暗牛", 1, true) ~= nil,
        string.format("tree_keys cycle_alt focused-at-end: expected rc=1 cursor='8' pin '暗牛' got rc=%s cursor='%s' pins='%s'",
            tostring(rc5), tostring(ctx2:get_property("nova_cursor")), tostring(ctx2:get_property("nova_pins"))))
end

-- A7. Regression guard: plain letter inside still edits buffer; plain SPACE still passes to Rime (rc=2)
do
    local env, ctx = make_env({ input = "gvdhannq" })
    ctx:set_property("nova_tree", make_sample_tree(1))
    ctx:set_property("nova_cursor", "4")
    local rc_ins = tree_keys.func(make_key(string.byte("x")), env)
    check(rc_ins == 1 and ctx.input == "gvdhxannq" and ctx:get_property("nova_cursor") == "5",
        string.format("tree_keys plain letter inside: expected 'gvdhxannq' cursor='5' got rc=%s input='%s' cursor='%s'",
            tostring(rc_ins), ctx.input, tostring(ctx:get_property("nova_cursor"))))

    local env2, ctx2, st2 = make_env({ input = "gvdhannq" })
    ctx2:set_property("nova_tree", make_sample_tree(nil))
    local rc_sp = tree_keys.func(make_key(0x20), env2)
    check(rc_sp == 2 and st2.commit_calls() == 0,
        string.format("tree_keys plain SPACE passthrough: expected rc=2 calls=0 got rc=%s calls=%d",
            tostring(rc_sp), st2.commit_calls()))
end

-- A-col. 单列候选：没有焦点时 Tab 从挂着候选列（标记 o）的块起跳；聚焦时选整词退出焦点、只换一个字留在原块。
do
    -- 三块 gvdh|annq|fhzl，候选列挂在第 2 块。
    local function column_tree(focused_idx)
        local function flags(i, base) return focused_idx == i and "0fa0" or base end
        return table.concat({
            flags(1, "0a0") .. "\t0\t4\tgvdh\t归档" .. SEP .. "\t鬼当" .. SEP .. SEP .. "4" ..
                "\t档" .. SEP .. SEP .. "4" .. SEP .. "2",
            flags(2, "0oa0") .. "\t4\t8\tannq\t按钮" .. SEP .. "\t暗牛" .. SEP .. SEP .. "8",
            flags(3, "0a0") .. "\t8\t12\tfhzl\t放在" .. SEP,
        }, "\n")
    end
    local env, ctx = make_env({ input = "gvdhannqfhzl" })
    ctx:set_property("nova_tree", column_tree(nil))
    tree_keys.func(make_key(string.byte("l"), { ctrl = true }), env)
    check(ctx:get_property("nova_cursor") == "12",
        string.format("column Tab: expected focus on block right of column (cursor 12) got '%s'",
            tostring(ctx:get_property("nova_cursor"))))

    local env2, ctx2 = make_env({ input = "gvdhannqfhzl" })
    ctx2:set_property("nova_tree", column_tree(nil))
    tree_keys.func(make_key(string.byte("h"), { ctrl = true }), env2)
    check(ctx2:get_property("nova_cursor") == "4",
        string.format("column Shift+Tab: expected focus on block left of column (cursor 4) got '%s'",
            tostring(ctx2:get_property("nova_cursor"))))

    -- 聚焦第 1 块，选整词「鬼当」：焦点挪到下一块（先放进下一块的第一个字母，记下起点，nova_sentences 出树时挪到块尾）。
    local env3, ctx3 = make_env({ input = "gvdhannqfhzl" })
    ctx3:set_property("nova_tree", column_tree(1))
    ctx3:set_property("nova_cursor", "4")
    tree_keys.func(make_key(string.byte("1"), { alt = true }), env3)
    check(ctx3:get_property("nova_cursor") == "5",
        string.format("column whole-word choose: expected focus moved into next block (cursor 5) got '%s'",
            tostring(ctx3:get_property("nova_cursor"))))
    check(ctx3:get_property("nova_focus_next") == "4:gvdhannqfhzl",
        string.format("column whole-word choose: expected nova_focus_next '4:gvdhannqfhzl' got '%s'",
            tostring(ctx3:get_property("nova_focus_next"))))

    -- 聚焦第 1 块，只换第 2 个字「档」：留在这块。
    local env4, ctx4 = make_env({ input = "gvdhannqfhzl" })
    ctx4:set_property("nova_tree", column_tree(1))
    ctx4:set_property("nova_cursor", "4")
    tree_keys.func(make_key(string.byte("2"), { alt = true }), env4)
    check(ctx4:get_property("nova_cursor") == "4",
        string.format("column single-char choose: expected focus kept (cursor 4) got '%s'",
            tostring(ctx4:get_property("nova_cursor"))))
    check((ctx4:get_property("nova_pins") or ""):find("2:4:dh:h:档", 1, true) ~= nil,
        string.format("column single-char choose: expected pin '2:4:dh:h:档' got '%s'",
            tostring(ctx4:get_property("nova_pins"))))

    -- 块尾整块聚焦（cursor == chosen.to）选块首前缀单字「规」：焦点挪到剩余后半段（起点 2），从左到右接着选。
    local prefix_tree = "0fa0\t0\t6\tgvdhan\t归档按" .. SEP .. "\t规" .. SEP .. SEP .. "2" .. SEP .. "0"
    local env4b, ctx4b = make_env({ input = "gvdhan" })
    ctx4b:set_property("nova_tree", prefix_tree)
    ctx4b:set_property("nova_cursor", "6")
    tree_keys.func(make_key(string.byte("1"), { alt = true }), env4b)
    check(ctx4b:get_property("nova_cursor") == "3" and ctx4b:get_property("nova_focus_next") == "2:gvdhan",
        string.format("whole-block prefix choose: expected cursor 3 focus_next '2:gvdhan' got cursor='%s' next='%s'",
            tostring(ctx4b:get_property("nova_cursor")), tostring(ctx4b:get_property("nova_focus_next"))))

    -- 光标在块中间（cursor == 2 < chosen.to）选首字「规」：留在原位，不推进焦点。
    local env4c, ctx4c = make_env({ input = "gvdhan" })
    ctx4c:set_property("nova_tree", prefix_tree)
    ctx4c:set_property("nova_cursor", "2")
    tree_keys.func(make_key(string.byte("1"), { alt = true }), env4c)
    check(ctx4c:get_property("nova_cursor") == "2" and (ctx4c:get_property("nova_focus_next") or "") == "",
        string.format("mid-block prefix choose: expected cursor 2 no focus_next got cursor='%s' next='%s'",
            tostring(ctx4c:get_property("nova_cursor")), tostring(ctx4c:get_property("nova_focus_next"))))

    -- 没有焦点时 PageDown 翻候选列：聚焦挂列的第 2 块，从第 1 页看起，不打开整句列表。
    local env5, ctx5 = make_env({ input = "gvdhannqfhzl" })
    ctx5:set_property("nova_tree", column_tree(nil))
    local rc5 = tree_keys.func(make_key(0xff56), env5)
    check(rc5 == 1 and ctx5:get_property("nova_cursor") == "8"
            and (ctx5:get_property("nova_alt_page") or "") == ""
            and (ctx5:get_property("nova_list") or "") == "",
        string.format("column PageDown: expected focus 8, first page, no list; got rc=%s cursor=%s page=%s list=%s",
            tostring(rc5), tostring(ctx5:get_property("nova_cursor")),
            tostring(ctx5:get_property("nova_alt_page")), tostring(ctx5:get_property("nova_list"))))
end

-- ============================================================================
-- PART B: REAL nova_table.keys(key, env) for ALL 9 actions with temp table.tsv
-- ============================================================================

local function make_table_env(input, gen)
    local env, ctx, st = make_env({ input = input, gen = gen or "10" })
    ctx:set_property("nova_layout_type", "table")
    ctx:set_property("nova_layout", "test-wubi")
    ctx:set_property("nova_layout_dir", table_dir)
    return env, ctx, st
end

-- B1. commit (ctrl+m)
do
    local env, ctx, st = make_table_env("aaaabbbb")
    local rc = nova_table.keys(make_key(string.byte("m"), { ctrl = true }), env)
    check(rc == 1 and st.commit_calls() == 1,
        string.format("table commit: expected rc=1 commit_calls=1 got rc=%s calls=%d", tostring(rc), st.commit_calls()))
end

-- B2. focus (ctrl+l = focus:1, ctrl+h = focus:-1)
do
    local env, ctx, st = make_table_env("aaaabbbb")
    local rc1 = nova_table.keys(make_key(string.byte("l"), { ctrl = true }), env)
    check(rc1 == 1 and ctx:get_property("nova_table_focus") == "1",
        string.format("table focus:1 #1: expected focus='1' got rc=%s focus='%s'", tostring(rc1), tostring(ctx:get_property("nova_table_focus"))))
    local rc2 = nova_table.keys(make_key(string.byte("l"), { ctrl = true }), env)
    check(rc2 == 1 and ctx:get_property("nova_table_focus") == "2",
        string.format("table focus:1 #2: expected focus='2' got rc=%s focus='%s'", tostring(rc2), tostring(ctx:get_property("nova_table_focus"))))
    local rc3 = nova_table.keys(make_key(string.byte("h"), { ctrl = true }), env)
    check(rc3 == 1 and ctx:get_property("nova_table_focus") == "1",
        string.format("table focus:-1: expected focus='1' got rc=%s focus='%s'", tostring(rc3), tostring(ctx:get_property("nova_table_focus"))))
    local rc4 = nova_table.keys(make_key(string.byte("h"), { ctrl = true }), env)
    check(rc4 == 1 and ctx:get_property("nova_table_focus") == "2",
        string.format("table focus:-1 wrap: expected focus='2' got rc=%s focus='%s'", tostring(rc4), tostring(ctx:get_property("nova_table_focus"))))
end

-- B3. home (ctrl+a) and B4. end (ctrl+e)
do
    local env, ctx, st = make_table_env("aaaabbbb")
    ctx:set_property("nova_table_focus", "2")
    local rc_h = nova_table.keys(make_key(string.byte("a"), { ctrl = true }), env)
    check(rc_h == 1 and ctx.caret_pos == 0 and ctx:get_property("nova_table_focus") == "",
        string.format("table home: expected rc=1 caret=0 focus='' got rc=%s caret=%d focus='%s'",
            tostring(rc_h), ctx.caret_pos, tostring(ctx:get_property("nova_table_focus"))))
    local rc_e = nova_table.keys(make_key(string.byte("e"), { ctrl = true }), env)
    check(rc_e == 1 and ctx.caret_pos == 8 and ctx:get_property("nova_table_focus") == "",
        string.format("table end: expected rc=1 caret=8 focus='' got rc=%s caret=%d focus='%s'",
            tostring(rc_e), ctx.caret_pos, tostring(ctx:get_property("nova_table_focus"))))
end

-- B5. page (pgdn = page:1, pgup = page:-1)
do
    local env, ctx = make_table_env("aaaabbbb")
    local rc1 = nova_table.keys(make_key(0xff56), env) -- pgdn = page:1
    check(rc1 == 1 and ctx:get_property("nova_list") == "aaaabbbb",
        string.format("table page:1 open: expected rc=1 list='aaaabbbb' got rc=%s list='%s'",
            tostring(rc1), tostring(ctx:get_property("nova_list"))))
    local rc2 = nova_table.keys(make_key(0xff56), env) -- already open -> pass to Rime (2)
    check(rc2 == 2, string.format("table page:1 already-open: expected rc=2 got=%s", tostring(rc2)))
    local rc3 = nova_table.keys(make_key(0xff55), env) -- pgup = page:-1
    check(rc3 == 1 and ctx:get_property("nova_list") == "",
        string.format("table page:-1 close: expected rc=1 list='' got rc=%s list='%s'",
            tostring(rc3), tostring(ctx:get_property("nova_list"))))
    local rc4 = nova_table.keys(make_key(0xff55), env) -- already closed -> pass (2)
    check(rc4 == 2, string.format("table page:-1 already-closed: expected rc=2 got=%s", tostring(rc4)))
end

-- B6. select_char (alt+bracketleft = select_char:-1, alt+bracketright = select_char:1)
do
    local env, ctx, st = make_table_env("cccc")
    local rc1 = nova_table.keys(make_key(0x5b, { alt = true }), env) -- alt+[ -> first char "中"
    check(rc1 == 1 and st.committed_texts[1] == "中" and st.clear_calls() == 1,
        string.format("table select_char:-1: expected '中' got rc=%s text='%s'",
            tostring(rc1), tostring(st.committed_texts[1])))

    local env2, ctx2, st2 = make_table_env("cccc")
    local rc2 = nova_table.keys(make_key(0x5d, { alt = true }), env2) -- alt+] -> last char "国"
    check(rc2 == 1 and st2.committed_texts[1] == "国" and st2.clear_calls() == 1,
        string.format("table select_char:1: expected '国' got rc=%s text='%s'",
            tostring(rc2), tostring(st2.committed_texts[1])))
end

-- B7. cycle_alt (ctrl+n = cycle_alt:1, ctrl+p = cycle_alt:-1)
do
    local env, ctx = make_table_env("aaaabbbb")
    ctx:set_property("nova_table_focus", "1")
    local rc1 = nova_table.keys(make_key(string.byte("n"), { ctrl = true }), env)
    check(rc1 == 1 and ctx:get_property("nova_table_pins") == "0:aaaa:式",
        string.format("table cycle_alt:1 #1: expected '0:aaaa:式' got rc=%s pins='%s'",
            tostring(rc1), tostring(ctx:get_property("nova_table_pins"))))
    local rc2 = nova_table.keys(make_key(string.byte("n"), { ctrl = true }), env)
    check(rc2 == 1 and ctx:get_property("nova_table_pins") == "0:aaaa:恭",
        string.format("table cycle_alt:1 #2: expected '0:aaaa:恭' got rc=%s pins='%s'",
            tostring(rc2), tostring(ctx:get_property("nova_table_pins"))))
    local rc3 = nova_table.keys(make_key(string.byte("p"), { ctrl = true }), env)
    check(rc3 == 1 and ctx:get_property("nova_table_pins") == "0:aaaa:式",
        string.format("table cycle_alt:-1: expected '0:aaaa:式' got rc=%s pins='%s'",
            tostring(rc3), tostring(ctx:get_property("nova_table_pins"))))
    local rc4 = nova_table.keys(make_key(string.byte("p"), { ctrl = true }), env)
    check(rc4 == 1 and ctx:get_property("nova_table_pins") == "0:aaaa:工",
        string.format("table cycle_alt:-1 back: expected '0:aaaa:工' got rc=%s pins='%s'",
            tostring(rc4), tostring(ctx:get_property("nova_table_pins"))))
end

-- B8. select_num (alt+1 / alt+2): single-block overview commit AND focused pin+learn
do
    -- Single block overview: bbbb has {"了", "子"}, alt+1 picks overview alt #1 ("子") and commits
    local env, ctx, st = make_table_env("bbbb")
    local rc = nova_table.keys(make_key(string.byte("1"), { alt = true }), env)
    check(rc == 1 and st.committed_texts[1] == "子" and st.clear_calls() == 1,
        string.format("table select_num:1 overview: expected commit '子' got rc=%s text='%s'",
            tostring(rc), tostring(st.committed_texts[1])))

    -- Focused on block 1 of aaaabbbb: alt+2 pins "式" and records in nova_table_choices.tsv
    local env2, ctx2 = make_table_env("aaaabbbb")
    ctx2:set_property("nova_table_focus", "1")
    local rc2 = nova_table.keys(make_key(string.byte("2"), { alt = true }), env2)
    check(rc2 == 1 and ctx2:get_property("nova_table_pins") == "0:aaaa:式" and ctx2:get_property("nova_table_focus") == "",
        string.format("table select_num:2 focused: expected pin '0:aaaa:式' focus='' got rc=%s pins='%s' focus='%s'",
            tostring(rc2), tostring(ctx2:get_property("nova_table_pins")), tostring(ctx2:get_property("nova_table_focus"))))
    local saved = read_file(user_dir .. "/nova_table_choices.tsv") or ""
    check(saved:find("test-wubi\taaaa\t式\t1", 1, true) ~= nil,
        string.format("table select_num:2 persisted choice: got='%s'", saved))
end

-- B9. delete_word (ctrl+d): deletes learned preference and clears stale pin
do
    local env, ctx, st = make_table_env("aaaabbbb")
    ctx:set_property("nova_table_focus", "1")
    ctx:set_property("nova_table_pins", "0:aaaa:式")
    local rc = nova_table.keys(make_key(string.byte("d"), { ctrl = true }), env)
    check(rc == 1 and st.refresh_calls() == 1,
        string.format("table delete_word: expected rc=1 refresh=1 got rc=%s refresh=%d", tostring(rc), st.refresh_calls()))
    local saved = read_file(user_dir .. "/nova_table_choices.tsv") or ""
    check(saved:find("test-wubi\taaaa\t式", 1, true) == nil,
        string.format("table delete_word removed choice: still found in '%s'", saved))
    check((ctx:get_property("nova_table_pins") or "") == "",
        string.format("table delete_word cleared pin: expected '' got='%s'", tostring(ctx:get_property("nova_table_pins"))))
end

-- ============================================================================
-- PART C: Idle system shortcut protection (Must-Fix #1)
-- ============================================================================
do
    local toggle_keymap_dir = tmp_root .. "/toggle_keymap/"
    mkdir(toggle_keymap_dir)
    write_file(toggle_keymap_dir .. "keys.yaml", [[
bindings:
  ctrl+c: toggle_ascii
  f2: toggle_ascii
  ctrl+alt+a: toggle_ascii
  ctrl+shift+a: toggle_ascii
]])

    -- a) Idle + ctrl+c: toggle_ascii -> MUST return 2 (kNoop) and NOT toggle ascii_mode
    do
        local env, ctx = make_env({ input = "", gen = "20" })
        ctx:set_property("nova_keymap_dirs", toggle_keymap_dir .. "\n")
        local rc = tree_keys.func(make_key(string.byte("c"), { ctrl = true }), env)
        check(rc == 2 and ctx:get_option("ascii_mode") == false,
            string.format("tree_keys idle ctrl+c toggle_ascii: expected rc=2 ascii_mode=false got rc=%s ascii=%s",
                tostring(rc), tostring(ctx:get_option("ascii_mode"))))

        local tenv, tctx = make_table_env("", "21")
        tctx:set_property("nova_keymap_dirs", toggle_keymap_dir .. "\n")
        local trc = nova_table.keys(make_key(string.byte("c"), { ctrl = true }), tenv)
        check(trc == 2 and tctx:get_option("ascii_mode") == false,
            string.format("table idle ctrl+c toggle_ascii: expected rc=2 ascii_mode=false got rc=%s ascii=%s",
                tostring(trc), tostring(tctx:get_option("ascii_mode"))))
    end

    -- b) Idle + f2 / ctrl+alt+a / ctrl+shift+a: toggle_ascii -> MUST return 1 and toggle ascii_mode
    do
        local allowed_keys = {
            { name = "f2", code = 0xffbf, mods = {} },
            { name = "ctrl+alt+a", code = string.byte("a"), mods = { ctrl = true, alt = true } },
            { name = "ctrl+shift+a", code = string.byte("a"), mods = { ctrl = true, shift = true } },
        }
        for _, spec in ipairs(allowed_keys) do
            local env, ctx = make_env({ input = "", gen = "22" })
            ctx:set_property("nova_keymap_dirs", toggle_keymap_dir .. "\n")
            local rc = tree_keys.func(make_key(spec.code, spec.mods), env)
            check(rc == 1 and ctx:get_option("ascii_mode") == true,
                string.format("tree_keys idle %s toggle_ascii: expected rc=1 ascii_mode=true got rc=%s ascii=%s",
                    spec.name, tostring(rc), tostring(ctx:get_option("ascii_mode"))))

            local tenv, tctx = make_table_env("", "22")
            tctx:set_property("nova_keymap_dirs", toggle_keymap_dir .. "\n")
            local trc = nova_table.keys(make_key(spec.code, spec.mods), tenv)
            check(trc == 1 and tctx:get_option("ascii_mode") == true,
                string.format("table idle %s toggle_ascii: expected rc=1 ascii_mode=true got rc=%s ascii=%s",
                    spec.name, tostring(trc), tostring(tctx:get_option("ascii_mode"))))
        end
    end

    -- c) Composing + ctrl+c: toggle_ascii -> MUST return 1 and toggle ascii_mode
    do
        local env, ctx = make_env({ input = "gvdh", gen = "23" })
        ctx:set_property("nova_keymap_dirs", toggle_keymap_dir .. "\n")
        local rc = tree_keys.func(make_key(string.byte("c"), { ctrl = true }), env)
        check(rc == 1 and ctx:get_option("ascii_mode") == true,
            string.format("tree_keys composing ctrl+c toggle_ascii: expected rc=1 ascii_mode=true got rc=%s ascii=%s",
                tostring(rc), tostring(ctx:get_option("ascii_mode"))))

        local tenv, tctx = make_table_env("aaaa", "23")
        tctx:set_property("nova_keymap_dirs", toggle_keymap_dir .. "\n")
        local trc = nova_table.keys(make_key(string.byte("c"), { ctrl = true }), tenv)
        check(trc == 1 and tctx:get_option("ascii_mode") == true,
            string.format("table composing ctrl+c toggle_ascii: expected rc=1 ascii_mode=true got rc=%s ascii=%s",
                tostring(trc), tostring(tctx:get_option("ascii_mode"))))
    end

    -- d) Idle + nova_quanpin (quanpin mode) + ctrl+c: letter -> MUST return 2 (kNoop) and NOT push "c"
    do
        assert(os.execute('cp nova-schema/nova_quanpin.txt "' .. shared_dir .. '/nova_quanpin.txt"'))
        local qp_keymap_dir = tmp_root .. "/qp_keymap/"
        mkdir(qp_keymap_dir)
        write_file(qp_keymap_dir .. "keys.yaml", [[
bindings:
  ctrl+c: letter
]])
        local nova_quanpin = require("nova_quanpin")
        local env, ctx = make_env({ input = "", gen = "24" })
        ctx.options.zrm = false
        ctx.options.quanpin = true
        ctx:set_property("nova_keymap_dirs", qp_keymap_dir .. "\n")
        ctx.update_notifier = {
            connect = function() return { disconnect = function() end } end,
        }
        env.engine.schema = {
            config = { get_map = function() return nil end },
        }
        nova_quanpin.init(env)
        local rc = nova_quanpin.func(make_key(string.byte("c"), { ctrl = true }), env)
        check(rc == 2 and ctx.input == "",
            string.format("nova_quanpin idle ctrl+c letter: expected rc=2 input='' got rc=%s input='%s'",
                tostring(rc), ctx.input))
        nova_quanpin.fini(env)
    end
end

-- ============================================================================
-- PART E: 编辑动作（emacs 键位插件）：transpose、kill_line、kill_block
-- ============================================================================
do
    local edit_keymap_dir = tmp_root .. "/edit_keymap/"
    mkdir(edit_keymap_dir)
    write_file(edit_keymap_dir .. "keys.yaml", [[
bindings:
  ctrl+t: transpose
  ctrl+k: kill_line
  ctrl+b: letter:-1
  alt+d: kill_block:1
  alt+backspace: kill_block:-1
]])
    local gen = 40
    local function run(input, cursor, code, mods)
        gen = gen + 1
        local env, ctx = make_env({ input = input, gen = tostring(gen) })
        ctx:set_property("nova_keymap_dirs", edit_keymap_dir .. "\n")
        ctx:set_property("nova_tree", make_sample_tree(nil))
        if cursor then ctx:set_property("nova_cursor", tostring(cursor)) end
        local rc = tree_keys.func(make_key(code, mods), env)
        return rc, ctx
    end
    local function expect(name, rc, ctx, input, cursor)
        local got = ctx:get_property("nova_cursor") or ""
        check(rc == 1 and ctx.input == input and got == cursor,
            string.format("%s: expected rc=1 input=%s cursor='%s' got rc=%s input=%s cursor='%s'",
                name, input, cursor, tostring(rc), ctx.input, got))
    end
    local T, K, D = string.byte("t"), string.byte("k"), string.byte("d")
    local rc, ctx = run("gvdhanqn", nil, T, { ctrl = true })
    expect("E1 transpose at end swaps last two", rc, ctx, "gvdhannq", "")
    rc, ctx = run("gvdhannq", 5, T, { ctrl = true })
    expect("E2 transpose inside swaps around cursor and moves on", rc, ctx, "gvdhnanq", "6")
    rc, ctx = run("gvdhannq", 3, K, { ctrl = true })
    expect("E3 kill_line deletes to end", rc, ctx, "gvd", "")
    rc, ctx = run("gvdhannq", nil, K, { ctrl = true })
    expect("E4 kill_line at end does nothing", rc, ctx, "gvdhannq", "")
    rc, ctx = run("gvdhannq", nil, 0xff08, { alt = true })
    expect("E5 kill_block:-1 unfocused deletes last block", rc, ctx, "gvdh", "")
    rc, ctx = run("gvdhannq", 6, 0xff08, { alt = true })
    expect("E6 kill_block:-1 deletes from block start to cursor", rc, ctx, "gvdhnq", "4")
    rc, ctx = run("gvdhannq", 0, D, { alt = true })
    expect("E7 kill_block:1 deletes the block after cursor", rc, ctx, "annq", "0")
    rc, ctx = run("gvdhannq", 0, K, { ctrl = true })
    check(rc == 1 and ctx.input == "", "E8 kill_line from start clears input, got input=" .. ctx.input)

    -- E9. 全拼输入中按带 Ctrl 的移动键：不能把键码当字母打进去（Ctrl+B 的键码就是 b）。
    local nova_quanpin = require("nova_quanpin")
    local env, qctx = make_env({ input = "", gen = "60" })
    qctx.options.zrm = false
    qctx.options.quanpin = true
    qctx:set_property("nova_keymap_dirs", edit_keymap_dir .. "\n")
    qctx.update_notifier = { connect = function() return { disconnect = function() end } end }
    env.engine.schema = { config = { get_map = function() return nil end } }
    nova_quanpin.init(env)
    for c in ("guidang"):gmatch(".") do nova_quanpin.func(make_key(string.byte(c)), env) end
    local before = qctx:get_property("nova_qp_raw")
    local qrc = nova_quanpin.func(make_key(string.byte("b"), { ctrl = true }), env)
    check(before == "guidang" and qctx:get_property("nova_qp_raw") == "guidang" and qrc == 1,
        string.format("E9 quanpin ctrl+b letter must not insert b: before=%s after=%s rc=%s",
            tostring(before), tostring(qctx:get_property("nova_qp_raw")), tostring(qrc)))
    nova_quanpin.fini(env)

    -- E10/E11. 全拼按拼音字母删一个词块、删到末尾（词块边界是双拼编码位置，要换成拼音位置）。
    local function quanpin_after(cursor, code, mods)
        gen = gen + 1
        local qenv, c = make_env({ input = "", gen = tostring(gen) })
        c.options.zrm = false
        c.options.quanpin = true
        c:set_property("nova_keymap_dirs", edit_keymap_dir .. "\n")
        c.update_notifier = { connect = function() return { disconnect = function() end } end }
        qenv.engine.schema = { config = { get_map = function() return nil end } }
        nova_quanpin.init(qenv)
        for ch in ("guidanganniu"):gmatch(".") do nova_quanpin.func(make_key(string.byte(ch)), qenv) end
        c:set_property("nova_tree", make_sample_tree(nil))
        c:set_property("nova_cursor", tostring(cursor))
        local r = nova_quanpin.func(make_key(code, mods), qenv)
        nova_quanpin.fini(qenv)
        return r, c:get_property("nova_qp_raw"), c.input
    end
    local r10, raw10, in10 = quanpin_after(0, D, { alt = true })
    check(r10 == 1 and raw10 == "anniu" and in10 == "annq",
        string.format("E10 quanpin kill_block:1 at start: expected anniu/annq got %s/%s rc=%s", tostring(raw10), tostring(in10), tostring(r10)))
    local r11, raw11, in11 = quanpin_after(4, K, { ctrl = true })
    check(r11 == 1 and raw11 == "guidang" and in11 == "gvdh",
        string.format("E11 quanpin kill_line after first block: expected guidang/gvdh got %s/%s rc=%s", tostring(raw11), tostring(in11), tostring(r11)))

    -- E12. 形码：退格类补发普通键（由形码自己的删法处理），没有拼音光标的动作吞掉、不改输入。
    write_file(edit_keymap_dir .. "keys.yaml", [[
bindings:
  ctrl+h: backspace
  ctrl+k: kill_line
  ctrl+t: transpose
]])
    KeyEvent = function(name) return { name = name } end
    local tenv, tctx = make_table_env("aaaa", "70")
    tctx:set_property("nova_keymap_dirs", edit_keymap_dir .. "\n")
    local sent = {}
    tenv.engine.process_key = function(_, ev) sent[#sent + 1] = ev.name return true end
    local th = nova_table.keys(make_key(string.byte("h"), { ctrl = true }), tenv)
    check(th == 1 and sent[1] == "BackSpace", "E12 table ctrl+h backspace re-sends BackSpace, got " .. tostring(sent[1]))
    local tk = nova_table.keys(make_key(K, { ctrl = true }), tenv)
    local tt = nova_table.keys(make_key(T, { ctrl = true }), tenv)
    check(tk == 1 and tt == 1 and tctx.input == "aaaa" and #sent == 1,
        string.format("E12 table kill_line/transpose swallowed: rc=%s/%s input=%s sent=%d", tostring(tk), tostring(tt), tctx.input, #sent))

    -- E13. 没装插件时，原 emacs_editing 预设的键在输入中吞掉（不漏给应用），预设里没有的键照旧交出去；没在输入时都交出去。
    local nenv, nctx = make_env({ input = "gvdhannq", gen = "71" })
    nctx:set_property("nova_keymap_dirs", "")
    nctx:set_property("nova_tree", make_sample_tree(nil))
    local ra = tree_keys.func(make_key(string.byte("a"), { ctrl = true }), nenv)
    local rv = tree_keys.func(make_key(string.byte("v"), { alt = true }), nenv)
    local rt = tree_keys.func(make_key(T, { ctrl = true }), nenv)
    check(ra == 1 and rv == 1 and rt == 2 and nctx.input == "gvdhannq",
        string.format("E13 former emacs keys swallowed while composing: ctrl+a=%s alt+v=%s ctrl+t=%s input=%s", tostring(ra), tostring(rv), tostring(rt), nctx.input))
    local ienv, ictx = make_env({ input = "", gen = "72" })
    ictx:set_property("nova_keymap_dirs", "")
    check(tree_keys.func(make_key(string.byte("a"), { ctrl = true }), ienv) == 2, "E13 idle ctrl+a passes through")
    local tenv2, tctx2 = make_table_env("aaaa", "73")
    tctx2:set_property("nova_keymap_dirs", "")
    local trk = nova_table.keys(make_key(K, { ctrl = true }), tenv2)
    local trk2 = trk == 2 and tree_keys.func(make_key(K, { ctrl = true }), tenv2) or trk
    check(trk2 == 1 and tctx2.input == "aaaa", "E13 table ctrl+k swallowed while composing, got " .. tostring(trk2))
end

-- F1. 换焦点词块循环：第一块按 focus:-1（Shift+Tab）跳到最后一块；Tab、Shift+Tab 都是循环。
do
    for _, case in ipairs({
        { name = "ctrl+h focus:-1", key = make_key(string.byte("h"), { ctrl = true }), gen = "80" },
        { name = "shift+tab", key = make_key(0xff09, { shift = true }), gen = "81" },
    }) do
        local env, ctx = make_env({ input = "gvdhannq", gen = case.gen })
        ctx:set_property("nova_tree", make_sample_tree(1))
        ctx:set_property("nova_cursor", "4")
        local rc = tree_keys.func(case.key, env)
        check(rc == 1 and ctx:get_property("nova_cursor") == "8",
            string.format("F1 %s on first block wraps to last: rc=%s cursor=%s", case.name, tostring(rc), tostring(ctx:get_property("nova_cursor"))))
    end
end

os.execute('rm -rf "' .. tmp_root .. '"')

if failed > 0 then
    io.stderr:write(string.format("FAILED %d/%d hotkey behavior checks (first: %s)\n", failed, passed + failed, tostring(first_failure)))
    os.exit(1)
end
print(string.format("PASS %d hotkey behavior checks (nova_tree_keys + nova_table)", passed))
