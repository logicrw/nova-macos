-- nova_learn_policy -- 学什么、学多强：上屏、换词、删词时该记什么、撤回什么。
-- 纯函数：只看传进来的事件记录和状态查询，返回一张有先后的动作表；不读写文件、不打日志。
-- 事件记录由 nova_tree_keys 在按键和上屏时从 ctx 和词块树组装（见它的 commit_event 等），
-- 动作由 nova_learn 照先后执行。换学词的规则只改这个文件。
--
-- 规则：
--   1. 切分只从 [ ] 学：learn_bounds 记 [ ] 动过的边界、维护学过的边界；learn_words 只记词，不记边界。
--   2. 只有用户明确选的才算选过：[ 留下的部分（kept）不学词，只学边界；空格上屏的两条特殊路径
--      （event.chosen = false）整段文字本身不学，树上真有用户选过的块时照规则 3 学。
--   3. 一串相邻的选过的块里含有单音节块时整串拼成一个词学（最多 6 个音节）；全是 2 个音节以上时各块各自学；
--      单独一个单音节的选过的块不学。排除条件（打错键、简拼、字数和音节数对不上）照整串算。
--   4. 学到的词记进 nova_learned（learn），选一次就记：记下这次的时间、清掉被退回的标记。不再写 librime 的用户词库，
--      也没有「2 字换词要选满 2 次」（nova_words 不再读写）。排第几位不在这里定，由 nova_sentences 注入时现算。
--   5. 退回在上屏时做：用户整块换掉的原字（块的 replaced，整段换备选的 replaced）是这段编码学到的词
--      （nova_learned 里有）、又不是常用词、上屏时那个范围显示的仍是换上的字，就把原字标成被退回（reject）。
--      换上的新词照常学（和没有原字时一样的条件）。原字是常用词时不标：它本来就永远排第 1 位，标了也没用，
--      存储里那一条原样不动。选词当下（replace）什么都不做。
--   6. 删词一次清干净：nova_learned，以及 nova_bounds 里左块或右块是被删的词的条目、nova_pairs 里同一个词；
--      哪一处真删到了东西都重新解码（nova_learn 的 result.cleared）。
--   7. 整段换备选的路径：学词、退回都包在 guard 里，出错打日志，照常上屏。
--
-- 用法：
--   policy.decide(event, state)        -- → 动作表
--   policy.code_of(input, from, to)    -- 输入 [from, to)（字节偏移）这一段的双拼编码：不带辅助码，音节连写（gvdh）；
--                                      -- 有简拼音节、解不出完整音节时是 ""
--
-- 事件记录（event.kind 是下面四种之一）：
--   commit       普通上屏（commit_notifier）。
--     text       上屏的文字
--     input      这一段的输入（引擎里的编码，可能带大写辅助码）；没有段时是 nil，什么都不学
--     blocks     词块树里落在这一段里的块，从左到右，每块：
--                  code   code_of(input, from, to)
--                  text   显示的字
--                  from, to  在 input 里的起止（字节偏移，to 不含）
--                  chosen 树上标成选过（固定段：在树里选过字、] 并出来的、[ 留下的）
--                  aux    打过辅助码（键里有大写字母）
--                  typo   打错键的原样字母块
--                  kept   [ 留下的、之后没再选过字、打过辅助码或按过 ]（nova_tree_keys 的 nova_shrunk）：
--                         树上标成选过，但不是用户选的字
--                  replaced  用户选词时这一块整块换掉的原字（nova_tree_keys 的 nova_replaced）：
--                         同一范围连着换时是最早的原字；读不出原字时是 ""；没换过、换回了原字时是 nil
--     resized    这次用 [ ] 动过的边界（nova_resized）：{ at = 边界的字节偏移, prefix = 到边界后一个音节为止的输入 }
--     used       nova_sentences 这次对上的学过的边界（nova_bounds_used）：{ at = 字节偏移, left = 左编码, right = 右编码 }
--   alternative  备选盖住整段输入、整段换成它上屏（nova_tree_keys 的 commit_alternative：选了盖住整段的备选，
--                或者空格上屏时末尾有半个音节、有打错键的尾巴）。字段同 commit（text 是要上屏的备选），另有：
--     code       整段输入的编码
--     chosen     用户选的这个备选（true）；空格上屏的两条路是 false
--     replaced   整段原来显示的字（读不出来时是 ""）；空格上屏的两条路是 nil
--   replace      选词当下、还没上屏（nova_tree_keys 的 choose，备选没盖住整段）：
--     old        被换的块 { code, text, from, to }
--     new        换上的备选 { text, from, to }（单字备选从块中间开始时 from 在块里面）
--   delete       删词（Shift+Delete）：
--     syllables  整段每个音节 { pair = 双拼, char = 现在显示的字 }，从左到右
--     first, last  要删的那块是第几个到第几个音节
--
-- 状态查询（state）：
--   state.learned(code, text)  这段编码下有没有学到这个词（已经被退回的不算）。只在规则要看的时候才问，
--                              问的先后和次数也是规则的一部分。
--   state.common(text)         是不是常用词（和 nova_sentences 的 learned_order 同一个定义，由 nova_learn 提供）。
--                              只在被换掉的原字是学到的词（learned 为真）时才问，见 rejectable。
--
-- 动作：表里的每项是 { op = 名字, ... }，照先后做。有几种动作的结果决定接下来做什么，后续动作挂在它下面：
--   put_bound    { left, ltext, right, rtext }  记一条学到的边界（nova_bounds.put；两块合起来不到 3 个音节等不合格的它自己不记）
--   drop_bound   { left, right }                丢掉这串编码学到的边界
--   drop_bounds_of { code, text }               丢掉左块或右块正好是这个词的边界（nova_bounds.drop_block）
--   learn        { code, text }                 记进 nova_learned（刷新时间、清掉被退回、移到最后）
--   reject       { code, text }                 nova_learned 里这一条标成被退回（nova_learn 同时让 GPT-2 插件忘掉这个词）
--   unlearn      { code, text }                 从 nova_learned 删（nova_learn 同时让 GPT-2 插件忘掉这个词）
--   unpair       { code, text }                 从 nova_pairs 删
--   guard        { actions }                    做这一组；中途出错时打日志，不往外抛，接着做后面的
--   select       { text, missing }              在候选菜单里找这个词、走 ctx:select（librime 上屏；用户词库关掉了，
--                它不再记词），之后的动作都不做；菜单里没有时做 missing
--
-- 一个完整的例子（普通上屏「归档按钮」，用户在树里把第一块「鬼当」换成了「归档」，「鬼当」不是 gvdh 学到的词）：
--   event = { kind = "commit", text = "归档按钮", input = "gvdhannq", resized = {}, used = {},
--             blocks = { { code = "gvdh", text = "归档", from = 0, to = 4, chosen = true, aux = false, typo = false,
--                          kept = false, replaced = "鬼当" },
--                        { code = "annq", text = "按钮", from = 4, to = 8, chosen = false, aux = false, typo = false,
--                          kept = false } } }
--   policy.decide(event, state) = {          -- 问过一次 state.learned("gvdh", "鬼当")
--     { op = "guard", actions = { { op = "learn", code = "gvdh", text = "归档" } } } }
--   （没有要退回的、没有 [ ] 动过的边界，那两组是空的，不出现。「鬼当」是学到的词时再问一次 state.common("鬼当")，
--    不是常用词就先是一组 { op = "reject", code = "gvdh", text = "鬼当" }，「归档」照样学。）
local M = {}

-- 全拼简拼的音节是「声母键 + 通配符」两个字符（nVhV），见 nova.schema.yaml 的 abbrev 规则和 nova_quanpin。
local WILDCARD = "V"
local LEARN_MAX = 6  -- 一次最多记几个音节，和 nova_learned 的 MAX_SYLLABLES 一致
local MAX_WORD_SYLLABLES = 6  -- 删词时盖住这块的词最长几个音节，和 nova_sentences 查词的最长词一致

function M.code_of(input, from, to)
    local parts, pos = {}, from + 1
    while pos <= to do
        local token = input:match("^[a-z][a-z][A-Z]?[A-Z]?", pos) or input:match("^[a-z]" .. WILDCARD, pos)
        -- 简拼的音节不是确定的读音，不学。
        if not token or token:sub(2, 2) == WILDCARD then return "" end
        parts[#parts + 1] = token:sub(1, 2)
        pos = pos + #token
    end
    return table.concat(parts)
end

local function append(list, more)
    for _, action in ipairs(more) do list[#list + 1] = action end
    return list
end

-- 这一组出错时不影响后面的组；空的组不出现。
local function guarded(list)
    if #list == 0 then return {} end
    return { { op = "guard", actions = list } }
end

local function put_bound(left, ltext, right, rtext)
    return { op = "put_bound", left = left, ltext = ltext, right = right, rtext = rtext }
end

-- 记成学到的词（规则 4）：nova_sentences 下次按位置规则把它并进候选；块上是它时 nova_lm_filter 不改它
-- （nova-macos#19，w 标记），见 nova_learned。
local function learn(code, text)
    return { op = "learn", code = code, text = text }
end

-- 原字被换掉了（规则 5）：标成被退回，排到原首选后面，见 nova_learned。
local function reject(code, text)
    return { op = "reject", code = code, text = text }
end

-- 上屏的文字以树上的字结尾才算对得上；直接选了整句候选时对不上，什么都不学。
local function matches(event)
    local parts = {}
    for _, block in ipairs(event.blocks) do parts[#parts + 1] = block.text end
    local shown = table.concat(parts)
    return shown ~= "" and event.text:sub(-#shown) == shown
end

-- 上屏时学边界。resized 是这次用 [ ] 定过的边界（`字节偏移:到边界后一个音节为止的输入` 每行一个），
-- 边界还在的话把两侧的块记进 nova_bounds。used 是 nova_sentences 这次对上的学过的条目：
-- 边界还在就留着（用户在两侧选过字的话，字跟着换），被用户改掉了就忘掉，下次照解码器的切。
-- 上屏的文字和树对不上时（直接选了整句候选）什么都不做。
-- 切分只从这里学（规则 1）；看的是树上的选过（chosen），[ 留下的块也算：边界本来就是 [ 定的。
local function learn_bounds(event)
    local list = {}
    if #event.resized == 0 and #event.used == 0 then return list end
    if not event.input or not matches(event) then return list end
    local ending, starting = {}, {}
    for _, block in ipairs(event.blocks) do
        ending[block.to], starting[block.from] = block, block
    end
    for _, entry in ipairs(event.used) do
        local a, b = ending[entry.at], starting[entry.at]
        if a and b and a.code == entry.left and b.code == entry.right then
            -- 解码器自己也这么切时字可能不同（市｜长江、是｜长江），那不是用户改的，学过的字不动。
            if a.chosen or b.chosen then list[#list + 1] = put_bound(entry.left, a.text, entry.right, b.text) end
        else
            list[#list + 1] = { op = "drop_bound", left = entry.left, right = entry.right }
        end
    end
    for _, entry in ipairs(event.resized) do
        local a, b = ending[entry.at], starting[entry.at]
        local left, right = a and a.code or "", b and b.code or ""
        -- 全拼末尾 1 字节的待定音节解不出完整码（code 是空的），这种边界不学。
        if a and b and left ~= "" and right ~= "" and event.input:sub(1, #entry.prefix) == entry.prefix then
            list[#list + 1] = put_bound(left, a.text, right, b.text)
        end
    end
    return list
end

-- 用户自己选的块（规则 2）：在树里选过字、] 并出来的（不是 [ 留下的），或者打过辅助码的。
local function picked_block(block)
    return (block.chosen and not block.kept) or block.aux
end

-- 这块整块换过字（规则 5）：用户选词时记下的原字和现在显示的不一样。
local function was_replaced(block)
    return block.replaced ~= nil and block.replaced ~= block.text
end

-- blocks[i..j] 连成一段：{ code, text }。有改错块、简拼（code_of 返回空）、字数和音节数对不上时返回 nil。
-- 不管多长（超过 6 个音节的由调用方看）。
local function joined(event, i, j)
    local blocks, parts = event.blocks, {}
    for k = i, j do
        if blocks[k].typo then return nil end
        parts[#parts + 1] = blocks[k].text
    end
    local code = M.code_of(event.input, blocks[i].from, blocks[j].to)
    local text = table.concat(parts)
    local count = #code / 2
    if count < 1 or utf8.len(text) ~= count then return nil end
    return { code = code, text = text }
end

-- 上屏时记住用户改过的块，下次同样的编码直接出（nova-windows#10）。改过的块是用户在树里选过字、
-- 打过辅助码或 ] 并出来的块（[ 留下的不算，规则 2），连着的几块算一串。
-- 这段本身（2 个音节起）记成学到的词，别的句子里也能用上。邻块不记：选一个字带上旁边的字
-- 凑出来的常常不是词（数 + 吉）。选一次就记（规则 4）。
-- 切分不在这里学（规则 1）：邻块不再记进 nova_bounds，没有邻块时也不再从中间拆成两半记。
-- 一串里含有单音节块（逐字拼一个人名「李」「克」）时整串拼成一个词，最多 6 个音节；全是 2 个音节以上时
-- 各块各自记（「归档」「按钮」不记成「归档按钮」）；单独一个单音节块不记（规则 3）。
-- 上屏时退回了原字的块照学（规则 5，阶段 4a 收尾：以前这次不学，拼成一个词的一串里有这样的块时整串不学）。
-- 同一次上屏里同一个词只记一次。
-- 和 learn_bounds 一样，上屏的文字和树对不上时什么都不记。
local function learn_words(event)
    local list = {}
    if not event.input or not matches(event) then return list end
    local blocks, items, by_key, i = event.blocks, {}, {}, 1
    local function add(code, text)
        local key = code .. "\t" .. text
        if not by_key[key] then
            by_key[key] = { code = code, text = text }
            items[#items + 1] = by_key[key]
        end
    end
    while i <= #blocks do
        if picked_block(blocks[i]) then
            local j = i
            while j < #blocks and picked_block(blocks[j + 1]) do j = j + 1 end
            local run, single = joined(event, i, j), false
            for k = i, j do
                if #blocks[k].code == 2 then single = true end
            end
            if run and single then
                if j > i and #run.code <= LEARN_MAX * 2 then add(run.code, run.text) end
            elseif run then
                for k = i, j do
                    local block, count = blocks[k], #blocks[k].code // 2
                    if count >= 2 and count <= LEARN_MAX and utf8.len(block.text) == count then
                        add(block.code, block.text)
                    end
                end
            end
            i = j + 1
        else
            i = i + 1
        end
    end
    for _, item in ipairs(items) do list[#list + 1] = learn(item.code, item.text) end
    return list
end

-- 被换掉的原字要不要标成被退回（规则 5）：是这段编码学到的词（没被退回），又不是常用词。先问 learned，
-- 是学到的词才问 common。
local function rejectable(state, code, text)
    return state.learned(code, text) and not state.common(text)
end

-- 普通上屏（规则 5）：用户选的块整块换过字、上屏时显示的仍是换上的字、原字是这段编码学到的词（不是常用词）时，
-- 先把原字标成被退回。这块的新词照学（阶段 4a 收尾去掉了阶段 3 的「刚撤回了旧词，这次不学新词」：那是为了不把
-- 替代回来的词塞进 nova_picked 反向锁死，现在被退回的词排在原首选后面，不会锁死，新词不学反而要再选一次）。
-- 原字读不出来（""）、有简拼（编码是 ""）时不退回。同一个原字只问一次、只退回一次。
-- 然后学边界、学词，三组各自出错不影响别的组。
local function commit(event, state)
    if not event.input or not matches(event) then return {} end
    local list, asked, done = {}, {}, {}
    for _, block in ipairs(event.blocks) do
        if picked_block(block) and was_replaced(block) and block.replaced ~= "" and block.code ~= "" then
            local key = block.code .. "\t" .. block.replaced
            if asked[key] == nil then asked[key] = rejectable(state, block.code, block.replaced) end
            if asked[key] and not done[key] then
                done[key] = true
                append(list, guarded({ reject(block.code, block.replaced) }))
            end
        end
    end
    append(list, guarded(learn_bounds(event)))
    return append(list, guarded(learn_words(event)))
end

-- 备选盖住整段输入时（like 选「立刻」换掉「李克」），树上没有选过的块，learn_words 记不到：这个词
-- （2 到 6 个音节）在这里记成学到的词，选一次就记（规则 4），然后走 ctx:select，librime 上屏（用户词库关掉了，
-- 它不再自己记词），上屏通知里再照树学一遍（树和上屏的文字对不上时什么都不学）。菜单里找不到这个词时
-- nova_tree_keys 自己 commit_text，这条路不经过 commit_notifier，照普通上屏学树（select 的 missing，和 commit 一样）。
-- 被换掉的整段原来显示的字（replaced）是这段编码学到的词（不是常用词）时，先把它标成被退回（规则 5，同 commit）；
-- 新词照学、照走 ctx:select（阶段 4a 收尾：以前新词这次不学、不走 ctx:select 而是只学边界、由调用方 commit_text，
-- 当时是为了不让 librime 顺手把新词记进用户词库。用户词库关掉以后两条路上屏的文字一样，统一成这一条；
-- 走 ctx:select 还经过上屏通知，GPT-2 插件的上文也跟着有这次上屏的字）。
-- 空格上屏的两条路（chosen = false）不是用户选的，整段文字本身不学、不退回，只走 ctx:select（规则 2）。
-- 学词、退回都包在 guard 里，出错时照常上屏（规则 7）。
local function alternative(event, state)
    local text, replaced, code = event.text, event.replaced, event.code
    local proceed = { op = "select", text = text, missing = commit(event, state) }
    if not event.chosen then return { proceed } end
    local count = #code // 2
    local list = {}
    if code ~= "" and replaced and replaced ~= "" and replaced ~= text and rejectable(state, code, replaced) then
        append(list, guarded({ reject(code, replaced) }))
    end
    if count >= 2 and count <= LEARN_MAX and utf8.len(text) == count then
        append(list, guarded({ learn(code, text) }))
    end
    list[#list + 1] = proceed
    return list
end

-- 选词当下：什么都不做。退回挪到了上屏时（规则 5），换掉的原字由 nova_tree_keys 记进 nova_replaced，
-- 上屏时带进 commit 事件（块的 replaced）。
local function replace()
    return {}
end

-- 删词：把要删的块的词从学到的词里删掉。学到的更长的词如果盖住这一块、文字又和现在显示的一样
-- （学了「范伟根」，块是「范伟」），一起删：不删的话下次还是用它写出同样的字。
-- 词库自带的词删不掉，只是去掉了学到的那份优先。
-- 同一组跨度还要清掉 nova_bounds 里左块或右块是它的条目、nova_pairs 里同一个 2 字词（规则 6）。
local function delete(event)
    local syllables, first, last = event.syllables, event.first, event.last
    local list = {}
    for from = math.max(1, last - MAX_WORD_SYLLABLES + 1), first do
        for to = last, math.min(#syllables, from + MAX_WORD_SYLLABLES - 1) do
            local codes, chars = {}, {}
            for k = from, to do
                codes[#codes + 1] = syllables[k].pair
                chars[#chars + 1] = syllables[k].char
            end
            local text, code = table.concat(chars), table.concat(codes)
            -- 学到的词只有 2 个音节起的。用户删了这个词，GPT-2 又可以改它。
            if to > from then list[#list + 1] = { op = "unlearn", code = code, text = text } end
            -- 学到的边界里用到这个词的，下次不再按它切出这个词。
            list[#list + 1] = { op = "drop_bounds_of", code = code, text = text }
            -- 单字组词（nova_pairs）只有 2 个字的。
            if to == from + 1 then list[#list + 1] = { op = "unpair", code = code, text = text } end
        end
    end
    return list
end

function M.decide(event, state)
    local kind = event.kind
    if kind == "commit" then return commit(event, state) end
    if kind == "alternative" then return alternative(event, state) end
    if kind == "replace" then return replace(event, state) end
    if kind == "delete" then return delete(event) end
    error("nova_learn_policy: 不认识的事件 " .. tostring(kind))
end

return M
