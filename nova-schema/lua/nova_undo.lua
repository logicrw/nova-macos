-- nova_undo -- 上屏后紧跟退格：撤销这次上屏对学到的词（nova_learned）、切分（nova_bounds）、单字组词（nova_pairs）
-- 做的改动，恢复到上屏前的样子（顺序、时间、被退回的标记都照原样）。只撤存储，不碰已经上屏的文字：
-- 退格照常交给应用删字。
--
-- 做法是记账：
--   1. 每按一个键（松开和单按修饰键不算）开一本新账，旧账作废（begin）。在 nova_pairs 的按键处理里开：
--      它是第一个处理器，这个键引起的上屏通知、学词都在它后面。
--   2. 这个键里，存储模块第一次要改自己的条目之前，把改之前的条目整份抄进账里（touch）；同一个文件只抄一次。
--   3. 这个键里有东西上屏了就在账上记一笔（committed）：nova_pairs 的上屏通知里记；nova_tree_keys 绕过上屏通知
--      直接 commit_text 时自己记。
--   4. 下一个键是退格、不在组字时（nova_pairs 的按键处理）：账是同一个会话开的、记过上屏，就把抄下的条目写回去（undo）。
--      别的键开新账，所以隔了别的键、别的上屏都撤不了。GPT-2 插件记下的（复制加分、个人记忆、上文）不在这本账上，
--      由 nova_pairs 通知它自己撤（nova_lm_undo）。
-- 会话之间共用一个 Lua 环境（见 nova_pairs），账上记着是哪个会话开的。写回时整份盖掉文件：
-- 这中间别的会话对同一个文件的改动会一起丢掉（只隔一个键，碰上的机会很小）。
local M = {}

-- { owner = 会话, committed = 有没有上屏, stores = { [文件名] = { file, entries, after } }, order = { 文件名... } }
local book = nil

function M.begin(owner)
    book = { owner = owner, committed = false, stores = {}, order = {} }
end

function M.committed()
    if book then book.committed = true end
end

-- 条目是平的表（或字符串），抄一层就够：存储模块改条目时换成新表或改字段，抄下的不受影响。
local function copy(entries)
    local out = {}
    for i, entry in ipairs(entries) do
        if type(entry) == "table" then
            local e = {}
            for k, v in pairs(entry) do e[k] = v end
            out[i] = e
        else
            out[i] = entry
        end
    end
    return out
end

-- 存储模块要改 file.entries 之前调（已经强制读过最新的文件）。name 是文件名；file 是它的 nova_store；
-- after 是写回以后要做的事（重建索引）。没有账、或这本账已经抄过这个文件时什么也不做。
function M.touch(name, file, after)
    if not book or book.stores[name] then return end
    book.stores[name] = { file = file, entries = copy(file.entries), after = after }
    book.order[#book.order + 1] = name
end

-- 退格时调。账是 owner 开的、记过上屏，就把抄下的条目写回去，返回写回了几个文件，以及 true（作废了一次上屏，
-- 没有可写回的文件也算：GPT-2 插件可能记了这次上屏的词，nova_pairs 据此通知它）。不管写没写，账都作废。
function M.undo(owner)
    local current = book
    book = nil
    if not current or current.owner ~= owner or not current.committed then return 0 end
    for _, name in ipairs(current.order) do
        local item = current.stores[name]
        item.file:load(true)
        item.file.entries = copy(item.entries)
        item.file:save()
        if item.after then item.after() end
    end
    return #current.order, true
end

-- 只给测试用。
function M._book() return book end

return M
