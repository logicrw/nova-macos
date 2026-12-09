-- nova_symbol_lead -- 符号插件选了 / 作前导键时，/ 不再一按就上屏顿号，先等下一个键。
--
-- 只在至少一个启用的符号插件（type: punct）把设置 lead 设成 slash 时生效；一个都没有时整段不管，
-- / 照旧按下即上屏「、」。生效时（输入框是空的、中文标点）：
--   /            输入框出现 /，第一个候选是「、」（punct_translator 给的）；空格上屏「、」。
--   /fh          字母能接成某个分类名的开头就继续收，整串是分类名时出这个分类的符号（nova_phrases）。
--   /ni          接不上任何分类名：先上屏「、」，再把 / 后面打的字母当普通按键重新打一遍 —— /nihao 得到「、你好」。
--   / 后接数字、标点：先上屏「、」，再照常处理这个键；// 是「、」加一个新的 /。
--   /fh 后接标点：先上屏第一个候选（没有候选就上屏「、」），再处理这个键。数字、空格、回车、退格、Esc 照常
--   （打了一半没有候选时，如 /sh，空格原样上屏 /sh、数字不起作用，和拼音没有候选时一样）。
-- 输入框里已经有拼音时按 /，和原来一样，不归这里管。

local phrases_ok, phrases = pcall(require, "nova_phrases")

local SLASH, BACKSPACE, ESCAPE = 0x2f, 0xff08, 0xff1b
local kAccepted, kNoop = 1, 2

local function categories(ctx)
    if not phrases_ok or not phrases.slash_categories then return {} end
    local ok, cats = pcall(phrases.slash_categories, ctx)
    return ok and cats or {}
end

local function has_prefix(cats, prefix)
    for cat in pairs(cats) do
        if cat:sub(1, #prefix) == prefix then return true end
    end
    return false
end

local function first_candidate(ctx)
    local comp = ctx.composition
    if comp and not comp:empty() then
        local seg = comp:back()
        local cand = seg and seg:get_selected_candidate()
        if cand and cand.text ~= "" then return cand.text end
    end
    return nil
end

-- / 本身对应的标点（半角、全角各按方案里的设置，通常是「、」）。
local function slash_text(env)
    local ctx = env.engine.context
    local shape = ctx:get_option("full_shape") and "full_shape" or "half_shape"
    local ok, text = pcall(function()
        local map = env.engine.schema.config:get_map("punctuator/" .. shape)
        local item = map and map:get("/")
        if not item then return nil end
        local value = item:get_value()
        if value then return value.value end
        local m = item:get_map()
        if m then
            local c = m:get_value("commit")
            if c then return c.value end
        end
        local list = item:get_list()
        if list and list.size > 0 then
            local v = list:get_value_at(0)
            return v and v.value
        end
        return nil
    end)
    return (ok and text and text ~= "") and text or "、"
end

-- 上屏 text，清空输入，再把之前收进来的字母重新送进引擎。当前这个键不重送：调用方返回 kNoop，
-- 让它接着走后面的处理器；谁都不要时交给应用（空输入时的数字、英文标点下的符号就是这样上屏的）。
local function commit_and_replay(env, text, letters)
    local ctx = env.engine.context
    -- 先上屏再清空：标点暂存开着时，commit_text 会连同暂存的前文一起上屏；先 clear 会把暂存前文也清掉。
    env.engine:commit_text(text)
    ctx:clear()
    for c in (letters or ""):gmatch("%l") do env.engine:process_key(KeyEvent(c)) end
end

local function processor(key, env)
    if key:release() or key:ctrl() or key:alt() or key:super() then return kNoop end
    local ctx = env.engine.context
    if ctx:get_option("ascii_mode") or ctx:get_option("ascii_punct") then return kNoop end
    local input = ctx.input
    local code = key.keycode
    if input == "" then
        if code ~= SLASH then return kNoop end
        if next(categories(ctx)) == nil then return kNoop end
        ctx:push_input("/")
        return kAccepted
    end
    if input:sub(1, 1) ~= "/" or not input:match("^/%l*$") then return kNoop end
    local cats = categories(ctx)
    if next(cats) == nil then return kNoop end
    local typed = input:sub(2)
    if code >= 0x61 and code <= 0x7a then
        local next_typed = typed .. string.char(code)
        if has_prefix(cats, next_typed) then
            ctx:push_input(string.char(code))
            return kAccepted
        end
        commit_and_replay(env, slash_text(env), typed)
        return kNoop
    end
    if code == BACKSPACE or code == ESCAPE or code == 0x20 or code == 0xff0d or code == 0xff8d then
        return kNoop
    end
    if code >= 0x30 and code <= 0x39 and typed ~= "" then
        return kNoop -- 选第几个符号
    end
    if code > 0x20 and code < 0x7f then
        local text = typed ~= "" and first_candidate(ctx) or nil
        commit_and_replay(env, text or slash_text(env), nil)
        -- 又一个 /：重新送进引擎，回到这里开始新的等待（// 是「、」加一个新的 /）。
        if code == SLASH then
            env.engine:process_key(key)
            return kAccepted
        end
        return kNoop
    end
    return kNoop
end

return processor
