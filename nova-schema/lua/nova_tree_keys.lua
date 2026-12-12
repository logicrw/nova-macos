-- nova_tree_keys -- 树状候选的改错按键，以及原始字母光标。
-- 输入框里显示原始字母，光标（nova_cursor 属性，空表示在末尾）可以停在任意字母前后：
--   ←/→ 逐个字母移动，Option+←/→（Mac）或 Ctrl+←/→（Windows）按音节跳，Tab/Shift+Tab 跳到下一个/上一个词块的末尾，
--   Home/End 到开头/末尾；这几个动作和下面的 [ ] 用哪组键可以在设置里换，见 nova_hotkeys。
--   光标在中间时打字插入到光标处，退格删光标前的字母，Delete 删光标后的。
-- Rime 自己的光标始终在末尾，所以候选总是覆盖整句。光标前一个字母所在的词块是焦点，数字键只选它；
-- 有焦点时 -/=、,/.（PageUp/PageDown）翻这个词的备选；↓/↑ 把这个词直接换成下一个/上一个备选，
-- 一直按 ↑ 回到原来的词，见 cycle。
-- 没有焦点时第一次按 =（PageDown）只打开普通候选列表、停在第一页，之后的翻页归 Rime；
-- 在第一页按 -（PageUp）回到树，见 list_open。
-- nova_cursor 为空表示没有焦点（光标在末尾，数字键直接选不确定块的备选，从左到右连续编号）；
-- 等于输入长度表示光标也在末尾，但焦点在最后一块（Tab 跳到最后一块的末尾）。
-- 选词时只冻结前面的块，所选范围和它后面的部分重新解码，后面的字可以跟新选的字组词
-- （显 + 时期 → 显示器）；用户选过的块不管在哪都保留。选的词覆盖整个输入时直接上屏。
-- 空格不管光标在哪都上屏整句；全拼末尾的半个音节由树把补全结果覆盖到整个输入，直接上屏；
-- 双拼或树没建出来时仍只上屏前面的完整部分，见 commit_before_pending。
-- ; 等于数字 1。有焦点时 [ / ]（默认，可换）伸缩焦点块：[ 让出最后一个音节给右边的块，让出的音节和右边那块一起单独解码，见 shrink；
-- ] 往右扩一个音节，把右边那块的第一个音节并进来，文字不重新解码，见 expand。没有焦点时 [ ] 照常是标点。
-- Shift+Delete 或 Control+Delete（Control+K 经 key_binder 变成前者）：把焦点块的词从学到的词里删掉，
-- 没有焦点时删最后一块，见 delete_word。
-- 用 [ ] 定过的边界上屏时记下来，下次同一串编码直接按它切，见 nova_learn_policy 的 learn_bounds。
-- 用户选过字、打过辅助码或 ] 并过的块上屏时记成学到的词（nova_learned，不带邻块），下次直接出，见 nova_learn_policy 的 learn_words。
-- 选词、↓/↑ 换词时换掉的原字记在 nova_replaced，[ 留下的部分记在 nova_shrunk，上屏时带进事件记录：
-- 原字是学到的词时把它标成被退回、[ 留下的不学词，见 note_choice 和 nova_learn_policy 的文件头。
-- 学词分三层：这里在按键和上屏时组装事件记录（commit_event 等），nova_learn_policy 定学什么，nova_learn 去做。

local hotkeys = require("nova_hotkeys")
local learn = require("nova_learn")
local policy = require("nova_learn_policy")
local undo = require("nova_undo")

-- 全拼简拼的音节是「声母键 + 通配符」两个字符（nVhV），见 nova.schema.yaml 的 abbrev 规则和 nova_quanpin。
local WILDCARD = "V"

local SPACE = 0x20
local RETURN = 0xff0d
local HOME, END, BACKSPACE, DELETE = 0xff50, 0xff57, 0xff08, 0xffff
local PAGE_UP, PAGE_DOWN, COMMA, PERIOD = 0xff55, 0xff56, 0x2c, 0x2e
local UP, DOWN = 0xff52, 0xff54
local SEMICOLON = 0x3b
-- Swift 改了 nova_cursor（点击字母或词块）之后发这个键，让树按新光标重画。
local REFRESH = 0xffd1

local function clear(ctx)
    ctx:set_property("nova_pins", "")
    ctx:set_property("nova_pins_end", "")
    ctx:set_property("nova_open_from", "")
    ctx:set_property("nova_focus_next", "")
    ctx:set_property("nova_tree", "")
    ctx:set_property("nova_tree_input", "")
    ctx:set_property("nova_tree_base", "")
    ctx:set_property("nova_tree_base_for", "")
    ctx:set_property("nova_cursor", "")
    ctx:set_property("nova_qp_caret", "")
    ctx:set_property("nova_alt_page", "")
    ctx:set_property("nova_cycle", "")
    ctx:set_property("nova_redecode", "")
    ctx:set_property("nova_resized", "")
    ctx:set_property("nova_merged", "")
    ctx:set_property("nova_replaced", "")
    ctx:set_property("nova_shrunk", "")
    ctx:set_property("nova_bounds_used", "")
    -- 不清的话，下次打出同一串错的编码，没按空格就去算多打、漏打的改法，第一次空格也直接上屏。
    ctx:set_property("nova_fix_full", "")
    ctx:set_property("nova_list", "")
end

-- 没有焦点时翻页是在找树上没有的候选，面板改显示普通列表。第一次按 PageDown 交给 Rime 的话，
-- 它直接翻到第二页，第一页的候选就看不到了；所以第一次只写 nova_list，面板从第一页显示列表。
-- nova_list 记的是打开时的输入，面板和这里都拿它和当前输入比；nova_sentences 重新出候选时清掉它
-- （改了字母、选了一段、移了光标），所以输入没变而候选变了的时候不会留着。
local function list_open(ctx)
    return ctx.input ~= "" and ctx:get_property("nova_list") == ctx.input
end

-- 光标位置，以及是否有焦点（nova_cursor 不为空）。
local function cursor_of(ctx)
    local cursor = tonumber(ctx:get_property("nova_cursor") or "")
    if not cursor then return #ctx.input, false end
    return math.min(math.max(0, cursor), #ctx.input), true
end

-- focused=false 时回到末尾、没有焦点。移动光标时备选回到第一页。
-- 全拼停在音节中间的拼音光标（nova_qp_caret，见 nova_quanpin）不再作数，由 nova_quanpin 按新光标重算。
local function set_cursor(ctx, cursor, focused)
    ctx:set_property("nova_qp_caret", "")
    if focused == false or (focused == nil and cursor >= #ctx.input) then
        ctx:set_property("nova_cursor", "")
    else
        ctx:set_property("nova_cursor", tostring(math.min(math.max(0, cursor), #ctx.input)))
    end
    ctx:set_property("nova_alt_page", "")
end

-- 学词用的两份记录，每行 `起:止:这段的键:其余`，起止和块的 from/to 一样，键是记下时这一段的输入（带辅助码）：
--   nova_replaced  用户选词、↓/↑ 换词时整块换掉的范围，其余是 `原来显示的字<Tab>换上的字`，见 note_choice；
--   nova_shrunk    [ 留下的部分（树上标成选过，但不是用户选的字），其余是留下的字，见 shrink。
-- 输入改了字母时跟固定段一样平移、和改动重叠的作废（shift_properties）；在末尾打字、退格走不到那里，
-- 所以用的时候还要拿键和现在的输入对一遍，对不上的不算。clear() 里清掉。
local function parse_records(value)
    local list = {}
    for from, to, keys, rest in (value or ""):gmatch("(%d+):(%d+):([^:\n]*):([^\n]*)\n") do
        list[#list + 1] = { from = tonumber(from), to = tonumber(to), keys = keys, rest = rest }
    end
    return list
end

local function set_records(ctx, name, list)
    local lines = {}
    for _, record in ipairs(list) do
        lines[#lines + 1] = string.format("%d:%d:%s:%s\n", record.from, record.to, record.keys, record.rest)
    end
    ctx:set_property(name, table.concat(lines))
end

-- 输入在 at 处删去 removed 个字母、插入 inserted 个字母后，固定段和上一次的树跟着平移：
-- 整段在改动前的不动，整段在改动后的跟着移，和改动重叠的作废（它的按键变了）。
-- 在段的末尾插入大写辅助码（aux）也算改这段：用户是要用辅助码重新筛选这个字。
local function shift_range(from, to, at, removed, inserted, aux)
    if to < at or (to == at and not aux) then return from, to end
    if from >= at + removed and (removed > 0 or from >= at) then
        return from + inserted - removed, to + inserted - removed
    end
    return nil
end

local function shift_properties(ctx, at, removed, inserted, aux, tail_only)
    local delta = inserted - removed
    local pins = {}
    for from, to, rest in (ctx:get_property("nova_pins") or ""):gmatch("(%d+):(%d+):([^\n]*)\n") do
        local a, b = shift_range(tonumber(from), tonumber(to), at, removed, inserted, aux)
        if a then pins[#pins + 1] = string.format("%d:%d:%s\n", a, b, rest) end
    end
    ctx:set_property("nova_pins", table.concat(pins))
    local open_end = tonumber(ctx:get_property("nova_pins_end") or "")
    if open_end then ctx:set_property("nova_pins_end", tostring(open_end > at and math.max(at, open_end + delta) or open_end)) end
    -- nova_tree_base 是末尾单键简拼猜字之前的树（见 nova_sentences.build_tree），和树一样平移。
    for _, name in ipairs({ "nova_tree", "nova_tree_base" }) do
        local lines = {}
        for line in (ctx:get_property(name) or ""):gmatch("[^\n]+") do
            local flags, from, to, rest = line:match("^([^\t]*)\t(%d+)\t(%d+)\t(.*)$")
            if flags then
                local a, b = shift_range(tonumber(from), tonumber(to), at, removed, inserted, aux)
                if a then lines[#lines + 1] = string.format("%s\t%d\t%d\t%s", flags, a, b, rest) end
            end
        end
        if name == "nova_tree" or (ctx:get_property(name) or "") ~= "" then
            ctx:set_property(name, table.concat(lines, "\n"))
        end
    end
    ctx:set_property("nova_tree_input", "")
    -- 中间的字母改了，伸缩时定的边界不再作数，并出来的块也不再作数。
    -- 只改了末尾单键简拼那个键（tail_only）时不算：和在末尾接着打字一样，前面的都不动。
    if not tail_only then
        ctx:set_property("nova_resized", "")
        ctx:set_property("nova_merged", "")
    end
    -- 换词记录和 [ 留下的部分跟固定段一样：在改动前后的平移，和改动重叠的作废（在末尾补辅助码也算改了这段）。
    for _, name in ipairs({ "nova_replaced", "nova_shrunk" }) do
        local list = {}
        for _, record in ipairs(parse_records(ctx:get_property(name))) do
            local a, b = shift_range(record.from, record.to, at, removed, inserted, aux)
            if a then
                record.from, record.to = a, b
                list[#list + 1] = record
            end
        end
        set_records(ctx, name, list)
    end
end

-- 退格、Delete 删空了当前分句：只清这一句。ctx:clear() 连标点暂存的前文（nova_pending_prefix）一起清，
-- 打错一个字母退格就丢掉前面整段（nova-windows#37）。有暂存时只把输入置空，前文和暂存的撤回记录都留着，
-- 再退格由 nova_pending_punctuation 撤回上一次暂存；没有暂存时照旧 ctx:clear()，和不开插件时一样。
local function clear_clause(ctx)
    if (ctx:get_property("nova_pending_prefix") or "") ~= "" then
        ctx.input = ""
    else
        ctx:clear()
    end
end

-- 在光标处插入 text，或删去光标前（before=true）/后的一个字母。只处理光标不在末尾的情形。
local function insert_at_cursor(ctx, text)
    local input, cursor = ctx.input, cursor_of(ctx)
    shift_properties(ctx, cursor, 0, 1, text:match("^[A-Z]$") ~= nil)
    ctx:set_property("nova_cursor", tostring(cursor + 1))
    ctx:set_property("nova_qp_caret", "")
    ctx:set_property("nova_alt_page", "")
    ctx.input = input:sub(1, cursor) .. text .. input:sub(cursor + 1)
end

local function delete_at_cursor(ctx, before)
    local input, cursor = ctx.input, cursor_of(ctx)
    local at = before and cursor - 1 or cursor
    if at < 0 or at >= #input then return end
    shift_properties(ctx, at, 1, 0)
    ctx:set_property("nova_cursor", tostring(at))
    ctx:set_property("nova_qp_caret", "")
    ctx:set_property("nova_alt_page", "")
    if #input == 1 then clear_clause(ctx) return end
    ctx.input = input:sub(1, at) .. input:sub(at + 2)
end

-- 全拼（nova_quanpin）用：输入在 at 处的 removed 个字母换成 text，固定段和树照上面平移。光标由调用方设。
local function replace_input(ctx, at, removed, text, aux, tail_only)
    local input = ctx.input
    shift_properties(ctx, at, removed, #text, aux, tail_only)
    ctx.input = input:sub(1, at) .. text .. input:sub(at + removed + 1)
end

local learn_commit  -- 定义在 parse_tree 后面

local function init(env)
    local ctx = env.engine.context
    env.enabled = env.engine.schema.config:get_bool("nova_tree/enabled") or false
    -- 老用户第一次用上 nova_learned 时把 nova_picked.txt 里的词迁过来（只跑一次，见 nova_learn 的 migrate）。
    -- 出错不能影响打字。
    local migrated, err = pcall(function()
        local moved, skipped = learn.migrate()
        if moved then
            log.info(string.format("nova_tree_keys: nova_picked.txt 迁进 nova_learned.txt %d 个，%d 个推不出编码没迁",
                                   moved, skipped))
        end
    end)
    if not migrated then log.error("nova_tree_keys: " .. tostring(err)) end
    env.commit = ctx.commit_notifier:connect(function(c)
        -- 学边界、学词两组各自出错时打日志、不往外抛（nova_learn_policy 的 guard）；这里兜住组装事件时出的错。
        -- 标点暂存（nova_pending_punctuation）：已暂存的前文上屏时一起带出，不重复学。
        local text = c:get_commit_text():sub(#c:get_property("nova_pending_prefix") + 1)
        local learned, err = pcall(learn_commit, env, c, text)
        if not learned then log.error("nova_tree_keys: " .. tostring(err)) end
        clear(c)
    end)
    env.update = ctx.update_notifier:connect(function(c)
        if c.input == "" then clear(c) end
    end)
end

local function fini(env)
    env.commit:disconnect()
    env.update:disconnect()
end

local function before_separator(value)
    return (value:gsub("\31.*", ""))
end

local function parse_tree(tree)
    local blocks, focus = {}, nil
    for line in tree:gmatch("[^\n]+") do
        local fields = {}
        for value in line:gmatch("[^\t]+") do fields[#fields + 1] = value end
        local head_flags = fields[1]:match("^[^a]*") or ""
        local block = { chosen = fields[1]:sub(1, 1) == "1",
                        aux = fields[4] ~= nil and fields[4]:gsub("V", ""):find("%u") ~= nil,
                        typo = head_flags:find("t", 1, true) ~= nil,
                        english = head_flags:find("e", 1, true) ~= nil,
                        overview = fields[1]:find("o", 1, true) ~= nil,
                        from = tonumber(fields[2]), to = tonumber(fields[3]),
                        text = before_separator(fields[5]), alts = {} }
        for i = 6, #fields do
            local text, _, to, from, code = fields[i]:match("^([^\31]*)\31([^\31]*)\31(%d+)\31?(%d*)\31?(%l*)")
            block.alts[#block.alts + 1] = { text = text, to = tonumber(to), from = tonumber(from),
                                            code = code ~= "" and code or nil }
        end
        blocks[#blocks + 1] = block
        if fields[1]:find("f", 1, true) then focus = #blocks end
    end
    return blocks, focus
end

local block_marks  -- 定义在 block_chars 后面

-- 上屏时的事件记录（nova_learn_policy 的 commit，字段见它的文件头）：上屏的文字、这一段的输入、词块树、
-- nova_resized（这次用 [ ] 定过的边界，`字节偏移:到边界后一个音节为止的输入` 每行一个）、
-- nova_bounds_used（nova_sentences 这次对上的学过的条目，`字节偏移:左编码:右编码` 每行一个）。
-- 每块另带 kept（[ 留下的，nova_shrunk）和 replaced（选词时整块换掉的原字，nova_replaced），见 block_marks。
-- 没有段时 input 是 nil，也不读树。
local function commit_event(ctx, text)
    local event = { kind = "commit", text = text, blocks = {}, resized = {}, used = {} }
    for pos, prefix in (ctx:get_property("nova_resized") or ""):gmatch("(%d+):([^\n]*)\n") do
        event.resized[#event.resized + 1] = { at = tonumber(pos), prefix = prefix }
    end
    for pos, left, right in (ctx:get_property("nova_bounds_used") or ""):gmatch("(%d+):(%l+):(%l+)\n") do
        event.used[#event.used + 1] = { at = tonumber(pos), left = left, right = right }
    end
    local seg = ctx.composition:back()
    if not seg then return event end
    local input = ctx.input:sub(seg._start + 1, seg._end)
    event.input = input
    local marks = block_marks(ctx, input)
    for _, block in ipairs((parse_tree(ctx:get_property("nova_tree") or ""))) do
        -- 空格上屏时先退掉了末尾的字母（半个音节、打错键的尾巴），树上落到这一段外面的块不算。
        if block.to <= #input then
            local kept, replaced = marks(block)
            event.blocks[#event.blocks + 1] = { code = policy.code_of(input, block.from, block.to), text = block.text,
                                                from = block.from, to = block.to,
                                                chosen = block.chosen, aux = block.aux, typo = block.typo,
                                                kept = kept, replaced = replaced }
        end
    end
    return event
end

-- 上屏时学边界和词，见 nova_learn_policy 的 learn_bounds、learn_words。
function learn_commit(env, ctx, text)
    learn.run(env, policy.decide(commit_event(ctx, text), learn.state))
end

-- ] 并出来的块（nova_merged，每行 `from:to`，坐标和块的 from/to 一样）。
local function merged_ranges(ctx)
    local list = {}
    for from, to in (ctx:get_property("nova_merged") or ""):gmatch("(%d+):(%d+)\n") do
        list[#list + 1] = { tonumber(from), tonumber(to) }
    end
    return list
end

local function set_merged(ctx, list)
    local lines = {}
    for _, range in ipairs(list) do lines[#lines + 1] = range[1] .. ":" .. range[2] .. "\n" end
    ctx:set_property("nova_merged", table.concat(lines))
end

-- 去掉和 [from, to) 重叠的记录：这一带的块被改动了，旧记录以后不能碰巧又对上某个块。
local function merged_without(ctx, from, to)
    local list = {}
    for _, range in ipairs(merged_ranges(ctx)) do
        if not (range[1] < to and from < range[2]) then list[#list + 1] = range end
    end
    return list
end

-- 整段换备选上屏的事件记录（nova_learn_policy 的 alternative）：上屏时的那些（树和边界，不走 ctx:select 时照它学），
-- 加上整段输入的编码、是不是用户选的（chosen）和整段原来显示的字（replaced_text）。
local function alternative_event(ctx, seg, text, replaced_text, chosen)
    local event = commit_event(ctx, text)
    local input = ctx.input:sub(seg._start + 1, seg._end)
    event.kind = "alternative"
    event.code = policy.code_of(input, 0, #input)
    event.chosen = chosen == true
    event.replaced = replaced_text
    return event
end

-- 走 ctx:select 由 librime 上屏；菜单里找不到（被 max_homophones 截掉）时直接上屏。
-- 备选盖住整段输入时（like 选「立刻」换掉「李克」），树上没有选过的块，learn_words 记不到：这个词
-- （2 个音节起）在这里记成学到的词（nova_learned）。nova_lm_filter 不改这些词（nova-macos#19），下次直接出。
-- chosen：用户选的备选（选词）；空格上屏的两条路（commit_before_pending、commit_with_raw_tail）不是用户选的，整段文字不学。
-- 学什么、走不走 ctx:select 由 nova_learn_policy 定（见它的 alternative）；没走 ctx:select 时这里自己上屏。
-- 学词出错（存储写入抛错，组装事件出错）时打日志，这次上屏照常完成，不往按键处理外抛。
-- 自己 commit_text 时不经过上屏通知，上屏后退格作废（nova_undo）的那一笔在这里记。
-- 用户选的备选（chosen）在上屏的这段时间里写在 nova_lm_chosen：GPT-2 插件在上屏通知里据此把整段当作用户明确选过的
-- （它的复制加分、个人记忆只记用户明确选过的词表外散字，见 nova-lm/nova_lm.cc），上屏以后清掉。
local function commit_alternative(env, seg, text, replaced_text, chosen)
    local ctx = env.engine.context
    local result = learn.result()
    if chosen then ctx:set_property("nova_lm_chosen", text) end
    local ok, err = pcall(function()
        local actions = policy.decide(alternative_event(ctx, seg, text, replaced_text, chosen), learn.state)
        learn.run(env, actions, seg, result)
    end)
    if chosen then ctx:set_property("nova_lm_chosen", "") end
    if not ok then log.error("nova_tree_keys: " .. tostring(err)) end
    -- 已经走了 ctx:select（librime 上屏了）就不再上屏；select 半路出错时看输入还在不在。
    if result.selected or (result.selecting and not ctx:is_composing()) then return end
    undo.committed()
    env.engine:commit_text(text)
    ctx:clear()
end

local function pin_line(input, from, to, kind, text)
    return string.format("%d:%d:%s:%s:%s\n", from, to, input:sub(from + 1, to), kind, text)
end

-- 数字键对应的块和备选。
local function find_choice(blocks, focus, label)
    if focus then return blocks[focus], blocks[focus].alts[label] end
    local count = 0
    for _, block in ipairs(blocks) do
        if block.overview then
            if label <= count + #block.alts then return block, block.alts[label - count] end
            count = count + #block.alts
        end
    end
end

-- 段内每个音节的起止，和 nova_sentences 的 syllables 同一套切法。
-- 全拼末尾 1 字节的待定音节不算进来：伸缩、删词、block_chars 在这些块上安全地不生效。
-- 2 字节的补全猜测是确定的音节，照常参与。
local function syllable_ranges(input)
    local ranges, pos = {}, 1
    while pos <= #input do
        local token = input:match("^[a-z][a-z][A-Z]?[A-Z]?", pos) or input:match("^[a-z]" .. WILDCARD, pos)
        if not token then break end
        ranges[#ranges + 1] = { pos - 1, pos - 1 + #token }
        pos = pos + #token
    end
    return ranges
end

-- 块里 [from, to) 这几个音节对应的字。
local function block_chars(input, block, from, to)
    local index, first, last = 0, nil, nil
    for _, range in ipairs(syllable_ranges(input)) do
        if range[1] >= block.from and range[2] <= block.to then
            index = index + 1
            if range[1] >= from and range[2] <= to then
                first = first or index
                last = index
            end
        end
    end
    if not first then return nil end
    local a, b = utf8.offset(block.text, first), utf8.offset(block.text, last + 1)
    return a and b and block.text:sub(a, b - 1) or nil
end

-- 树上 [from, to) 这几个音节现在显示的字（可以跨几块、从块中间开始）；有音节取不出字时返回 nil。
local function shown_over(input, blocks, from, to)
    local parts = {}
    for _, range in ipairs(syllable_ranges(input)) do
        if range[1] >= from and range[2] <= to then
            local char
            for _, block in ipairs(blocks) do
                if range[1] >= block.from and range[2] <= block.to then
                    char = block_chars(input, block, range[1], range[2])
                    break
                end
            end
            if not char then return nil end
            parts[#parts + 1] = char
        end
    end
    if #parts == 0 then return nil end
    return table.concat(parts)
end

-- 换词记录（nova_replaced）里 `原来显示的字<Tab>换上的字`。
local function replaced_texts(record)
    return record.rest:match("^([^\t]*)\t(.*)$")
end

-- 去掉和 [from, to) 重叠的换词记录：这一带的块变了，原来换的那个范围不在了。
local function replaced_without(list, from, to)
    local out = {}
    for _, record in ipairs(list) do
        if not (record.from < to and from < record.to) then out[#out + 1] = record end
    end
    return out
end

-- 去掉 [ 留下的部分（nova_shrunk）和 [from, to) 重叠的那一段：用户在这里选了字、按了 ] 或者这里重新解码了。
-- 记录两头没碰到的音节仍算 [ 留下的，字照记录里的取；键和现在的输入对不上的记录整条去掉。
local function shrunk_without(input, list, from, to)
    local out = {}
    for _, record in ipairs(list) do
        if not (record.from < to and from < record.to) then
            out[#out + 1] = record
        elseif input:sub(record.from + 1, record.to) == record.keys then
            local whole = { from = record.from, to = record.to, text = record.rest }
            for _, part in ipairs({ { record.from, math.min(from, record.to) }, { math.max(to, record.from), record.to } }) do
                local text = part[1] < part[2] and block_chars(input, whole, part[1], part[2])
                if text then
                    out[#out + 1] = { from = part[1], to = part[2], keys = input:sub(part[1] + 1, part[2]), rest = text }
                end
            end
        end
    end
    return out
end

-- [from, to) 原来显示的字：blocks 是选之前的树。同一范围连着换时（记录的键对得上、记录里换上的字就是现在显示的）
-- 取记录里最早的原字。读不出来时是 ""（当作换过、原字不明：不退回）。
local function original_of(input, blocks, from, to, replaced)
    local keys, shown = input:sub(from + 1, to), shown_over(input, blocks, from, to)
    for _, record in ipairs(replaced) do
        local was, now = replaced_texts(record)
        if record.from == from and record.to == to and record.keys == keys and now == shown then return was end
    end
    return shown or ""
end

-- 用户在 [from, to) 选了 text（选词、↓/↑ 换词），blocks 是选之前的树，replaced、shrunk 是选之前的两份记录：
-- nova_replaced 记下这个范围原来显示的字，换回原字就去掉，和这个范围重叠的别的记录作废；上屏时
-- nova_learn_policy 据此定要不要把原字标成被退回（规则 5）。选词当下不退回。
-- nova_shrunk 里和它重叠的部分不再算 [ 留下的：用户在上面选了字，算选过（规则 2）。
local function note_choice(ctx, input, blocks, from, to, text, replaced, shrunk)
    local original = original_of(input, blocks, from, to, replaced)
    local list = replaced_without(replaced, from, to)
    if original ~= text then
        list[#list + 1] = { from = from, to = to, keys = input:sub(from + 1, to), rest = original .. "\t" .. text }
    end
    set_records(ctx, "nova_replaced", list)
    set_records(ctx, "nova_shrunk", shrunk_without(input, shrunk, from, to))
end

-- 上屏时每块的 kept、replaced（nova_learn_policy 的 commit 事件）。键和现在的输入对不上的记录不算。
--   kept：有一段 [ 留下的部分盖住这块，记录里对应的字和这块显示的一样；
--   replaced：有一条换词记录正好是这块的范围，记录里换上的字就是这块显示的（上屏时显示的仍是新字），取它的原字。
function block_marks(ctx, input)
    local function current(name)
        local list = {}
        for _, record in ipairs(parse_records(ctx:get_property(name))) do
            if input:sub(record.from + 1, record.to) == record.keys then list[#list + 1] = record end
        end
        return list
    end
    local shrunk, replaced = current("nova_shrunk"), current("nova_replaced")
    return function(block)
        local kept, original = false, nil
        for _, record in ipairs(shrunk) do
            if record.from <= block.from and block.to <= record.to
                and block_chars(input, { from = record.from, to = record.to, text = record.rest }, block.from, block.to) == block.text then
                kept = true
            end
        end
        for _, record in ipairs(replaced) do
            local was, now = replaced_texts(record)
            if record.from == block.from and record.to == block.to and now == block.text then original = was end
        end
        return kept, original
    end
end

-- 选词当下换词的事件记录（nova_learn_policy 的 replace）：被换的块和换上的备选（from 是备选实际的起点）。
local function replace_event(input, chosen, from, alt)
    return { kind = "replace",
             old = { code = policy.code_of(input, chosen.from, chosen.to), text = chosen.text,
                     from = chosen.from, to = chosen.to },
             new = { text = alt.text, from = from, to = alt.to } }
end

local function choose(env, seg, blocks, chosen, alt)
    local ctx = env.engine.context
    -- 打错键的备选带着改好的编码：换掉这一段输入，整段重新解码。
    if alt.code then
        local before, after = ctx.input:sub(1, seg._start), ctx.input:sub(seg._end + 1)
        clear(ctx)
        ctx.input = before .. alt.code .. after
        ctx.caret_pos = #before + #alt.code
        return
    end
    local input = ctx.input:sub(seg._start + 1, seg._end)
    -- 单字备选从块中间开始，只换光标处这个字。
    local from = alt.from or chosen.from
    local replaced = parse_records(ctx:get_property("nova_replaced"))
    if from == 0 and alt.to == #input then
        -- 被换掉的是整段原来显示的字，树上几块都一样（规则 4）。
        commit_alternative(env, seg, alt.text, original_of(input, blocks, 0, #input, replaced), true)
        return
    end
    -- 选词当下不退回（nova_learn_policy 的 replace 什么都不做）：换掉的原字记进 nova_replaced，上屏时再看，见 note_choice。
    learn.run(env, policy.decide(replace_event(input, chosen, from, alt), learn.state))
    note_choice(ctx, input, blocks, from, alt.to, alt.text, replaced, parse_records(ctx:get_property("nova_shrunk")))
    local pins = { pin_line(input, from, alt.to, "h", alt.text) }
    for _, block in ipairs(blocks) do
        if block.to <= from or ((block.chosen or block.english) and block.from >= alt.to) then
            pins[#pins + 1] = pin_line(input, block.from, block.to,
                (block.chosen or block.english) and "h" or "s", block.text)
        end
    end
    -- 同一个词里在它前面的字原样保留，词从这里拆开；后面的字跟着重新解码。
    if alt.from then
        local before = block_chars(input, chosen, chosen.from, from)
        if before then pins[#pins + 1] = pin_line(input, chosen.from, from, chosen.chosen and "h" or "s", before) end
    end
    ctx:set_property("nova_pins", table.concat(pins))
    ctx:set_property("nova_pins_end", tostring(#input))
    ctx:set_property("nova_open_from", from .. ":" .. ctx.input)
    ctx:set_property("nova_alt_page", "")
    ctx:set_property("nova_cycle", "")
    ctx:set_property("nova_redecode", "")
    -- 聚焦时选了整块（或更长的词）：焦点挪到右边下一块，和按一次 Tab 一样，接着改下一块；选的是最后一块才退出焦点。
    -- 后面的块跟着重新解码，边界要等树出来才知道：先把光标放进下一块的第一个字母，nova_focus_next 记下下一块的起点，
    -- nova_sentences 出树时按新树把光标挪到那块末尾（整块选中）。
    -- 只换了块里的一个字（或块开头的短词）时留在这块，用户多半还要看同一个词里别的字。
    local inner = alt.to <= chosen.to and not (from == chosen.from and alt.to == chosen.to)
    if not inner and select(2, cursor_of(ctx)) then
        if alt.to < #input then
            ctx:set_property("nova_focus_next", (seg._start + alt.to) .. ":" .. ctx.input)
            set_cursor(ctx, seg._start + alt.to + 1, true)
        else
            set_cursor(ctx, #ctx.input, false)
        end
    end
    ctx:refresh_non_confirmed_composition()
end

-- 按音节跳（默认 Option/Ctrl+←/→，见 nova_hotkeys）：光标移到上一个/下一个音节边界，规则和逐个字母移动一样：
-- 没有焦点时往左从末尾算、往右不动；往右到末尾时焦点留在最后一块，再往右取消焦点。
-- 全拼、别家双拼由 nova_quanpin 按拼音的音节处理，走不到这里。
local function move_syllable(ctx, step)
    local cursor, focused = cursor_of(ctx)
    local inside = cursor < #ctx.input
    local list = { 0 }
    for _, range in ipairs(syllable_ranges(ctx.input)) do list[#list + 1] = range[2] end
    list[#list + 1] = #ctx.input
    if step < 0 then
        local from, target = focused and cursor or #ctx.input, 0
        for i = #list, 1, -1 do if list[i] < from then target = list[i] break end end
        set_cursor(ctx, target, true)
    else
        if not focused then return end
        local target
        for _, b in ipairs(list) do if b > cursor then target = b break end end
        if not target or (target >= #ctx.input and not inside) then set_cursor(ctx, #ctx.input, false)
        else set_cursor(ctx, target, true) end
    end
    ctx:refresh_non_confirmed_composition()
end

-- 换焦点词块（默认 Tab/Shift+Tab，见 nova_hotkeys）：跳到上一个/下一个词块的末尾。没有焦点时从挂着候选列的块
-- （标记 o）起跳，往右到它右边一块、往左到它左边一块，到头时停在两端；没有候选列时往左到最后一块、往右到第一块。
-- 不循环：最后一块再按 Tab、第一块再按 Shift+Tab 都停在原地。回到句尾用 End（或选词、接着打字）。
local function jump_block(ctx, blocks, step)
    local cursor, focused = cursor_of(ctx)
    if not focused then
        local target = step < 0 and #blocks or 1
        for i, block in ipairs(blocks) do
            if block.overview then target = math.min(math.max(i + step, 1), #blocks) break end
        end
        if blocks[target] then set_cursor(ctx, blocks[target].to, true) end
    else
        local target
        for i = 1, #blocks do
            local to = blocks[step > 0 and i or #blocks + 1 - i].to
            if (step > 0 and to > cursor) or (step < 0 and to < cursor) then target = to break end
        end
        if target then set_cursor(ctx, target, true) end
    end
    ctx:refresh_non_confirmed_composition()
end

-- ↓/↑：把焦点词直接换成下一个/上一个备选。第一次按时记下焦点词的全部备选（nova_focus_alts，
-- nova_sentences 写的）和其他词当时的样子，之后都按这份记录换：列表不会因为换了词而变，
-- 第 0 项是原来的词。光标或输入变了就重新开始。
--   nova_cycle：`序号:光标:输入`；nova_cycle_alts：`起:止:文字` 每行一个；
--   nova_cycle_base：其他词的固定段；nova_cycle_orig：原来的词 `起:止:h|s:文字`；
--   nova_cycle_replaced、nova_cycle_shrunk：开始时的 nova_replaced、nova_shrunk。换成别的词等于在这个范围选词，
--   照开始时的样子记（note_choice）；回到原来的词时照原样放回。
local function cycle(env, seg, blocks, focus, step)
    local ctx = env.engine.context
    local input = ctx.input:sub(seg._start + 1, seg._end)
    local signature = cursor_of(ctx) .. ":" .. ctx.input
    local index, saved = (ctx:get_property("nova_cycle") or ""):match("^(%d+):(.*)$")
    if saved ~= signature then
        local block = blocks[focus]
        local alts = ctx:get_property("nova_focus_alts") or ""
        if not block or alts == "" then return end
        local base = {}
        for i, other in ipairs(blocks) do
            if i ~= focus then
                base[#base + 1] = pin_line(input, other.from, other.to,
                    (other.chosen or other.english) and "h" or "s", other.text)
            end
        end
        ctx:set_property("nova_cycle_base", table.concat(base))
        ctx:set_property("nova_cycle_alts", alts)
        ctx:set_property("nova_cycle_orig", string.format("%d:%d:%s:%s", block.from, block.to, block.chosen and "h" or "s", block.text))
        ctx:set_property("nova_cycle_replaced", ctx:get_property("nova_replaced") or "")
        ctx:set_property("nova_cycle_shrunk", ctx:get_property("nova_shrunk") or "")
        index = 0
    end
    local list = {}
    for from, to, text in (ctx:get_property("nova_cycle_alts") or ""):gmatch("(%d+):(%d+):([^\n]*)\n") do
        list[#list + 1] = { from = tonumber(from), to = tonumber(to), text = text }
    end
    index = math.min(math.max(tonumber(index) + step, 0), #list)
    local of, ot, kind, otext = (ctx:get_property("nova_cycle_orig") or ""):match("^(%d+):(%d+):([hs]):(.*)$")
    local original = { from = tonumber(of), to = tonumber(ot), text = otext }
    local alt = list[index]
    local low, high = original.from, original.to
    if alt then low, high = math.min(low, alt.from), math.max(high, alt.to) end
    local pins = {}
    -- 前面的词冻结；后面的只留用户选过的，其余跟着换上的词重新解码。换成更长的词时，被它盖住的词让开。
    -- 回到原来的词时其他词全部照原样放回。
    for line, from, to, other in (ctx:get_property("nova_cycle_base") or ""):gmatch("((%d+):(%d+):[^:]*:([hs]):[^\n]*\n)") do
        if tonumber(to) <= low or (tonumber(from) >= high and (other == "h" or not alt)) then
            pins[#pins + 1] = line
        end
    end
    if not alt then
        pins[#pins + 1] = pin_line(input, original.from, original.to, kind, original.text)
    else
        pins[#pins + 1] = pin_line(input, alt.from, alt.to, "h", alt.text)
        -- 只换了词里的一个字时，其他字原样保留。
        if alt.from > original.from then
            local before = block_chars(input, original, original.from, alt.from)
            if before then pins[#pins + 1] = pin_line(input, original.from, alt.from, "s", before) end
        end
    end
    local replaced, shrunk = parse_records(ctx:get_property("nova_cycle_replaced")), parse_records(ctx:get_property("nova_cycle_shrunk"))
    if alt then
        -- 开始换词时的树：原来的词和其他词。
        local before = { original }
        for from, to, text in (ctx:get_property("nova_cycle_base") or ""):gmatch("(%d+):(%d+):[^:]*:[hs]:([^\n]*)\n") do
            before[#before + 1] = { from = tonumber(from), to = tonumber(to), text = text }
        end
        note_choice(ctx, input, before, alt.from, alt.to, alt.text, replaced, shrunk)
    else
        set_records(ctx, "nova_replaced", replaced)
        set_records(ctx, "nova_shrunk", shrunk)
    end
    ctx:set_property("nova_pins", table.concat(pins))
    ctx:set_property("nova_pins_end", tostring(#input))
    ctx:set_property("nova_open_from", alt and (low .. ":" .. ctx.input) or "")
    ctx:set_property("nova_cycle", index .. ":" .. signature)
    ctx:set_property("nova_redecode", "")
    ctx:set_property("nova_alt_page", "")
    ctx:refresh_non_confirmed_composition()
end

-- [：焦点块让出最后一个音节，留下的字原样固定（和以词定字一样），光标留在这块上，
-- 可以接着按。让出的音节和右边那块（用户没选过时）一起单独解码，词不越过新边界；
-- 其他块原样冻结。块只剩一个音节时不动。] 走 expand。
local function shrink(env, seg, blocks, focus)
    local ctx = env.engine.context
    local input = ctx.input:sub(seg._start + 1, seg._end)
    local block = blocks[focus]
    if not block or block.english then return end
    local inside = {}
    for _, range in ipairs(syllable_ranges(input)) do
        if range[1] >= block.from and range[2] <= block.to then inside[#inside + 1] = range end
    end
    if #inside < 2 then return end
    local keep_to, neighbor = inside[#inside - 1][2], blocks[focus + 1]
    local low, high = keep_to, (neighbor and not neighbor.chosen and not neighbor.english) and neighbor.to or block.to
    local kept = block_chars(input, block, block.from, keep_to)
    if not kept then return end
    local pins = { pin_line(input, block.from, keep_to, "h", kept) }
    for i, other in ipairs(blocks) do
        if i ~= focus and (other.to <= low or other.from >= high) then
            pins[#pins + 1] = pin_line(input, other.from, other.to,
                (other.chosen or other.english) and "h" or "s", other.text)
        end
    end
    ctx:set_property("nova_pins", table.concat(pins))
    ctx:set_property("nova_pins_end", tostring(#input))
    ctx:set_property("nova_open_from", block.from .. ":" .. ctx.input)
    ctx:set_property("nova_redecode", low .. ":" .. high .. ":" .. ctx.input)
    ctx:set_property("nova_cycle", "")
    -- 这条边界是用户定的，上屏时学，见 learn_bounds。连着按是在挪同一条边界，旧位置作废。
    local resized = {}
    for line, pos in (ctx:get_property("nova_resized") or ""):gmatch("((%d+):[^\n]*\n)") do
        if tonumber(pos) ~= block.to and tonumber(pos) ~= keep_to then resized[#resized + 1] = line end
    end
    resized[#resized + 1] = keep_to .. ":" .. input:sub(1, keep_to + 2) .. "\n"
    ctx:set_property("nova_resized", table.concat(resized))
    -- 在 ] 并出来的块上按 [：留下的部分至少还有两个音节才算词，记录跟着缩短。
    local was_merged = false
    for _, range in ipairs(merged_ranges(ctx)) do
        if range[1] == block.from and range[2] == block.to then was_merged = true end
    end
    local merged = merged_without(ctx, block.from, high)
    if was_merged and #inside - 1 >= 2 then merged[#merged + 1] = { block.from, keep_to } end
    set_merged(ctx, merged)
    -- 留下的部分树上标成选过，但不是用户选的字，上屏时不学词，只学边界（nova_learn_policy 的 kept）。
    -- 之后在上面选了字、按了 ] 或者打了辅助码就不再算，见 note_choice、expand、shift_properties。
    -- 这一带重新解码，和它重叠的旧记录作废；换词记录也作废（换的那个范围变了）。
    local shrunk = shrunk_without(input, parse_records(ctx:get_property("nova_shrunk")), block.from, high)
    shrunk[#shrunk + 1] = { from = block.from, to = keep_to, keys = input:sub(block.from + 1, keep_to), rest = kept }
    set_records(ctx, "nova_shrunk", shrunk)
    set_records(ctx, "nova_replaced", replaced_without(parse_records(ctx:get_property("nova_replaced")), block.from, high))
    set_cursor(ctx, seg._start + keep_to, true)
    ctx:refresh_non_confirmed_composition()
end

-- ]：焦点块往右扩一个音节，把右边那块的第一个音节并进来，合并两块就是在左边那块上按 ]。
-- 新块的字是焦点块现在显示的字加上那个音节现在显示的字，不重新解码（人名一并就被换成别的词）；
-- 右边那块剩下的部分仍是一块，字原样。其他块原样冻结，没有要重新解码的范围。光标留在新块末尾，可以接着按。
-- 焦点是最后一块、右边是打错键的原样字母块、取不出那个音节的字时不动。
local function expand(env, seg, blocks, focus)
    local ctx = env.engine.context
    local input = ctx.input:sub(seg._start + 1, seg._end)
    local block, right = blocks[focus], blocks[focus + 1]
    if not block or block.english or not right or right.typo or right.english then return end
    local first
    for _, range in ipairs(syllable_ranges(input)) do
        if range[1] >= right.from and range[2] <= right.to then first = range break end
    end
    if not first then return end
    local taken = block_chars(input, right, first[1], first[2])
    if not taken then return end
    local rest
    if first[2] < right.to then
        rest = block_chars(input, right, first[2], right.to)
        if not rest then return end
    end
    local pins = { pin_line(input, block.from, first[2], "h", block.text .. taken) }
    if rest then pins[#pins + 1] = pin_line(input, first[2], right.to, right.chosen and "h" or "s", rest) end
    for i, other in ipairs(blocks) do
        if i ~= focus and i ~= focus + 1 then
            pins[#pins + 1] = pin_line(input, other.from, other.to,
                (other.chosen or other.english) and "h" or "s", other.text)
        end
    end
    ctx:set_property("nova_pins", table.concat(pins))
    ctx:set_property("nova_pins_end", tostring(#input))
    ctx:set_property("nova_open_from", "")
    ctx:set_property("nova_redecode", "")
    ctx:set_property("nova_cycle", "")
    -- 边界是用户定的，上屏时学，见 learn_bounds。连着按是在挪同一条边界，旧位置（F 原来的末尾）作废。
    -- 新块是最后一块时右边没有块，改记它的左边界，不然并好的块学不到。
    local edge = first[2] < #input and first[2] or block.from
    local resized = {}
    for line, pos in (ctx:get_property("nova_resized") or ""):gmatch("((%d+):[^\n]*\n)") do
        pos = tonumber(pos)
        if pos ~= block.to and pos ~= first[2] and pos ~= edge then resized[#resized + 1] = line end
    end
    if edge > 0 then resized[#resized + 1] = edge .. ":" .. input:sub(1, edge + 2) .. "\n" end
    ctx:set_property("nova_resized", table.concat(resized))
    -- 新块是 ] 并出来的（nova_merged，学词不看它：并好的块由 nova_sentences 画成选过的，上屏时一次就写，
    -- 见 nova_learn_policy 的 learn_words）。连按 ] 是同一块在变长，旧范围被去掉。
    local merged = merged_without(ctx, block.from, right.to)
    merged[#merged + 1] = { block.from, first[2] }
    set_merged(ctx, merged)
    -- 并出来的块是用户定的，和它重叠的 [ 留下的部分不再算；这两块上的换词记录作废（范围变了）。
    set_records(ctx, "nova_shrunk", shrunk_without(input, parse_records(ctx:get_property("nova_shrunk")), block.from, first[2]))
    set_records(ctx, "nova_replaced", replaced_without(parse_records(ctx:get_property("nova_replaced")), block.from, right.to))
    set_cursor(ctx, seg._start + first[2], true)
    ctx:refresh_non_confirmed_composition()
end

-- 删词的事件记录（nova_learn_policy 的 delete）：整段每个音节的双拼和现在显示的字，要删的块是第 first 到第 last 个音节。
-- 有音节取不出字、这块里没有完整的音节时返回 nil，什么都不删。
local function delete_event(input, blocks, target)
    -- 每个音节的双拼、显示的字，以及它属于哪一块。
    local syllables, first, last = {}, nil, nil
    for _, range in ipairs(syllable_ranges(input)) do
        for _, block in ipairs(blocks) do
            if range[1] >= block.from and range[2] <= block.to then
                local char = block_chars(input, block, range[1], range[2])
                if not char then return nil end
                syllables[#syllables + 1] = { pair = input:sub(range[1] + 1, range[1] + 2), char = char }
                if block == target then
                    first = first or #syllables
                    last = #syllables
                end
            end
        end
    end
    if not first then return nil end
    return { kind = "delete", syllables = syllables, first = first, last = last }
end

-- 删词：把焦点块（没有焦点时是最后一块）的词从学到的词里删掉，这一块当场重新解码。
-- 学到的更长的词如果盖住这一块、文字又和现在显示的一样（学了「范伟根」，块是「范伟」），一起删：
-- 不删的话解码器下次还是用它写出同样的字。词库自带的词删不掉，只是去掉了学到的那份优先。
-- 删哪些由 nova_learn_policy 定（见它的 delete）：nova_learned、nova_bounds、nova_pairs
-- 里只要有一处真删到了东西就重新解码，全都没删到时直接返回。
-- 其他块原样固定；nova_redecode 让这一块单独解码，nova_lm_filter 看到它也不会把删掉的写法带回来。
local function delete_word(env, seg, blocks, focus)
    local ctx = env.engine.context
    local target = blocks[focus or #blocks]
    if not target then return end
    local input = ctx.input:sub(seg._start + 1, seg._end)
    local event = delete_event(input, blocks, target)
    if not event then return end
    local result = learn.run(env, policy.decide(event, learn.state))
    if result.cleared == 0 then return end
    -- 这一块重新解码，上面的换词记录和 [ 留下的部分作废。
    set_records(ctx, "nova_replaced", replaced_without(parse_records(ctx:get_property("nova_replaced")), target.from, target.to))
    set_records(ctx, "nova_shrunk", shrunk_without(input, parse_records(ctx:get_property("nova_shrunk")), target.from, target.to))
    local pins = {}
    for _, block in ipairs(blocks) do
        if block ~= target then
            pins[#pins + 1] = pin_line(input, block.from, block.to, block.chosen and "h" or "s", block.text)
        end
    end
    ctx:set_property("nova_pins", table.concat(pins))
    ctx:set_property("nova_pins_end", tostring(#input))
    ctx:set_property("nova_open_from", target.from .. ":" .. ctx.input)
    ctx:set_property("nova_redecode", target.from .. ":" .. target.to .. ":" .. ctx.input)
    ctx:set_property("nova_cycle", "")
    ctx:set_property("nova_alt_page", "")
    ctx:set_property("nova_flush", "1")
    ctx:refresh_non_confirmed_composition()
end

-- 翻焦点块的备选。页码带着光标和输入，换了位置就回到第一页；页数上限由 nova_sentences 收住。
local function turn_page(ctx, step)
    local cursor = cursor_of(ctx)
    local signature = cursor .. ":" .. ctx.input
    local page, saved = (ctx:get_property("nova_alt_page") or ""):match("^(%d+):(.*)$")
    page = saved == signature and tonumber(page) or 0
    ctx:set_property("nova_alt_page", math.max(0, page + step) .. ":" .. signature)
    ctx:refresh_non_confirmed_composition()
end

-- 没有焦点、挂着候选列（标记 o）时往后翻页翻的是这一列：聚焦这块，显示它的第 1 页。候选列只列
-- COLUMN_ALTS 个，焦点块每页 MAX_ALTS 个（见 nova_sentences），第 1 页已经比列里多。
-- 没有候选列时返回 false，照旧打开整句列表或交给 Rime。
local function page_column(ctx)
    for _, block in ipairs((parse_tree(ctx:get_property("nova_tree") or ""))) do
        if block.overview then
            set_cursor(ctx, block.to, true)
            ctx:refresh_non_confirmed_composition()
            return true
        end
    end
    return false
end

-- 输入末尾没打完的单个字母，没有时返回 nil。和 nova_sentences 的 syllables 同一套切法。
local function pending_letter(input)
    local pos = 1
    while pos <= #input do
        local token = input:match("^[a-z][a-z][A-Z]?[A-Z]?", pos) or input:match("^[a-z]" .. WILDCARD, pos)
        if not token then return input:match("^[a-z]$", pos) end
        pos = pos + #token
    end
end

-- 空格：末尾有半个音节、但树没有覆盖它时（双拼，或全拼树建失败），完整的部分直接上屏，
-- 半个音节留下继续输入。全拼正常时树的首选覆盖整个输入，走不到这里。
-- Rime 默认只确认前面那段、不上屏，后面那个字母自成一段，必须补全它整句才能上屏。
local function commit_before_pending(env, seg)
    local ctx = env.engine.context
    if seg._start ~= 0 or seg.selected_index > 0 then return false end
    local letter = pending_letter(ctx.input:sub(seg._start + 1, seg._end))
    if not letter or #ctx.input < 3 then return false end
    local top = seg.menu:get_candidate_at(0)
    if not top or top._end ~= seg._end - 1 then return false end
    local text = top.text
    ctx:pop_input(1)
    commit_alternative(env, ctx.composition:back(), text)
    ctx:push_input(letter)
    return true
end

-- 空格：有打错键的原样字母块时，首选只到打错的音节前。交给 Rime 的话它只确认这一段、不上屏，
-- 剩下的字母另成一段（o 开头的还会被符号表接走），要再按一次空格。这里一次上屏：前面的字 + 原样的字母。
local function commit_with_raw_tail(env, seg)
    local ctx = env.engine.context
    local top = seg.menu:get_candidate_at(0)
    if not top or top._end >= seg._end then return false end
    local tail, text = ctx.input:sub(top._end + 1), top.text
    ctx:pop_input(#tail)
    commit_alternative(env, ctx.composition:back(), text)
    env.engine:commit_text(tail)
    return true
end

local function is_code_letter(code)
    return (code >= 0x61 and code <= 0x7a) or (code >= 0x41 and code <= 0x5a)
end

local function idle_toggle_allowed(key)
    return (key.keycode >= 0xffbe and key.keycode <= 0xffc9)
        or (key:ctrl() and key:alt())
        or (key:ctrl() and key:shift())
        or (key:alt() and key:shift())
end

-- 编辑动作（nova_hotkeys 的 backspace、delete_char、cancel、kill_line、kill_block、transpose），
-- 给 emacs 键位这类插件绑。退格、Delete、清空补发普通的键，每种打法走自己的那套删法（全拼、别家双拼由
-- nova_quanpin 按拼音字母删，形码由 nova_table 处理）。交换字母、删到末尾、删一个词块在这里只管自然码：
-- 输入就是用户打的字母；全拼、别家双拼由 nova_quanpin 处理，到不了这里。
-- 原来 emacs_editing 预设在输入中接管的键：⌃A ⌃E ⌃B ⌃F ⌃H ⌃D ⌃K ⌃G ⌃P ⌃N ⌃Y ⌃V、⌥V（⌃[ 仍由 default.yaml 当 Esc）。
local FORMER_EMACS_KEY = { ["a" .. string.byte("v")] = true }
for c in ("aebfhdkgpnyv"):gmatch(".") do FORMER_EMACS_KEY["c" .. string.byte(c)] = true end

local EDIT_KEYS = { backspace = "BackSpace", delete_char = "Delete", cancel = "Escape" }

-- 光标所在的位置（没有焦点时在末尾），按输入里的双拼编码算。
local function edit_position(ctx)
    local cursor, focused = cursor_of(ctx)
    return focused and cursor or #ctx.input
end

-- 把输入在 at 处的 removed 个字母换成 text，光标停在 caret（到了末尾就取消焦点）。
local function splice(ctx, at, removed, text, caret)
    local input = ctx.input
    if removed >= #input and text == "" then clear_clause(ctx) return end
    shift_properties(ctx, at, removed, #text)
    ctx:set_property("nova_qp_caret", "")
    ctx:set_property("nova_alt_page", "")
    local length = #input - removed + #text
    if caret >= length then ctx:set_property("nova_cursor", "")
    else ctx:set_property("nova_cursor", tostring(caret)) end
    ctx.input = input:sub(1, at) .. text .. input:sub(at + removed + 1)
end

local function edit_action(env, action, step)
    local ctx = env.engine.context
    if EDIT_KEYS[action] then
        env.engine:process_key(KeyEvent(EDIT_KEYS[action]))
        return
    end
    local input, pos = ctx.input, edit_position(ctx)
    if action == "transpose" then
        -- 交换光标两侧的字母，光标往后移一个；光标在末尾时交换最后两个字母（同 emacs 的 C-t）。
        local a = pos >= #input and #input - 2 or pos - 1
        if a < 0 or a + 2 > #input then return end
        splice(ctx, a, 2, input:sub(a + 2, a + 2) .. input:sub(a + 1, a + 1), pos >= #input and #input or a + 2)
    elseif action == "kill_line" then
        if pos < #input then splice(ctx, pos, #input - pos, "", pos) end
    elseif action == "kill_block" then
        -- 往前：删到光标前那个词块的开头；往后：删到光标后那个词块的末尾。块的位置是段内偏移。
        local seg = ctx.composition:back()
        local base = seg and seg._start or 0
        for _, block in ipairs((parse_tree(ctx:get_property("nova_tree") or ""))) do
            local from, to = block.from + base, block.to + base
            if step < 0 and from < pos and pos <= to then splice(ctx, from, pos - from, "", from) return end
            if step > 0 and from <= pos and pos < to then splice(ctx, pos, to - pos, "", pos) return end
        end
    end
end

local function func(key, env)
    if not env.enabled or key:release() or key:super() then return 2 end
    local code = key.keycode
    local ctx = env.engine.context
    -- 光标移动、换焦点块、伸缩、模式切换等用哪组键由设置决定。class 是这个键所在的那组键（分没分给动作都有）。
    local action, step, class = hotkeys.action(key, ctx)
    if (action == "toggle_ascii" or action == "toggle_punct" or action == "toggle_full_shape")
        and (ctx:is_composing() or idle_toggle_allowed(key)) then
        if action == "toggle_ascii" then
            ctx:set_option("ascii_mode", not ctx:get_option("ascii_mode"))
            return 1
        end
        if action == "toggle_punct" then
            ctx:set_option("ascii_punct", not ctx:get_option("ascii_punct"))
            return 1
        end
        if action == "toggle_full_shape" then
            ctx:set_option("full_shape", not ctx:get_option("full_shape"))
            return 1
        end
    end
    if ctx.input == "" then return 2 end
    -- 原来 emacs_editing 预设在输入中接管的键（现在由插件 keymap-emacs 提供）：没绑动作时输入中吞掉、不做事，
    -- 和去掉预设前一样不落到应用里（文本框里 ⌃K 删到行尾、终端里 ⌃D 发 EOF，输入串却还在）。
    if not action and FORMER_EMACS_KEY[(key:ctrl() and "c" or "") .. (key:alt() and "a" or "") .. (key:shift() and "s" or "") .. code] then
        return 1
    end
    if ctx:get_property("nova_layout_type") == "table" then return 2 end
    if key:alt() and not class then return 2 end
    if EDIT_KEYS[action] or action == "transpose" or action == "kill_line" or action == "kill_block" then
        edit_action(env, action, step)
        return 1
    end
    -- 删词。显示普通列表时（没有树，或用户在翻页）交给 Rime 自己删高亮的候选。
    if action == "delete_word" or (code == DELETE and (key:ctrl() or key:shift())) then
        local tree = ctx:get_property("nova_tree") or ""
        local seg = ctx.composition:back()
        if tree == "" or not seg or seg.selected_index > 0 or not seg.menu or seg.menu:prepare(1) == 0 or list_open(ctx) then return 2 end
        local blocks, focus = parse_tree(tree)
        -- 删词出错（存储写入抛错）时打日志，不往按键处理外抛。
        local ok, err = pcall(delete_word, env, seg, blocks, focus)
        if not ok then log.error("nova_tree_keys: " .. tostring(err)) end
        return 1
    end
    if key:ctrl() and not class then return 2 end
    -- 回车原样上屏用户打的字母。全拼在引擎里的输入已经换成了双拼码（git 会变成 yi+t），
    -- 直接交给 Rime 的 express_editor 会提交 yit；用户要的是 git。
    -- 别家双拼（小鹤、微软、搜狗）也一样换成了自然码：小鹤 will 在引擎里是 widl（nova-macos#9）。
    -- 没有候选时空格也走这里，不然 Rime 把引擎里的输入当原文上屏。
    -- 自然码打开双拼简拼（sp_abbrev）时也经过 nova_quanpin，单打的声母在引擎里是 lV，同样要上屏打的字母。
    if (code == RETURN or code == SPACE or action == "commit") and (not ctx:get_option("zrm") or (ctx:get_property("nova_qp_raw") or "") ~= "")
        and not ctx:get_option("ascii_mode") then
        local seg = ctx.composition:back()
        local raw = ctx:get_property("nova_qp_raw") or ""
        local empty = seg and (not seg.menu or seg.menu:prepare(1) == 0)
        if seg and seg.selected_index == 0 and not list_open(ctx) and raw ~= "" and raw ~= ctx.input
            and (code == RETURN or empty) then
            env.engine:commit_text(raw)
            ctx:clear()
            return 1
        end
    end
    local cursor, focused = cursor_of(ctx)
    local inside = cursor < #ctx.input
    local plain_edit = not action and not key:ctrl() and not key:alt()
    -- 光标在末尾但焦点在最后一块时，接着打字就是普通输入，先取消焦点。
    if plain_edit and focused and not inside and (is_code_letter(code) or code == BACKSPACE) then
        set_cursor(ctx, cursor, false)
        return 2
    end
    -- 光标在中间时，字母、退格、Delete 改光标处的字母。
    if plain_edit and inside and is_code_letter(code) then insert_at_cursor(ctx, string.char(code)) return 1 end
    if plain_edit and code == BACKSPACE and inside then delete_at_cursor(ctx, true) return 1 end
    if plain_edit and code == DELETE and inside then delete_at_cursor(ctx, false) return 1 end
    if action == "letter" and step < 0 then
        set_cursor(ctx, focused and cursor - 1 or #ctx.input - 1, true) ctx:refresh_non_confirmed_composition() return 1
    end
    if action == "letter" then
        if not focused then return 1 end
        set_cursor(ctx, cursor + 1, cursor + 1 <= #ctx.input and inside) ctx:refresh_non_confirmed_composition() return 1
    end
    if action == "syllable" then move_syllable(ctx, step) return 1 end
    if action == "page" then
        if focused then
            turn_page(ctx, step < 0 and -1 or 1)
            return 1
        end
        if step > 0 and page_column(ctx) then return 1 end
        return 2
    end
    if action == "select_char" then
        local seg = ctx.composition:back()
        local tree = ctx:get_property("nova_tree") or ""
        local text = nil
        if focused and tree ~= "" and not list_open(ctx) and seg and seg.selected_index == 0 then
            local blocks, focus = parse_tree(tree)
            if focus and blocks[focus] then text = blocks[focus].text end
        end
        if not text and seg then
            local idx = seg.selected_index or 0
            if seg.menu:prepare(idx + 1) > idx then
                local cand = seg.menu:get_candidate_at(idx)
                text = cand and cand.text
            end
        end
        if text and text ~= "" then
            local ch
            if step < 0 then
                local next_off = utf8.offset(text, 2)
                ch = next_off and text:sub(1, next_off - 1) or text
            else
                local last_off = utf8.offset(text, -1)
                ch = last_off and text:sub(last_off) or text
            end
            if ch and ch ~= "" then
                env.engine:commit_text(ch)
                ctx:clear()
                return 1
            end
        end
        return 2
    end
    if code == HOME or action == "home" then set_cursor(ctx, 0, true) ctx:refresh_non_confirmed_composition() return 1 end
    if code == END or action == "end" then set_cursor(ctx, #ctx.input, false) ctx:refresh_non_confirmed_composition() return 1 end
    if code == REFRESH then ctx:refresh_non_confirmed_composition() return 1 end
    -- , . 分给了伸缩时不再翻页（-/= 照常翻）。
    local page_key = code == PAGE_UP or code == PAGE_DOWN or ((code == COMMA or code == PERIOD) and action ~= "resize")
    if focused and page_key then
        turn_page(ctx, (code == PAGE_UP or code == COMMA) and -1 or 1)
        return 1
    end
    if code == PAGE_UP or code == PAGE_DOWN then
        -- 树正显示着（有树、有候选、还在第一页第一项）才接：PageDown 打开列表，列表第一页上 PageUp 关掉。
        if (ctx:get_property("nova_tree") or "") == "" then return 2 end
        local seg = ctx.composition:back()
        if seg.selected_index > 0 or seg.menu:prepare(1) == 0 then return 2 end
        local open = list_open(ctx)
        if (code == PAGE_DOWN) == open then return 2 end
        if code == PAGE_DOWN and page_column(ctx) then return 1 end
        ctx:set_property("nova_list", open and "" or ctx.input)
        return 1
    end
    local is_commit = code == SPACE or action == "commit"
    local is_digit = (code >= 0x31 and code <= 0x39) or code == SEMICOLON or (action == "select_num" and step >= 1 and step <= 9)
    local is_cycle = focused and (code == UP or code == DOWN or action == "cycle_alt")
    local is_resize = focused and action == "resize"
    local is_focus = action == "focus"
    if not is_digit and not is_cycle and not is_resize and not is_focus and not is_commit then
        -- 方向键、Tab 输入中都吞掉（没分给动作的也是），不让应用挪光标、插入制表符。
        -- 没有焦点时 [ ] , . 照常是标点。
        if class and class ~= "brackets" and class ~= "comma" then return 1 end
        return 2
    end
    local tree = ctx:get_property("nova_tree") or ""
    if tree == "" then
        if action == "commit" then
            if focused then set_cursor(ctx, #ctx.input, false) end
            ctx:commit()
            return 1
        end
        return is_focus and 1 or 2
    end
    -- 用户翻页或移动高亮后，面板显示的是普通列表，按键归列表。
    local seg = ctx.composition:back()
    if seg.selected_index > 0 then
        if action == "commit" then
            ctx:commit()
            return 1
        end
        return 2
    end
    -- 菜单空时过滤器没有运行，属性里还是上一次的树。
    if seg.menu:prepare(1) == 0 then
        if action == "commit" then
            ctx:commit()
            return 1
        end
        return 2
    end
    -- 列表刚打开、还停在第一项时也一样；空格/commit 除外，高亮的就是首选整句，照常由这里上屏。
    if not is_commit and list_open(ctx) then return 2 end
    if is_commit then
        -- 有打错键的原样字母块（标记 t）：第一次空格不上屏，先把多打、漏打的改法也算出来列成备选；
        -- 再按一次空格原样上屏，见 commit_with_raw_tail。
        local has_typo = false
        for line in tree:gmatch("[^\n]+") do
            local flags = line:match("^[^\t]*")
            local head = flags:match("^[^a]*")
            if head:find("t", 1, true) then has_typo = true break end
        end
        if has_typo and ctx:get_property("nova_fix_full") ~= ctx.input then
            if focused then set_cursor(ctx, #ctx.input, false) end
            ctx:set_property("nova_fix_full", ctx.input)
            ctx:refresh_non_confirmed_composition()
            return 1
        end
        -- 空格上屏整句：光标回到末尾，首选本来就覆盖整句。
        if focused then set_cursor(ctx, #ctx.input, false) end
        if has_typo and commit_with_raw_tail(env, seg) then return 1 end
        if commit_before_pending(env, seg) then return 1 end
        if action == "commit" then
            ctx:commit()
            return 1
        end
        return 2
    end
    local blocks, focus = parse_tree(tree)
    if is_cycle then
        if focus then
            local dir = action == "cycle_alt" and (step < 0 and -1 or 1) or (code == DOWN and 1 or -1)
            cycle(env, seg, blocks, focus, dir)
        end
        return 1
    end
    if is_resize then
        if focus then
            if step < 0 then shrink(env, seg, blocks, focus) else expand(env, seg, blocks, focus) end
        end
        return 1
    end
    if is_digit then
        local idx = action == "select_num" and step or (code == SEMICOLON and 1 or code - 0x30)
        local chosen, alt = find_choice(blocks, focus, idx)
        -- ; 没有可选的备选时照常是标点。
        if not alt and code == SEMICOLON and action ~= "select_num" then return 2 end
        -- 没有这个编号时吞掉，否则选中的是面板上看不到的候选。
        if alt then choose(env, seg, blocks, chosen, alt) end
        return 1
    end
    -- 还没有词块时也吞掉。
    if #blocks == 0 then return 1 end
    jump_block(ctx, blocks, step)
    return 1
end

-- events 只给测试用：从 ctx 和词块树组装学词的事件记录，见 nova_learn_policy 的文件头。
return { init = init, func = func, fini = fini, replace_input = replace_input, clear_clause = clear_clause,
         events = { commit = commit_event, alternative = alternative_event, replace = replace_event, delete = delete_event } }
