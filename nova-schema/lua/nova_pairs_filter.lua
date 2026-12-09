-- nova_pairs_filter -- 把学到的词（nova_learned）和单字组词（nova_pairs）学到的词排到第 2 位起：学到的词在前，单字组词在后。
-- 整段输入时才给。学到的词由 nova_sentences 按位置规则排好，写在 nova_learned_order（`输入<Tab>文字<Tab>文字...`，
-- 首选也在里面；打了辅助码时它不给，交给辅助码筛字）：这里把首选以外的照顺序放到第 2 位起。
-- 单字组词要整段输入正好是这个词的两个完整音节（全拼 xingyu、双拼 xyyu）。首选已经是它时什么也不做。
-- 树（nova_tree）里放在第一个块的前几个备选（数字 1 起），从输入开头到末尾，选它就是整段上屏，
-- 由 nova_tree_keys 的 commit_alternative 记进学到的词（nova_learned）。
-- 普通候选列表（翻页打开的列表、树没开时）里插在第 2 位起。
-- 要在 nova_lm_filter 之后：它会重写树里的备选，不是橙、紫的块的备选都去掉。
local pairs_store = require("nova_pairs")

local MAX_LABELS = 9  -- 和 nova_sentences、nova_lm 一样，没有焦点时最多 9 个编号

local function split(s, sep)
    local parts = {}
    for part in (s .. sep):gmatch("(.-)" .. sep) do parts[#parts + 1] = part end
    return parts
end

-- 标记里 a（块的年龄）之前的部分。
local function head_of(flags)
    local at = flags:find("a", 1, true)
    return at and flags:sub(1, at - 1) or flags, at and flags:sub(at) or ""
end

-- 把 texts（一个词或一组词，照顺序）放进树：第一个块的前几个备选，范围是整段输入 [0, len)。
-- 返回新树；不用改（首选已是它、它们已经按顺序排在最前）或不该改（用户选过、移了焦点、打了辅助码、有改错行）时返回 nil。
local function inject(tree, len, texts)
    if type(texts) == "string" then texts = { texts } end
    if tree == "" or tree == "\n" then return nil end
    local lines = split(tree, "\n")
    local blocks, top = {}, {}
    for _, line in ipairs(lines) do
        local fields = split(line, "\t")
        if #fields < 5 then return nil end
        local head = head_of(fields[1])
        if head:sub(1, 1) == "1" or head:find("[ftx]") then return nil end
        top[#top + 1] = fields[5]:match("^[^\31]*")
        blocks[#blocks + 1] = fields
    end
    local whole = table.concat(top)
    local list, wanted = {}, {}
    for _, text in ipairs(texts) do
        if text ~= whole and not wanted[text] then
            wanted[text] = true
            list[#list + 1] = text
        end
    end
    if #list == 0 then return nil end
    local first = blocks[1]
    local already = true
    for i, text in ipairs(list) do
        local alt = first[5 + i]
        if not alt or alt:match("^[^\31]*") ~= text then already = false break end
    end
    if already then return nil end
    -- 别处已有的同一个词去掉，免得出现两次。
    for _, fields in ipairs(blocks) do
        for k = #fields, 6, -1 do
            if wanted[fields[k]:match("^[^\31]*")] then table.remove(fields, k) end
        end
    end
    for i, text in ipairs(list) do
        table.insert(first, 5 + i, table.concat({ text, "", tostring(len), "0" }, "\31"))
    end
    -- 编号超过 9 个时从后面的块去掉多出来的备选（放进去的这几个不去掉）。
    local labels = 0
    for _, fields in ipairs(blocks) do
        if head_of(fields[1]):find("o", 1, true) or fields == first then labels = labels + #fields - 5 end
    end
    for i = #blocks, 1, -1 do
        local fields = blocks[i]
        while labels > MAX_LABELS and #fields > (i == 1 and 5 + #list or 5) do
            table.remove(fields)
            labels = labels - 1
        end
    end
    for _, fields in ipairs(blocks) do
        local head, tail = head_of(fields[1])
        if #fields > 5 and not head:find("o", 1, true) then
            fields[1] = head .. "o" .. tail
        elseif #fields == 5 and head:find("o", 1, true) then
            fields[1] = (head:gsub("o", "")) .. tail
        end
    end
    local out = {}
    for i, fields in ipairs(blocks) do out[i] = table.concat(fields, "\t") end
    return table.concat(out, "\n")
end

-- nova_sentences 这次给整段输入排好的学到的词（含首选），属性是别的输入留下的时候不用。
local function learned_order(ctx)
    local prop = ctx:get_property("nova_learned_order") or ""
    if prop == "" then return nil end
    local parts = split(prop, "\t")
    if parts[1] ~= ctx.input or #parts < 2 then return nil end
    table.remove(parts, 1)
    return parts
end

local function func(input, env)
    local ctx = env.engine.context
    local seg = not ctx.composition:empty() and ctx.composition:back() or nil
    local order, pair
    if seg and seg._start == 0 and seg._end == #ctx.input and seg:has_tag("abc") then
        order = learned_order(ctx)
        pair = pairs_store.lookup(ctx.input)
    end
    if not order and not pair then
        for cand in input:iter() do yield(cand) end
        return
    end
    local index, placed = 0, {}
    for cand in input:iter() do
        index = index + 1
        if index == 1 then
            yield(cand)
            -- 第 2 位起：学到的词（首选以外的，照顺序），然后是单字组词。
            local list = {}
            placed[cand.text] = true
            for _, text in ipairs(order or {}) do
                if not placed[text] then
                    placed[text] = true
                    list[#list + 1] = { text, "nova_learned" }
                end
            end
            if pair and not placed[pair] then
                placed[pair] = true
                list[#list + 1] = { pair, "nova_pair" }
            end
            if #list > 0 then
                local texts = {}
                for i, item in ipairs(list) do texts[i] = item[1] end
                local ok, tree = pcall(inject, ctx:get_property("nova_tree") or "", #ctx.input, texts)
                if ok and tree then
                    ctx:set_property("nova_tree", tree)
                elseif not ok then
                    log.error("nova_pairs_filter: " .. tostring(tree))
                end
                for _, item in ipairs(list) do
                    local extra = Candidate(item[2], seg._start, seg._end, item[1], "")
                    extra.preedit = cand.preedit
                    yield(extra)
                end
            end
        elseif not placed[cand.text] then
            yield(cand)
        end
    end
end

return { func = func, _inject = inject }
