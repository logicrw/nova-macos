-- nova_learn -- 学词的执行层：把 nova_learn_policy 定下的动作照先后做掉。学词的副作用都在这里：
-- nova_learned / nova_bounds / nova_pairs 三个文件、ctx:select、给 GPT-2 插件的通知（nova_lm_forget）、错误日志。
-- librime 的用户词库关掉了，这里不再碰它
-- （以前的写词、查辅助码、forget、finish_session 都删了）。
-- 做什么、什么时候做由 nova_learn_policy 定，这里只管怎么做；动作的格式见 nova_learn_policy 的文件头。
--
-- 用法：
--   local result = learn.run(env, actions, seg[, result])
--     seg 是 select 要在里面找候选的那一段（只有 select 用到）。
--     result 可以由调用方先建好传进来（learn.result()），做到一半出错时调用方也看得到做到了哪一步。
--   result.cleared    unlearn、drop_bounds_of、unpair 一共真删掉了几条（nova_learned、nova_bounds、nova_pairs），
--                     删词时看要不要重新解码
--   result.selecting  开始走 ctx:select 了（librime 可能已经上屏）
--   result.selected   走了 ctx:select（librime 会上屏），调用方不用再 commit_text
--   learn.state       给 nova_learn_policy 的状态查询：state.learned(code, text)，学到了、没被退回才算；
--                     state.common(text)，是不是常用词（nova_sentences 的 is_common，和它排学到的词用同一个定义）
--   learn.migrate()   老用户迁移，见下面的 migrate
-- GPT-2 插件（nova_lm_filter）自己也记用户上屏过的词（复制加分、个人记忆，见 nova-lm/nova_lm.cc）。
-- 退回（reject）、删词（unlearn）的词同样要它忘掉：写进 ctx 属性 nova_lm_forget（每行一个词，可以攒几个），
-- 它在下一次处理候选或上屏时读走、清空。写在改存储之前：存储写不进去时它照样忘掉。
local bounds = require("nova_bounds")
local learned = require("nova_learned")
local pairs_store = require("nova_pairs")

local M = {}

local LM_FORGET = "nova_lm_forget"
local LM_FORGET_MAX = 4096  -- 插件没装、没人读时不让它一直长：只留最后这么多字节

-- 常用词的判断在 nova_sentences（词表只在那里读一份）。它不在时（别的方案）当作都不是常用词。
local function common(text)
    local ok, sentences = pcall(require, "nova_sentences")
    if not ok or type(sentences) ~= "table" or not sentences.is_common then return false end
    return sentences.is_common(text)
end

-- 已经被退回的不算：它不是这次才被换掉的（再退回一次也没有变化），换上的新词照常学。
M.state = {
    learned = function(code, text)
        learned.refresh()
        return learned.active(code, text)
    end,
    common = common,
}

local function forget_in_lm(env, text)
    local ctx = env.engine.context
    local value = (ctx:get_property(LM_FORGET) or "") .. text .. "\n"
    if #value > LM_FORGET_MAX then value = (value:sub(-LM_FORGET_MAX):gsub("^[^\n]*\n", "", 1)) end
    ctx:set_property(LM_FORGET, value)
end

local function run(env, actions, seg, result)
    for _, action in ipairs(actions or {}) do
        if result.selected then return end
        local op = action.op
        if op == "put_bound" then
            bounds.put(action.left, action.ltext, action.right, action.rtext)
        elseif op == "drop_bound" then
            bounds.drop(bounds.key_of(action.left, action.right))
        elseif op == "learn" then
            learned.put(action.code, action.text)
        elseif op == "reject" then
            forget_in_lm(env, action.text)
            learned.reject(action.code, action.text)
        elseif op == "unlearn" then
            forget_in_lm(env, action.text)
            if learned.remove(action.code, action.text) then result.cleared = result.cleared + 1 end
        elseif op == "drop_bounds_of" then
            result.cleared = result.cleared + bounds.drop_block(action.code, action.text)
        elseif op == "unpair" then
            if pairs_store.remove(action.code, action.text) then result.cleared = result.cleared + 1 end
        elseif op == "guard" then
            local ok, err = pcall(run, env, action.actions, seg, result)
            if not ok then log.error("nova_tree_keys: " .. tostring(err)) end
        elseif op == "select" then
            -- 菜单里找不到（被 max_homophones 截掉）时直接上屏。
            for i = 0, seg.menu:prepare(100) - 1 do
                local cand = seg.menu:get_candidate_at(i)
                if cand and cand.text == action.text then
                    result.selecting = true
                    env.engine.context:select(i)
                    result.selected = true
                    return
                end
            end
            run(env, action.missing, seg, result)
        else
            error("nova_learn: 不认识的动作 " .. tostring(op))
        end
    end
end

function M.result()
    return { cleared = 0, selecting = false, selected = false }
end

function M.run(env, actions, seg, result)
    result = result or M.result()
    run(env, actions, seg, result)
    return result
end

-- 老用户迁移用：从文字推双拼编码，推不准时返回 nil。
-- 以前学到的词在 librime 的用户词库（nova.userdb，LevelDB）和 nova_picked.txt 里。用户词库里有编码，
-- 但 LevelDB 只读打开也会改目录里的文件（重放日志、换新的 MANIFEST 和日志文件，实测），不能碰，
-- 所以只用 nova_picked.txt 的文字，编码现推：
--   1. 每个字用反查词典（ReverseLookup("nova_wx")，读音是 `音节;辅助码`）取读音，每个字都只有一个音节时就是它；
--   2. 有多音字时查 nova_word_readings.txt（词表里含多音字的 2 到 4 字词的读音，用户目录优先），只有一种读法时用它；
--   3. 别的（多音字又不在表里、有字查不到）不迁：宁可不迁也不迁错。
local function reading_table()
    local list
    return function(text)
        if not list then
            list = {}
            local f
            for _, dir in ipairs({ rime_api.get_user_data_dir(), rime_api.get_shared_data_dir() }) do
                f = io.open(dir .. "/nova_word_readings.txt", "r")
                if f then break end
            end
            if f then
                for line in f:lines() do
                    local word, codes = line:match("^([^#\t][^\t]*)\t([%l,]+)")
                    if word then list[word] = codes end
                end
                f:close()
            end
        end
        return list[text]
    end
end

local function code_reader()
    local ok, reverse = pcall(ReverseLookup, "nova_wx")
    if not ok or not reverse then return nil end
    local word_readings = reading_table()
    return function(text)
        local parts, ambiguous = {}, false
        for _, code in utf8.codes(text) do
            local seen, first, kinds = {}, nil, 0
            for reading in (reverse:lookup(utf8.char(code)) or ""):gmatch("%S+") do
                local pair = reading:match("^(%l%l)")
                if pair and not seen[pair] then
                    seen[pair] = true
                    first = first or pair
                    kinds = kinds + 1
                end
            end
            if kinds == 0 then return nil end
            if kinds > 1 then ambiguous = true end
            parts[#parts + 1] = first
        end
        if not ambiguous then return table.concat(parts) end
        local codes = word_readings(text)
        if codes and not codes:find(",", 1, true) then return codes end
        return nil
    end
end

-- 第一次运行时把 nova_picked.txt 里的词迁进 nova_learned（见它的 migrate）。只跑一次：迁完 nova_learned.txt 就在了。
-- 先看要不要迁，要迁才打开反查词典。
-- 返回迁了几个、没迁的几个；已经迁过、或反查词典打不开时返回 nil。出错由调用方兜住。
local migrated = false
function M.migrate()
    if migrated then return nil end
    migrated = true
    if not learned.pending_migration() then return nil end
    local reader = code_reader()
    if not reader then return nil end
    return learned.migrate(reader)
end

return M
