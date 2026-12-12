-- nova_pairs -- 单字组词：连着上屏的两个单字记成一个词，下次打全这两个音节时排第 2 位。
--
-- 规则：
--   1. 连续两次上屏各是一个汉字（先上屏「星」，再上屏「鱼」），记下「星鱼」和两个字的编码。
--   2. 中间有别的事就断开，不配对：标点、回车、移动光标这类不是打字的键、删除、换了应用/会话。
--      隔多久都不算断开。
--   3. 出现一次就记。
--   4. 只在打全两个音节时给出（全拼 xingyu、双拼 xyyu），只打声母（全拼 xy）不给。
--   5. 排第 2 位（树里是第一个块的第一个备选，数字 1），已经排在更前面时不动；同一段编码有学到的词时排在它们后面
--      （见 nova_pairs_filter）。选了它以后由 nova_tree_keys 的 commit_alternative 记进学到的词（nova_learned），
--      和别的选过的词一样。
--   6. 虚词（了、的）不排除。
--   7. 只记两个字：连着上屏「山」「猫」「鞋」记「山猫」「猫鞋」，不记三个字的词。
--
-- 这个文件是 lua_processor@*nova_pairs：不吃任何键，只看键和上屏来判断是否断开。
-- 给出候选的是 lua_filter@*nova_pairs_filter。
-- 编码一律是内部的自然码（全拼和别家双拼由 nova_quanpin 换成自然码），每个音节两个小写字母，不带辅助码。
-- 记下的词在用户目录下的 nova_pairs.txt，每行 `编码<Tab>文字`，越靠后越新，最多 MAX_ENTRIES 行。
-- 文件读写用 nova_store：隔几秒重读，先写临时文件再改名。
-- 改条目之前先记账（nova_undo）：上屏后紧跟退格时，这次上屏记下的单字组词撤销。这本账也在这里开、在这里撤：
-- 这个文件的按键处理是第一个处理器，见 func。
local store = require("nova_store")
local undo = require("nova_undo")
local M = {}

local FILE = "nova_pairs.txt"
local CHECK_SECONDS = 3
local MAX_ENTRIES = 2000  -- 超过时丢掉最久没用的

local by_code = {}  -- by_code[编码] = 最新的文字

local function valid(code, text)
    return code:match("^[a-z][a-z][a-z][a-z]$") ~= nil and utf8.len(text) == 2 and not text:find("[\0-\31\127]")
end

-- file.entries 按先后，每记一次（或选一次）移到末尾。
local file = store.new({
    name = FILE,
    check_seconds = CHECK_SECONDS,
    max_entries = MAX_ENTRIES,
    parse = function(line)
        local code, text = line:match("^([^\t]+)\t([^\t]+)$")
        if code and valid(code, text) then return { code = code, text = text } end
    end,
    format = function(entry) return entry.code .. "\t" .. entry.text end,
    -- 同一个编码和文字只留最后一行，排在它的位置。
    key = function(entry) return entry.code .. "\t" .. entry.text end,
    keep = "last",
})

local function reindex()
    by_code = {}
    for _, entry in ipairs(file.entries) do by_code[entry.code] = entry.text end
end

local function find(code, text)
    for i, entry in ipairs(file.entries) do
        if entry.code == code and entry.text == text then return i end
    end
    return nil
end

local function load(force)
    if file:load(force) then reindex() end
end

-- 写不成也重建索引：超过上限丢掉的不再给出，内存里的改动照样查得到。见 nova_store 的 save。
local function save()
    file:save()
    reindex()
end

-- 记一个词（或把它移到末尾）。
function M.put(code, text)
    if not valid(code, text) then return end
    load(true)
    undo.touch(FILE, file, reindex)
    local list = file.entries
    local old = find(code, text)
    if old then table.remove(list, old) end
    list[#list + 1] = { code = code, text = text }
    save()
end

-- 删掉这个词（Shift+Delete 删词用，见 nova_learn_policy 的 delete），删到了返回 true；没有时不写文件。
-- 同一编码还有别的词时，lookup 马上换成剩下的最新一个。
function M.remove(code, text)
    if not valid(code, text) then return false end
    load(true)
    local old = find(code, text)
    if not old then return false end
    undo.touch(FILE, file, reindex)
    table.remove(file.entries, old)
    save()
    return true
end

-- 这串编码学到的词（最新的一个），没有时返回 nil。
function M.lookup(code)
    if not code:match("^[a-z][a-z][a-z][a-z]$") then return nil end
    load(false)
    return by_code[code]
end

-- 一个汉字（CJK 统一表意文字及扩展区、兼容区）。
local function single_han(text)
    if utf8.len(text) ~= 1 then return false end
    local c = utf8.codepoint(text)
    return (c >= 0x3400 and c <= 0x4DBF) or (c >= 0x4E00 and c <= 0x9FFF) or (c >= 0xF900 and c <= 0xFAFF)
        or (c >= 0x20000 and c <= 0x3FFFF)
end

-- 上屏时的输入正好是一个完整音节（可带辅助码）时返回它的两个字母，不然返回 nil。
-- 全拼简拼的音节是「声母 + V」，第二个字母是大写，不算。
local function single_code(input)
    if not input:match("^[a-z][a-z][A-Z]?[A-Z]?$") then return nil end
    return input:sub(1, 2)
end

-- 断开的链：上一个单字所在的会话，和这个字、编码。跨会话共用（librime-lua 只有一个 Lua 环境），
-- 换了会话上屏时不配对。
local chain = nil

function M.break_chain()
    chain = nil
end

-- 有东西上屏：text 是上屏的文字，input 是上屏前的整段输入，owner 是会话。
-- 返回这次记下的 { code, text }（没记时 nil），只给测试用。
function M.observe_commit(owner, text, input)
    local code = single_han(text) and single_code(input) or nil
    if not code then
        chain = nil
        return nil
    end
    local learned
    if chain and chain.owner == owner then
        learned = { code = chain.code .. code, text = chain.text .. text }
        M.put(learned.code, learned.text)
    end
    chain = { owner = owner, code = code, text = text }
    return learned
end

-- 当前的链，只给测试用。
function M._chain() return chain end

local MODIFIER_FIRST, MODIFIER_LAST = 0xffe1, 0xffee  -- Shift、Control、Caps Lock、Meta、Alt、Super、Hyper

-- 一个按键算不算断开：正在输入时的键都只改输入，断不断看上屏的是什么；没在输入时，只有开始打拼音的
-- 小写字母不断，别的键（标点、数字、空格、回车、退格、方向键、带 Control/Alt/Command 的键、英文模式下
-- 的字母）都会直接作用到应用里，断开。单按修饰键不算。
function M.key_breaks(keycode, composing, ascii_mode, chorded)
    if keycode >= MODIFIER_FIRST and keycode <= MODIFIER_LAST then return false end
    if composing then return false end
    if not ascii_mode and not chorded and keycode >= 0x61 and keycode <= 0x7a then return false end
    return true
end

local next_owner = 0

local function init(env)
    local ctx = env.engine.context
    next_owner = next_owner + 1
    env.owner = next_owner
    env.committed = false
    env.commit = ctx.commit_notifier:connect(function(c)
        -- 这个键上屏了：紧跟着的退格可以撤销这次上屏学到的东西（见 nova_undo）。要在记单字组词之前。
        undo.committed()
        local ok, err = pcall(M.observe_commit, env.owner, c:get_commit_text(), c.input)
        if not ok then
            chain = nil
            log.error("nova_pairs: " .. tostring(err))
        end
        env.committed = true
    end)
    -- 上屏之后 librime 会清空输入（一次 update）。没上屏就清空了输入：取消、删光了字母、
    -- 前端换应用时清掉输入、别的 Lua 绕过 commit_notifier 直接 commit_text 了字母。都断开。
    env.update = ctx.update_notifier:connect(function(c)
        if c:is_composing() then return end
        if env.committed then
            env.committed = false
        else
            chain = nil
        end
    end)
end

local function fini(env)
    if env.commit then env.commit:disconnect() end
    if env.update then env.update:disconnect() end
    -- 会话关了，它留下的半个词不再配对。
    if chain and chain.owner == env.owner then chain = nil end
end

local kNoop = 2
local BACKSPACE = 0xff08

local function func(key, env)
    if key:release() then return kNoop end
    local ctx = env.engine.context
    local chorded = key:ctrl() or key:alt() or key:super()
    -- 上屏后紧跟退格（不在组字）：撤销这次上屏学到的东西，退格照常交给应用删字。每个键（单按修饰键不算）
    -- 开一本新账，这个键里的上屏、学词记在上面，见 nova_undo。
    -- 作废了一次上屏时也告诉 GPT-2 插件（nova_lm_undo）：它撤掉这次上屏记下的复制加分、个人记忆，把这次上屏的字
    -- 从上文末尾去掉。它在下一次处理候选时读走、清空（这个退格不在组字，插件这时不会被调到），见 nova-lm/nova_lm.cc。
    if not (key.keycode >= MODIFIER_FIRST and key.keycode <= MODIFIER_LAST) then
        if key.keycode == BACKSPACE and not chorded and not ctx:is_composing() then
            local ok, result, undone = pcall(undo.undo, env.owner)
            if not ok then log.error("nova_pairs: " .. tostring(result)) end
            if ok and undone then ctx:set_property("nova_lm_undo", "1") end
        end
        undo.begin(env.owner)
    end
    if M.key_breaks(key.keycode, ctx:is_composing(), ctx:get_option("ascii_mode"), chorded) then chain = nil end
    return kNoop
end

M.init, M.fini, M.func = init, fini, func
return M
