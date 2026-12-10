-- nova_sentences -- 在首选整句后面补多条不同的整句。
--
-- script_translator 只给一条整句，后面都是开头的词。这里对每个音节位置查词，
-- 用词频做 beam search，得到几条完整读法。首选仍是翻译器（带语法模型）的结果。

local bounds = require("nova_bounds")
local dicts = require("nova_dicts")
local learned = require("nova_learned")
local quanpin = require("nova_quanpin")
local hotkeys = require("nova_hotkeys")

local MAX_WORD_SYLLABLES = 6   -- 一次查询覆盖的最长词
local WORDS_PER_SPAN = 6       -- 每段保留的词数
local BEAM = 8                 -- 每个位置保留的路径数
local EXTRA = 5                -- 补几条整句
local CACHE_LIMIT = 600
-- 全拼简拼的音节写成「声母键 + 通配符」两个字符（nVhV），见 nova.schema.yaml 的 abbrev 规则和 nova_quanpin。
-- 它占的位置和完整音节一样宽，后面不跟辅助码。
local WILDCARD = "V"

-- 模糊音的备选由 nova_quanpin 写在 nova_qp_alt：`码:变体,罚分|变体,罚分;...`。
-- variant.cost 默认 2.5 代表一条规则；换算成作用在词频项 exp(weight) 上的衰减（FUZZY_PROB_SCALE = 0.4，
-- 即一条规则 1.0 nat，exp(-1) ≈ 0.368），避免直接从 log(quality) 减去 2.5 压过 quality_len/length 底数
-- 导致所有模糊词排在最生僻的精确词之后（nova-windows#20、nova-macos#11）。
local FUZZY_COST = 2.5
local FUZZY_PROB_SCALE = 0.4
local FUZZY_WORDS_PER_SPAN = 6
local MAX_FUZZY_VARIANTS = 12  -- 含基础键
local MAX_FUZZY_SYLLABLES = 3  -- 更长的词段不展开变体，控制每键查询量
local PARTIAL_OVERVIEW_ALTS = 4  -- 末尾没打完的块先显示几个备选
local COLUMN_ALTS = 4            -- 没有焦点时候选列最多几个备选（面板不要太高），焦点块每页 MAX_ALTS 个
-- 学到的词（nova_learned）排第几位，见 learned_order（偏好分）。
local LEARNED_STEP = 0.001  -- 排第 2 位起的学到的词比原首选低这么多分（整句解码不选它，但它还在这一段的词里）

-- 这段编码里有没有辅助码。简拼音节里的通配符是大写字母，但不是辅助码。
local function has_aux(code)
    local pos = 1
    while pos <= #code do
        local token = code:match("^[a-z][a-z][A-Z]?[A-Z]?", pos) or code:match("^[a-z]" .. WILDCARD, pos)
        if token then
            if #token > 2 then return true end
            pos = pos + #token
        elseif code:find("^%u", pos) then
            return true
        else
            pos = pos + 1
        end
    end
    return false
end

-- tokens[first..last] 的双拼编码，不带辅助码（liRke 是 like）；有简拼、没打完的音节时返回 nil。
local function plain_code(tokens, first, last)
    local parts = {}
    for k = first, last do
        local pair = tokens[k]:match("^[a-z][a-z]")
        if not pair then return nil end
        parts[#parts + 1] = pair
    end
    return table.concat(parts)
end

local learned_order  -- 定义在 lexicon_split 后面

-- 把学到的词按 learned_order 排好的顺序（order）放进一段的词 out（{ {文字, 分数}, ... }，翻译器的顺序）：
-- order 里排在原首选（orig）前面的放到最前面，分数比这一段最高的还高一点；原首选留在原来的位置，
-- 排在它后面的紧跟着它，分数比它低一点（整句解码不选，GPT-2 重选时看得到）。out 里别的词顺序不变。
-- 原首选不在 out 里时（翻译器拿单字拼出来的整句）补进去，好让用户换回去。返回新的表。
local function place_learned(out, order, orig)
    local listed, at = {}, nil
    for i, text in ipairs(order) do
        listed[text] = true
        if text == orig then at = i end
    end
    local before, after, orig_item, best = {}, {}, nil, nil
    for _, item in ipairs(out) do
        if not best or item[2] > best then best = item[2] end
        if item[1] == orig and not orig_item then
            orig_item = item
        elseif not listed[item[1]] then
            local side = orig_item and after or before
            side[#side + 1] = item
        end
    end
    best = best or 0
    -- 原首选不在 out 里：别的词都排在它后面。
    if orig and not orig_item then
        after = before
        before = {}
        orig_item = { orig, best }
    end
    local head = at and at - 1 or #order
    local result = {}
    for i = 1, head do result[#result + 1] = { order[i], best + LEARNED_STEP * (head - i + 1) } end
    for _, item in ipairs(before) do result[#result + 1] = item end
    if at then
        result[#result + 1] = orig_item
        for i = at + 1, #order do result[#result + 1] = { order[i], orig_item[2] - LEARNED_STEP * (i - at) } end
    end
    for _, item in ipairs(after) do result[#result + 1] = item end
    return result
end

-- 返回音节 token 和结尾没打完的字母。全拼（allow_partial）时把末尾单个字母也当一个 token，
-- 由 nova_qp_pend 标记区分它是不是待定音节；双拼仍不把没打完的字母算进来。
local function syllables(input, allow_partial, pend_len)
    local tokens, pos = {}, 1
    while pos <= #input do
        local token = input:match("^[a-z][a-z][A-Z]?[A-Z]?", pos) or input:match("^[a-z]" .. WILDCARD, pos)
        if not token then
            local pending = input:match("^[a-z]$", pos)
            -- 全拼的 1 字节末尾只能是待定音节，不需要等 nova_qp_pend 同步。
            if pending and allow_partial then
                tokens[#tokens + 1] = pending
                return tokens, pending, true
            end
            return pending and tokens or nil, pending or "", false
        end
        tokens[#tokens + 1] = token
        pos = pos + #token
    end
    -- 2 字节码要靠 nova_qp_pend 才知道是“完整音节”还是“猜出来的待定音节”；
    -- 1 字节码本身就是待定（上面已经返回）。标记里的输入长度校验在 func 里做。
    local partial = allow_partial and pend_len and pend_len == 2 and #tokens > 0
        and #tokens[#tokens] == 2
    return tokens, "", partial or false
end

-- nova_qp_alt 解析成 { [码] = { {code=变体, cost=罚分}, ... } }。
local function parse_alt(value)
    local alt = {}
    for entry in value:gmatch("[^;]+") do
        local code, list = entry:match("^([^:]+):(.*)$")
        if code then
            local items = {}
            for item in list:gmatch("[^|]+") do
                local altcode, cost = item:match("^([^,]+),([%d%.]+)$")
                if not altcode then altcode, cost = item, nil end
                if altcode and altcode ~= code then
                    items[#items + 1] = { code = altcode, cost = tonumber(cost) or FUZZY_COST }
                end
            end
            if #items > 0 then alt[code] = items end
        end
    end
    return alt
end

-- 把一串内部码重新切成 token（2 字节音节 + 辅助码，或末尾 1 字节待定音节）。
local function code_tokens(code)
    local out, pos = {}, 1
    while pos <= #code do
        local token = code:match("^[a-z][a-z][A-Z]?[A-Z]?", pos) or code:match("^[a-z]" .. WILDCARD, pos)
        if token then
            out[#out + 1] = token
            pos = pos + #token
        else
            local one = code:match("^[a-z]$", pos)
            if not one then return nil end
            out[#out + 1] = one
            pos = pos + 1
        end
    end
    return out
end

local function token_alts(env, token)
    -- 辅助码和简拼不参与模糊音（v1）：变体只换前两个字节，带大写后缀的码先不做。
    if #token > 2 or token:sub(2, 2) == WILDCARD then return nil end
    return env.alt and env.alt[token]
end

-- 一组 token 的基础键和变体键。变体只替换 1~2 个音节，按罚分排序、去重、限量。
local function variant_keys(env, list)
    if not env.alt_prop or env.alt_prop == "" or #list > MAX_FUZZY_SYLLABLES then return nil end
    local options, any = {}, false
    for i, token in ipairs(list) do
        local alts = token_alts(env, token)
        if alts and #alts > 0 then
            options[i] = alts
            any = true
        end
    end
    if not any then return nil end
    local base = table.concat(list)
    local variants = { { key = base, cost = 0 } }
    local function add(replacements, cost)
        if #variants >= MAX_FUZZY_VARIANTS + 20 then return end
        local parts = {}
        for i, token in ipairs(list) do parts[i] = replacements[i] or token end
        variants[#variants + 1] = { key = table.concat(parts), cost = cost }
    end
    for i, alts in pairs(options) do
        for _, alt in ipairs(alts) do
            if #alt.code == #list[i] then add({ [i] = alt.code }, alt.cost) end
        end
    end
    for i = 1, #list do
        for j = i + 1, #list do
            if options[i] and options[j] then
                for _, a in ipairs(options[i]) do
                    for _, b in ipairs(options[j]) do
                        if #a.code == #list[i] and #b.code == #list[j] then
                            add({ [i] = a.code, [j] = b.code }, a.cost + b.cost)
                        end
                    end
                end
            end
        end
    end
    table.sort(variants, function(a, b)
        if a.cost ~= b.cost then return a.cost < b.cost end
        return a.key < b.key
    end)
    local out, seen = {}, {}
    for _, variant in ipairs(variants) do
        if not seen[variant.key] then
            seen[variant.key] = true
            out[#out + 1] = variant
            if #out >= MAX_FUZZY_VARIANTS then break end
        end
    end
    return #out > 1 and out or nil
end

local function span_variants(env, tokens, first, last)
    local list = {}
    for i = first, last do list[#list + 1] = tokens[i] end
    return variant_keys(env, list)
end

local function span_variants_for_key(env, key)
    local list = code_tokens(key)
    return list and variant_keys(env, list) or nil
end

local function span_has_alt(env, tokens, first, last)
    if not env.alt_prop or env.alt_prop == "" then return false end
    for i = first, last do
        if token_alts(env, tokens[i]) then return true end
    end
    return false
end

-- 只要段内包含可展开模糊音/补全的音节就走词频 beam（单次词段查询在 words_from 里限 MAX_FUZZY_SYLLABLES）。
local function fuzzy_readable(env, tokens, first, last)
    return span_has_alt(env, tokens, first, last)
end

-- 同一段码在不同输入状态（待定猜测 vs 完整音节）下备选不同，缓存键要带上备选签名。
local function alt_signature(env, key)
    if not env.alt_prop or env.alt_prop == "" then return "" end
    local list = code_tokens(key)
    if not list then return "" end
    local parts = {}
    for _, token in ipairs(list) do
        for _, alt in ipairs(token_alts(env, token) or {}) do
            parts[#parts + 1] = string.format("%s,%.1f", alt.code, alt.cost)
        end
    end
    return table.concat(parts, "|")
end

-- 翻译器给的 quality 不只看查询串：librime 用整个输入框的长度做分母
-- （script_translator.cc 里 end_of_input = context->input().length()，quality 加上 quality_len / 它）。
-- 同一段查询，输入框多打一个字母，分数的基数就变了。所以缓存的键要带上输入框长度，
-- 不然整句解码会把不同时刻查到的分数加在一起，结果取决于之前缓存了什么。
local function cache_key(env, key)
    return #env.engine.context.input .. ":" .. key .. "|" .. alt_signature(env, key)
end

-- 翻译器查一段码的结果，按输入框长度现算 quality。
--
-- quality = exp(weight) + initial_quality + quality_len / 输入框长度（script_translator.cc），
-- quality_len 是这个词按正常拼写匹配的码长（table.cc 的 delta_quality_len，简拼和模糊音少记）。
-- 只有最后一项随输入框长度变，所以缓存里存去掉它的部分，用的时候按当前长度加回去：
-- 每打一个音节只需要查新出现的位置，不用把整串重查一遍。
-- quality_len 不能直接读到：第一次查时先记下 quality，等输入框长度变了再查一次，两次的差解出它。
-- 所以每段码最多查两次。翻译器给候选的顺序不随长度变（按码长、用户词、词典顺序），照存。
-- 联想补全（completion）只在码到输入框末尾时出现，字数也和音节数对不上，组句时不要。
local QUERY_LIMIT = 120  -- 用到的最深处是翻页 PAGE_LIMIT * 3 = 108；150 句实测与 300 输出一致
local RAW_LIMIT = 600

-- { {text, end, quality, 序号, nil, 是否联想补全}, ... }，序号从 1 数，整句候选也占一个。
local function query_all(env, key)
    local list = {}
    local seg = Segment(0, #key)
    seg.tags = Set { "abc" }
    local translation = env.translator:query(key, seg)
    if translation then
        local nxt, this = translation:iter()
        local seen = 0
        while seen < QUERY_LIMIT do
            local cand = nxt(this)
            if not cand then break end
            seen = seen + 1
            if cand.type ~= "sentence" then
                list[#list + 1] = { cand.text, cand._end, cand.quality, seen, nil, cand.type == "completion" }
            end
        end
    end
    return list
end

-- key 的候选：{ list = { {text, end, base, 序号, quality_len}, ... } }，base 去掉了长度项。
-- 还没解出 quality_len 时，raw.length 是第一次查询时的输入框长度，base 存的是那时的 quality。
local function raw_words(env, key)
    local length = #env.engine.context.input
    local raw = env.raw[key]
    if raw and (not raw.length or raw.length == length) then return raw end
    if raw then
        local now = {}
        for _, cand in ipairs(query_all(env, key)) do now[cand[1] .. "@" .. cand[2]] = cand[3] end
        for _, word in ipairs(raw.list) do
            local quality = now[word[1] .. "@" .. word[2]]
            local quality_len = word[2]
            if quality then
                quality_len = math.floor((quality - word[3]) / (1 / length - 1 / raw.length) + 0.5)
            end
            word[3] = word[3] - quality_len / raw.length
            word[5] = quality_len
        end
        raw.length = nil
        return raw
    end
    raw = { list = query_all(env, key), length = length }
    if env.raw_size >= RAW_LIMIT then env.raw, env.raw_size = {}, 0 end
    env.raw[key] = raw
    env.raw_size = env.raw_size + 1
    return raw
end

-- 当前输入框长度下的 quality。
local function quality_now(raw, word, length)
    return raw.length and word[3] or word[3] + word[5] / length
end

-- 模糊/补全变体的折后 quality：只对词频项 exp(weight) 乘 exp(-cost * FUZZY_PROB_SCALE)，
-- 保留 librime 的长度底数 quality_len / length，让高频模糊词（真的、意思、思考、神经、则）能正常参与排序。
local function fuzzy_quality(raw, word, length, cost)
    local q = quality_now(raw, word, length)
    local factor = math.exp(-cost * FUZZY_PROB_SCALE)
    local base = (word[5] or word[2]) / length
    if q > base then
        return base + (q - base) * factor
    end
    return q * factor
end

-- 从 tokens[first] 开始的所有词，返回 { [音节数] = { {text, score}, ... } }。
-- 缓存按输入串共用，所以这里不能存绝对位置。
local function words_from(env, tokens, first)
    local last = math.min(#tokens, first + MAX_WORD_SYLLABLES - 1)
    local key = table.concat(tokens, "", first, last)
    local slot = cache_key(env, key)
    local cached = env.cache[slot]
    if cached then return cached end

    local ends, offset = {}, 0
    for i = first, last do
        offset = offset + #tokens[i]
        ends[offset] = i - first + 1
    end
    local length = #env.engine.context.input
    local by_end, seen, exact = {}, {}, {}
    local raw = raw_words(env, key)
    -- 保持翻译器给的顺序：它不是严格按 quality 排的（用户词优先、同权重按词典顺序），
    -- 重排会换掉前 WORDS_PER_SPAN 个里的词。
    for _, word in ipairs(raw.list) do
        local count = ends[word[2]]
        if count and not word[6] then
            local quality = quality_now(raw, word, length)
            local out = by_end[count]
            if not out then out = {}; by_end[count] = out; seen[count] = {}; exact[count] = {} end
            if quality > 0 and #out < WORDS_PER_SPAN and not seen[count][word[1]] then
                local item = { word[1], math.log(quality) }
                seen[count][word[1]] = item
                exact[count][word[1]] = true
                out[#out + 1] = item
            end
        end
    end
    -- 模糊/补全变体按 MAX_FUZZY_SYLLABLES 截断查询窗口，避免长句（4+ 音节）前面完全不查模糊变体。
    local fuzzy_last = math.min(last, first + MAX_FUZZY_SYLLABLES - 1)
    local variants = span_variants(env, tokens, first, fuzzy_last)
    if variants then
        local fuzzy_pool = {}
        for vi = 2, #variants do
            local variant = variants[vi]
            local vraw = raw_words(env, variant.key)
            local per_var = {}
            for _, word in ipairs(vraw.list) do
                local count = ends[word[2]]
                if count and not word[6] then
                    local vprefix = variant.key:sub(1, word[2])
                    -- 只收这段前缀确实发生模糊替换的词：vesidv 的前 1 音节仍是精确 ve，
                    -- 若不跳过会把 ve 第 7..10 名生僻字算进 fuzzy[1]，挤掉真正模糊的 ze（「则」）。
                    if vprefix ~= key:sub(1, word[2]) and (not exact[count] or not exact[count][word[1]]) then
                        local quality = fuzzy_quality(vraw, word, length, variant.cost)
                        if quality > 0 then
                            local pool = fuzzy_pool[count]
                            if not pool then
                                pool = { list = {}, seen = {} }
                                fuzzy_pool[count] = pool
                            end
                            local score = math.log(quality)
                            local item = pool.seen[word[1]]
                            if item then
                                if score > item[2] then item[2] = score end
                            elseif (per_var[count] or 0) < FUZZY_WORDS_PER_SPAN then
                                local added = { word[1], score, #pool.list + 1 }
                                pool.seen[word[1]] = added
                                pool.list[#pool.list + 1] = added
                                per_var[count] = (per_var[count] or 0) + 1
                            end
                        end
                    end
                end
            end
        end
        -- 跨所有模糊变体按折后分数统一取前 FUZZY_WORDS_PER_SPAN 个，再与精确词合并排序，
        -- 避免字母序靠前的低频变体先占满槽位把高频模糊词（如 南方/经常/进行/则是）挤掉。
        for count, pool in pairs(fuzzy_pool) do
            table.sort(pool.list, function(a, b)
                if a[2] ~= b[2] then return a[2] > b[2] end
                return a[3] < b[3]
            end)
            local out = by_end[count]
            if not out then out = {}; by_end[count] = out; seen[count] = {}; exact[count] = {} end
            local limit = math.min(#pool.list, FUZZY_WORDS_PER_SPAN)
            for k = 1, limit do
                local added = { pool.list[k][1], pool.list[k][2], true }
                seen[count][added[1]] = added
                out[#out + 1] = added
            end
            if limit > 0 then
                for idx, item in ipairs(out) do item[4] = idx end
                table.sort(out, function(a, b)
                    if a[2] ~= b[2] then return a[2] > b[2] end
                    return a[4] < b[4]
                end)
                for _, item in ipairs(out) do item[4] = nil end
            end
        end
    end
    -- 词库插件（type: dict）：合并用户启用的专业/自定义词库，按音节段参与整句解码。
    if dicts.has_any() then
        local zrm = ""
        for i = first, last do
            local t = tokens[i]
            if #t < 2 or not t:sub(1, 2):match("^[a-z][a-z]$") then break end
            zrm = zrm .. t:sub(1, 2)
            local extra = dicts.lookup(zrm)
            if extra then
                local count = i - first + 1
                local out = by_end[count]
                if not out then out = {}; by_end[count] = out; seen[count] = {}; exact[count] = {} end
                local top_score = out[1] and out[1][2] or 0
                for _, dw in ipairs(extra) do
                    local bonus = math.min(2.0, math.log(1 + dw[2]) * 0.15)
                    local score = top_score + 0.5 + bonus
                    local item = seen[count][dw[1]]
                    if item then
                        if score > item[2] then item[2] = score end
                    else
                        local added = { dw[1], score }
                        seen[count][dw[1]] = added
                        exact[count][dw[1]] = true
                        table.insert(out, 1, added)
                    end
                end
            end
        end
    end
    -- 学到的词（nova_learned）：按位置规则排进这一段的词里，见 learned_order。
    if learned.has_any() then
        for count = 2, last - first + 1 do
            local order, orig = learned_order(env, tokens, first, first + count - 1)
            if order then by_end[count] = place_learned(by_end[count] or {}, order, orig) end
        end
    end
    for count, out in pairs(by_end) do
        if #out == 0 then by_end[count] = nil end
    end
    if env.cache_size >= CACHE_LIMIT then
        env.cache, env.cache_size, env.weights, env.decoded = {}, 0, {}, {}
    end
    env.cache[slot] = by_end
    env.cache_size = env.cache_size + 1
    return by_end
end

local function best_paths(extensions, beam)
    table.sort(extensions, function(a, b) return a[2] > b[2] end)
    local seen, result = {}, {}
    for _, path in ipairs(extensions) do
        if not seen[path[1]] then
            seen[path[1]] = true
            result[#result + 1] = path
            if #result >= (beam or BEAM) then break end
        end
    end
    return result
end

-- prefix 不为空时只留和它一致的路径：开头这几个字固定，词可以从它们跨到后面（显 + 示器）。
local function sentences(env, tokens, prefix, beam)
    local n = #tokens
    local pending = {}
    for i = 1, n do pending[i] = {} end
    local paths = { [0] = { { "", 0 } } }
    for first = 1, n do
        local starts = paths[first - 1]
        if starts then
            for length, words in pairs(words_from(env, tokens, first)) do
                local bucket = pending[first + length - 1]
                for _, word in ipairs(words) do
                    for _, path in ipairs(starts) do
                        local text = path[1] .. word[1]
                        if not prefix or prefix:sub(1, #text) == text or text:sub(1, #prefix) == prefix then
                            bucket[#bucket + 1] = { text, path[2] + word[2] - env.word_penalty }
                        end
                    end
                end
            end
        end
        if #pending[first] > 0 then
            paths[first] = best_paths(pending[first], beam)
        end
    end
    return paths[n] or {}
end

-- 仅用于 2~4 音节短句的模糊音补充：分离「全精确路径」与「至少用过一次模糊读音的路径」，
-- 避免高词频全精确切分（如 这是+堆得、这是+怼得）把带模糊音的高频组合（如 则是+对的）挤出前几名。
local function fuzzy_sentences(env, tokens, beam)
    local n = #tokens
    local b = beam or 4
    local pending_exact, pending_fuzzy = {}, {}
    for i = 1, n do pending_exact[i], pending_fuzzy[i] = {}, {} end
    local exact_paths = { [0] = { { "", 0 } } }
    local fuzzy_paths = {}
    for first = 1, n do
        local e_starts, f_starts = exact_paths[first - 1], fuzzy_paths[first - 1]
        if e_starts or f_starts then
            for length, words in pairs(words_from(env, tokens, first)) do
                local target = first + length - 1
                local eb, fb = pending_exact[target], pending_fuzzy[target]
                for _, word in ipairs(words) do
                    local is_fuzzy = word[3] == true
                    if e_starts then
                        local bucket = is_fuzzy and fb or eb
                        for _, path in ipairs(e_starts) do
                            bucket[#bucket + 1] = { path[1] .. word[1], path[2] + word[2] - env.word_penalty }
                        end
                    end
                    if f_starts then
                        for _, path in ipairs(f_starts) do
                            fb[#fb + 1] = { path[1] .. word[1], path[2] + word[2] - env.word_penalty }
                        end
                    end
                end
            end
        end
        if #pending_exact[first] > 0 then exact_paths[first] = best_paths(pending_exact[first], b) end
        if #pending_fuzzy[first] > 0 then fuzzy_paths[first] = best_paths(pending_fuzzy[first], b) end
    end
    return fuzzy_paths[n] or {}
end


-- 树状候选 ----------------------------------------------------------------
-- nova_tree 属性：每块一行，`标记\t起\t止\t键\t文字\t备选...`，起止是段内字节偏移。
--   标记末尾的 a数字 是这块已经稳定了几个音节（只供 nova_lm 合并人名用，不再决定冻结）。
--   标记：首字符 1 表示用户选过，0 表示没有；含 f 是焦点块；含 c 是整句解码选了词频较低的词；
--   含 o 是没有焦点时挂着候选列的块（除辅助码筛字外只有一块，见 pick_overview），数字键选它的备选；
--   不带 o 的块也可以带备选（模型开着时给 nova_lm_filter 挑列用），面板不显示；含 u 是解码器拿不准（面板标橙）；
--   含 s 是冻结的块（学到的切分，或选词时冻结的前文），nova_lm_filter 重选首选时不动它；
--   含 x 是辅助码筛完还剩几个字、列成备选等用户选的块，见 choose_by_aux；
--   含 t 是打错键后原样留下的字母块，见 tail_line。
--   a数字 后面还可以跟 p页码/总页数（焦点块的备选分页时）和 h序号（↓/↑ 换词时当前用的是这一页第几个）。
--   文字：`文字\31比例`；备选：`文字\31比例\31止[\31起]`，长度可以和块不同；带起点的是只换光标处
--   一个字的单字备选（起点在块中间）。打错键的备选再带上改好的编码：`文字\31\31止\31起\31编码[\31种类\31整句]`。
--   比例是在同段候选里占的词频比例，不是真实概率，可以为空。
-- nova_pins 属性：每个固定段一行，`起:止:键:h|s:文字`。h 是用户选的；s 是选词时冻结的前文，
--   这样改一处不会让前面的词重新解码；后面的词跟着新选的字重新解码。
-- nova_pins_end 属性：选词时的输入长度，见 parse_pins。
-- nova_open_from 属性：`起点:输入`，刚选的词在段内的起点。它后面的块不冻结，见 frozen_lines。
--   只用一次：选词后重新解码一遍就清掉，之后移动光标整棵树原样保留。
-- nova_cursor 属性：原始字母光标在整个输入里的位置，空表示在末尾。光标所在的块是焦点，
--   在末尾时没有焦点。Rime 自己的光标始终在末尾，见 nova_tree_keys。

local MAX_BLOCK_SYLLABLES = 3  -- 词库有「我很喜欢」这样的短语，块太长就没有东西可选
local MAX_ALTS = 6
local MAX_SAME_LENGTH_ALTS = 4 -- 给别的长度留位置，切分错了才改得了
local MAX_LABELS = 9
-- 换几个上下文窗口（块前后各取几个音节）单独解码，至少这么多个窗口在这块的位置解出别的词，
-- 就算解码器拿不准，面板标橙。评测里比按词频比例标准：标出的块少四成，真错的比例翻倍。
local UNCERTAIN_WINDOWS = 2
local WINDOWS = { { 2, 2 }, { 1, 1 }, { 0, 2 }, { 2, 0 }, { 0, 0 }, { 3, 3 } }

local function char_sub(text, first, last)
    local from = utf8.offset(text, first)
    local to = utf8.offset(text, last + 1)
    if not from or not to then return nil end
    return text:sub(from, to - 1)
end

local function offsets_end(tokens, k)
    local at = 0
    for i = 1, k do at = at + #tokens[i] end
    return at
end

-- 翻译器对这段码的第一个完整候选（带语法模型）。没有时返回 nil。
local function translated(env, key, want, prefix, limit)
    local seg = Segment(0, #key)
    seg.tags = Set { "abc" }
    local translation = env.translator:query(key, seg)
    if translation then
        local nxt, this = translation:iter()
        for _ = 1, limit or 20 do
            local cand = nxt(this)
            if not cand then break end
            if cand._end == #key and utf8.len(cand.text) == want
                and (not prefix or cand.text:sub(1, #prefix) == prefix) then
                return cand.text
            end
        end
    end
end

-- 单独解码 tokens[first..last]。没有模糊变体时优先用翻译器的整句（带语法模型）；
-- 有变体时先按合并后的词频 beam 选，模糊读法才有机会成为块文字。
local function decode(env, tokens, first, last)
    local key = table.concat(tokens, "", first, last)
    local want = last - first + 1
    local fuzzy = fuzzy_readable(env, tokens, first, last) or dicts.matches_tokens(tokens, MAX_WORD_SYLLABLES, first, last)
    if not fuzzy then
        local text = translated(env, key, want)
        if text then return text end
    end
    local sub = {}
    for i = first, last do sub[#sub + 1] = tokens[i] end
    for _, path in ipairs(sentences(env, sub)) do
        if utf8.len(path[1]) == want then return path[1] end
    end
    if fuzzy then return translated(env, key, want) end
    return nil
end

-- 解码 tokens[first..last]，开头必须是 prefix（前面固定段的字），返回 prefix 后面的部分。
-- 改了前面的字，后面要跟着它重新组词：只解后面这段看不到它，整句首选又没带上它。
local function decode_after(env, tokens, first, last, prefix)
    local key = table.concat(tokens, "", first, last)
    local want = last - first + 1
    local fuzzy = fuzzy_readable(env, tokens, first, last) or dicts.matches_tokens(tokens, MAX_WORD_SYLLABLES, first, last)
    if not fuzzy then
        local text = translated(env, key, want, prefix, 100)
        if text then return text:sub(#prefix + 1) end
    end
    local sub = {}
    for i = first, last do sub[#sub + 1] = tokens[i] end
    for _, path in ipairs(sentences(env, sub, prefix)) do
        if utf8.len(path[1]) == want and path[1]:sub(1, #prefix) == prefix then
            return path[1]:sub(#prefix + 1)
        end
    end
    if fuzzy then
        local text = translated(env, key, want, prefix, 100)
        if text then return text:sub(#prefix + 1) end
    end
    return nil
end

-- quality 是一个随查询变化的底数加归一化词频，同一段候选的底数相同。
-- 这里减掉这段里最低的 quality，近似得到词频。只有两三个同音词时会偏向首位。
local function span_weights(env, key, want)
    local slot = cache_key(env, key)
    local cached = env.weights[slot]
    if cached then return cached end
    local top, count, lowest = {}, 0, math.huge
    local length = #env.engine.context.input
    local raw = raw_words(env, key)
    for _, word in ipairs(raw.list) do
        if word[4] > 100 then break end
        if word[2] == #key and utf8.len(word[1]) == want then
            local quality = quality_now(raw, word, length)
            lowest = math.min(lowest, quality)
            if count < WORDS_PER_SPAN and not top[word[1]] then
                top[word[1]] = quality
                count = count + 1
            end
        end
    end
    if lowest == math.huge then lowest = 0 end
    local variants = span_variants_for_key(env, key)
    if variants then
        local pool, seen = {}, {}
        for vi = 2, #variants do
            local variant = variants[vi]
            local vraw = raw_words(env, variant.key)
            local per_var = 0
            for _, word in ipairs(vraw.list) do
                if word[4] > 100 or per_var >= FUZZY_WORDS_PER_SPAN then break end
                if word[2] == #variant.key and utf8.len(word[1]) == want and not top[word[1]] then
                    local quality = fuzzy_quality(vraw, word, length, variant.cost)
                    if quality > 0 then
                        local item = seen[word[1]]
                        if item then
                            if quality > item[2] then item[2] = quality end
                        else
                            local added = { word[1], quality, #pool + 1 }
                            seen[word[1]] = added
                            pool[#pool + 1] = added
                            per_var = per_var + 1
                        end
                    end
                end
            end
        end
        table.sort(pool, function(a, b)
            if a[2] ~= b[2] then return a[2] > b[2] end
            return a[3] < b[3]
        end)
        for k = 1, math.min(#pool, FUZZY_WORDS_PER_SPAN) do
            top[pool[k][1]] = pool[k][2]
        end
    end
    local weights = {}
    for text, quality in pairs(top) do
        local weight = quality - lowest
        if weight > 0 then weights[text] = weight end
    end
    env.weights[slot] = weights
    return weights
end

-- text 占这组候选词频的比例（0-100），不在里面时返回 nil。
local function share_of(weights, text)
    local own = weights[text]
    if not own then return nil end
    local total = 0
    for _, weight in pairs(weights) do total = total + weight end
    if total <= 0 then return nil end
    return math.floor(own * 100 / total + 0.5)
end

-- 把 tokens[first..last] 的文字切成词块，取词库里最长的词。
local function split_blocks(env, tokens, first, last, text, blocks)
    local i = first
    while i <= last do
        local by_length = words_from(env, tokens, i)
        local length = 1
        if dicts.has_any() or learned.has_any() then
            for try = math.min(MAX_WORD_SYLLABLES, last - i + 1), 2, -1 do
                local piece = char_sub(text, i - first + 1, i - first + try)
                if piece and (dicts.has_word(piece) or learned.has(plain_code(tokens, i, i + try - 1) or "", piece)) then
                    length = try; break
                end
            end
        end
        if length == 1 then
            for try = math.min(MAX_BLOCK_SYLLABLES, last - i + 1), 2, -1 do
                local piece = char_sub(text, i - first + 1, i - first + try)
                for _, word in ipairs(by_length[try] or {}) do
                    if word[1] == piece then length = try; break end
                end
                if length > 1 then break end
            end
        end
        local piece = char_sub(text, i - first + 1, i - first + length)
        blocks[#blocks + 1] = { pinned = false, first = i, last = i + length - 1, text = piece }
        i = i + length
    end
end

-- extra 是原样保留的块（学到的切分，或输入没变时的整棵树），写在用户的固定段前面，同一位置以用户的为准。
local function parse_pins(env, tokens, offsets, input, extra)
    local value = (extra or "") .. (env.engine.context:get_property("nova_pins") or "")
    local start_at, end_at, aux_end_at = {}, {}, {}
    for i = 1, #tokens do
        start_at[offsets[i]] = i
        end_at[offsets[i] + #tokens[i]] = i
        -- 选词后接着打的大写辅助码并进最后一个音节（hk → hkK），用户选的段终点落在辅助码前面。
        for at = offsets[i] + 2, offsets[i] + #tokens[i] - 1 do aux_end_at[at] = i end
    end
    local pins = {}
    -- 选词时的最后一块在继续打字后要能和新字母组词，不再冻结。
    local open_end = tonumber(env.engine.context:get_property("nova_pins_end") or "")
    for from_s, to_s, key, kind, text in value:gmatch("(%d+):(%d+):([^:]*):([hs]):([^\n]*)") do
        local from, to = tonumber(from_s), tonumber(to_s)
        local i, j = start_at[from], end_at[to]
        -- 用户选好的字不因后补的辅助码作废，前提是辅助码和它对得上（货号 + K）；
        -- 对不上（选了好又补 K）说明用户要换字，和 s 段一样按辅助码重新筛选。
        if not j and kind == "h" and i and aux_end_at[to] then
            local k = aux_end_at[to]
            for _, word in ipairs(words_from(env, tokens, i)[k - i + 1] or {}) do
                if word[1] == text then j = k; break end
            end
        end
        local reopened = kind == "s" and to == open_end and #input > open_end
        if i and j and not reopened and input:sub(from + 1, to) == key and utf8.len(text) == j - i + 1 then
            pins[i] = { last = j, text = text, chosen = kind == "h" }
        end
    end
    return pins
end

-- 解码器整句的分词，换算成音节下标 { {first, last}, ... }。不是整句（整串是词库里的一个词）时整串算一块。
local function decoder_spans(cand, tokens)
    if utf8.len(cand.text) ~= #tokens then return nil end
    local ok, sentence = pcall(function() return cand:get_genuine():to_sentence() end)
    if not (ok and sentence) then return { { 1, #tokens } } end
    local lengths = sentence.word_lengths
    if type(lengths) ~= "table" or #lengths == 0 then return nil end
    local spans, pos, k = {}, 0, 0
    for _, length in ipairs(lengths) do
        pos = pos + length
        local start = k + 1
        while k < #tokens and offsets_end(tokens, k + 1) <= pos do k = k + 1 end
        if k < start then return nil end
        spans[#spans + 1] = { start, k }
    end
    if k ~= #tokens then return nil end
    return spans
end

-- 词表（jieba 词典的两字以上词条和词频）：解码器的词库里有很多短语（我再也不、变成了），
-- 三字以上的词不在词表里时，在词内部按词频重新切，成语在词表里所以保持完整。
-- 整个词表存成一个按字节排好序的字符串（`词\t词频\n`），二分查找。
-- 不用 table：几十万条的表会让每次垃圾回收都扫一遍，打字明显变慢。
local lexicon_data, lexicon_total = nil, 0

local function bytes_less(a, b)
    for i = 1, math.min(#a, #b) do
        local x, y = a:byte(i), b:byte(i)
        if x ~= y then return x < y end
    end
    return #a < #b
end

local function lexicon_count(word)
    local data = lexicon_data
    if not data then return nil end
    local lo, hi = 1, #data + 1 -- 行首的范围 [lo, hi)
    while lo < hi do
        local mid = (lo + hi) // 2
        local start = lo
        if mid > lo then
            start = data:find("\n", mid - 1, true) + 1
            if start >= hi then start = lo end
        end
        local tab = data:find("\t", start, true)
        local key = data:sub(start, tab - 1)
        local line_end = data:find("\n", tab, true)
        if key == word then return tonumber(data:sub(tab + 1, line_end - 1)) end
        if bytes_less(key, word) then lo = line_end + 1 else hi = start end
    end
    return nil
end

local function load_lexicon()
    if lexicon_data then return end
    -- 用户目录里的优先，没有就用安装包带的（共享目录）。
    local f
    for _, dir in ipairs({ rime_api.get_user_data_dir(), rime_api.get_shared_data_dir() }) do
        f = io.open(dir .. "/nova_lexicon.txt", "r")
        if f then break end
    end
    if not f then lexicon_data = false; return end
    lexicon_data = f:read("a")
    f:close()
    lexicon_total = tonumber(lexicon_data:match("^#total\t(%d+)\n")) or 0
    if lexicon_total <= 0 then lexicon_data = false end
end

-- 返回 piece 的切法（字数列表），不需要切时返回 nil。
local function lexicon_split(piece)
    local n = utf8.len(piece)
    if n < 3 or not lexicon_data or lexicon_count(piece) then return nil end
    local chars = {}
    for _, code in utf8.codes(piece) do chars[#chars + 1] = utf8.char(code) end
    local log_total = math.log(lexicon_total)
    local best = { [0] = { 0, {} } }
    for i = 0, n - 1 do
        if best[i] then
            local word = ""
            for j = i + 1, n do
                word = word .. chars[j]
                local count = lexicon_count(word) or (j - i == 1 and 1 or nil)
                if count then
                    local score = best[i][1] + math.log(count) - log_total
                    if not best[j] or score > best[j][1] then
                        local lengths = { table.unpack(best[i][2]) }
                        lengths[#lengths + 1] = j - i
                        best[j] = { score, lengths }
                    end
                end
            end
        end
    end
    local lengths = best[n][2]
    local singles = 0
    for _, length in ipairs(lengths) do if length == 1 then singles = singles + 1 end end
    -- 切出来一半以上是单字（颜值爆表、小矮人）多半是词表太旧，不切。
    if #lengths < 2 or singles * 2 > n then return nil end
    return lengths
end

-- 学到的词 ---------------------------------------------------------------
-- 学到的词（nova_learned，用户明确选过的词）在查一段编码的词时并进去（words_from、span_words），整段的首选在
-- 建树时换（apply_learned），整段输入的第 2 位起由 nova_pairs_filter 放（nova_learned_order 属性）。
-- 排第几位（对一段编码，单独打或在句子里的一个词段都一样），设原首选是翻译器对这段编码给出的第一个同样长度的候选。
-- 学到的词和原首选按「偏好分」比，分高的在前：
--   原首选的分 = log10(它在 nova_lexicon.txt 的次数 + 1)；
--   学到的词的分 = log10(它自己在词表的次数 + 1) + 手动选过的次数（nova_learned 的 picks）。
-- 所以词频越高的原首选要选越多次才让位（生僻的选 1 次、几百次的选 2 到 3 次、「我们」这种要选 5 次以上），
-- 分没超过原首选的学到的词排在它后面；被退回的排在最后。分一样时原首选在前，学到的词之间最近手动选的在前。

local function lexicon_score(text)
    return text and math.log((lexicon_count(text) or 0) + 1, 10) or 0
end

-- 打了辅助码的音节（比 2 个字母长），char 要在「音节 + 辅助码」的翻译器结果里（辅助码绝对优先）。查询走 raw_words 的缓存。
local function aux_allows(env, token, char)
    if #token <= 2 then return true end
    local chars = env.aux_chars[token]
    if not chars then
        chars = {}
        for _, word in ipairs(raw_words(env, token).list) do
            if word[2] == #token and not word[6] then chars[word[1]] = true end
        end
        env.aux_chars[token] = chars
    end
    return chars[char] == true
end

-- 原首选：翻译器对 key 给出的第一个 want 个字的候选（带语法模型；生僻的编码可能是拿单字拼出来的整句）。
-- 只在这一段有学到的词时才查，按输入框长度缓存。
local function original_top(env, key, want)
    local slot = cache_key(env, key) .. "#" .. want
    local text = env.orig[slot]
    if text == nil then
        text = translated(env, key, want) or false
        env.orig[slot] = text
    end
    return text or nil
end

-- tokens[first..last] 学到的词按偏好分排好的顺序：分超过原首选的学到的词、原首选、其余学到的词、被退回的。
-- 这一段里打了辅助码的音节，学到的词对应的字要在「音节 + 辅助码」的翻译器结果里，不在的这个词不算。
-- 返回 { 文字... }、原首选（翻译器给不出时是 nil）、原首选是不是仍排第 1 位；这一段没有学到的词时返回 nil。
learned_order = function(env, tokens, first, last)
    local code = plain_code(tokens, first, last)
    local entries = code and learned.lookup(code)
    if not entries then return nil end
    local active, rejected = {}, {}
    for _, entry in ipairs(entries) do
        local allowed, k = true, first
        for _, c in utf8.codes(entry.text) do
            if not aux_allows(env, tokens[k], utf8.char(c)) then allowed = false break end
            k = k + 1
        end
        if allowed then
            if entry.rejected then
                rejected[#rejected + 1] = entry.text
            else
                active[#active + 1] = { text = entry.text, score = lexicon_score(entry.text) + (entry.picks or 1) }
            end
        end
    end
    if #active + #rejected == 0 then return nil end
    local orig = original_top(env, table.concat(tokens, "", first, last), last - first + 1)
    local orig_score = orig and lexicon_score(orig) or -math.huge
    -- 稳定排序：分高的在前，分一样的保持最近手动选的在前。
    for i, item in ipairs(active) do item.index = i end
    table.sort(active, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return a.index < b.index
    end)
    local order, seen = {}, {}
    local function add(text)
        if text and not seen[text] then
            seen[text] = true
            order[#order + 1] = text
        end
    end
    for _, item in ipairs(active) do
        if item.score > orig_score then add(item.text) end
    end
    add(orig)
    for _, item in ipairs(active) do add(item.text) end
    for _, text in ipairs(rejected) do add(text) end
    return order, orig, order[1] == orig
end

-- 按解码器的分词切 tokens[first..last]，跨过边界的词在边界处截断；超长的词再细分。
local function split_by_decoder(env, tokens, first, last, text, spans, blocks)
    for _, span in ipairs(spans) do
        local a, b = math.max(span[1], first), math.min(span[2], last)
        if a <= b then
            local piece = char_sub(text, a - first + 1, b - first + 1)
            -- 学到的词、词库插件里的词不再按词表切。
            local lengths = not (learned.has_text(piece) or dicts.has_word(piece)) and lexicon_split(piece)
            if lengths then
                for _, length in ipairs(lengths) do
                    blocks[#blocks + 1] = { pinned = false, first = a, last = a + length - 1,
                                            text = char_sub(piece, 1, length) }
                    piece = char_sub(piece, length + 1, utf8.len(piece)) or ""
                    a = a + length
                end
            elseif b - a + 1 > MAX_WORD_SYLLABLES then
                split_blocks(env, tokens, a, b, piece, blocks)
            else
                blocks[#blocks + 1] = { pinned = false, first = a, last = b, text = piece }
            end
        end
    end
end

-- redecode 是伸缩块时让出音节的那一段（音节下标 { first, last }）：不取首选里的字，单独解码，
-- 这样词不会越过用户定的边界。
local function build_blocks(env, tokens, pins, default_text, spans, redecode)
    local blocks, n, i = {}, #tokens, 1
    local before -- 紧挨在前面的固定段
    while i <= n do
        if pins[i] then
            blocks[#blocks + 1] = { pinned = pins[i].chosen, frozen = not pins[i].chosen,
                                    first = i, last = pins[i].last, text = pins[i].text }
            before = { first = i, text = pins[i].text }
            i = pins[i].last + 1
        else
            local stop = i
            while stop < n and not pins[stop + 1] do stop = stop + 1 end
            -- 优先取整句首选里对应的字，它带着前后文；首选字数对不上音节时（词库里的「喜欢你」）
            -- 才单独解码这一段。首选和前面的固定段对不上时（用户改了那里的字），
            -- 带着固定段一起解码，后面的字才能跟它组词。
            local text, from_default
            -- 始终优先用引擎首选整句的字（带语法模型）。模糊音的读法通过备选和后面的
            -- GPT-2 repick 参与，不在这里用词频 beam 顶掉首选，免得正常打字被改坏。
            if redecode and i <= redecode.last and stop >= redecode.first then
                text = decode(env, tokens, i, stop)
            elseif default_text and not (before and char_sub(default_text, before.first, i - 1) ~= before.text) then
                text = char_sub(default_text, i, stop)
                from_default = true
            elseif before then
                text = decode_after(env, tokens, before.first, stop, before.text)
            end
            text = text or decode(env, tokens, i, stop)
            if not text then return nil end
            before = nil
            if from_default and spans then
                split_by_decoder(env, tokens, i, stop, text, spans, blocks)
            else
                split_blocks(env, tokens, i, stop, text, blocks)
            end
            i = stop + 1
        end
    end
    return blocks
end

-- 焦点块的备选：先放同样长度的词，再每种长度放一个，用来重新切分。
-- 光标停在多字词里的某个字上时，先列这个字的同音单字：只换这一个字，词里其他字不动。
-- 备选带上起点，和块的起点不同，nova_tree_keys 据此只固定这个字。
local MAX_CHAR_ALTS = 4

local function char_alternatives(env, tokens, offsets, block, k, result, seen)
    local current = char_sub(block.text, k - block.first + 1, k - block.first + 1)
    -- 光标停在多字词非末字（如「先进」里的「先」）时，允许选这个单字本身来把词拆开、让后面重新解码。
    local allow_current = k < block.last
    local weights = span_weights(env, tokens[k], 1)
    local has_current = false
    for _, word in ipairs(words_from(env, tokens, k)[1] or {}) do
        if #result >= MAX_CHAR_ALTS then break end
        if (allow_current or word[1] ~= current) and utf8.len(word[1]) == 1 then
            result[#result + 1] = { text = word[1], from = offsets[k], to = offsets[k] + #tokens[k],
                                    share = share_of(weights, word[1]) }
            if k == block.first and seen then seen[word[1]] = true end
            if word[1] == current then has_current = true end
        end
    end
    if allow_current and not has_current and current ~= "" then
        local item = { text = current, from = offsets[k], to = offsets[k] + #tokens[k],
                       share = share_of(weights, current) }
        if #result >= MAX_CHAR_ALTS then result[MAX_CHAR_ALTS] = item else result[#result + 1] = item end
        if k == block.first and seen then seen[current] = true end
    end
end

local function parse_qp_map(prop)
    if not prop or prop == "" then return nil end
    local out = {}
    for num in prop:gmatch("%d+") do out[#out + 1] = tonumber(num) end
    return #out > 0 and out or nil
end

local function qp_raw_slice(env, from, to)
    if not env.is_quanpin or not env.qp_raw or not env.qp_map then return nil end
    local r1, r2 = env.qp_map[from + 1], env.qp_map[to + 1]
    if not r1 or not r2 or r2 <= r1 then return nil end
    return env.qp_raw:sub(r1 + 1, r2)
end

local function add_quanpin_span_splits(env, tokens, offsets, first, last, result, seen, limit_per_code)
    if last - first + 1 > 4 then return 0 end
    local raw_pieces, codes = {}, {}
    for k = first, last do
        local tok = tokens[k]
        if #tok ~= 2 or not tok:match("^[a-z][a-z]$") then return 0 end
        local f, t = offsets[k], offsets[k] + #tok
        local piece = qp_raw_slice(env, f, t)
        if not piece or not piece:match("^%l+$") then return 0 end
        raw_pieces[#raw_pieces + 1] = piece
        codes[#codes + 1] = tok
    end
    local splits = quanpin.alt_splits_for_span(raw_pieces, codes)
    if not splits then return 0 end
    local from = offsets[first]
    local to = offsets[last] + #tokens[last]
    local seg_input = env.seg_input or ""
    local whole = (from == 0 and to == #seg_input)
    local total_added = 0
    for _, alt_zrm in ipairs(splits) do
        local want_chars = #alt_zrm // 2
        local added = 0
        for _, word in ipairs(raw_words(env, alt_zrm).list) do
            if added >= limit_per_code or #result >= MAX_ALTS then break end
            if word[2] == #alt_zrm and utf8.len(word[1]) == want_chars and not seen[word[1]] then
                seen[word[1]] = true
                local rewrite = not whole and (seg_input:sub(1, from) .. alt_zrm .. seg_input:sub(to + 1)) or nil
                result[#result + 1] = { text = word[1], to = to, code = rewrite }
                added = added + 1
                total_added = total_added + 1
            end
        end
    end
    return total_added
end

local function add_quanpin_split_alts(env, tokens, offsets, block, result, seen)
    if not env.is_quanpin or block.aux_words then return end
    add_quanpin_span_splits(env, tokens, offsets, block.first, block.last, result, seen, 2)
    -- 整串 2–4 音节被误切成分散多块时（如 xinxianquan -> 新|县|权、qiongxiongjie -> 穷|凶|姐），
    -- 在首块也尝试整串重切，让「信息安全」「穷凶极恶」「宫颈癌」「档案馆」直接出现在备选里。
    if block.first == 1 and block.last < #tokens and #tokens <= 4 then
        add_quanpin_span_splits(env, tokens, offsets, 1, #tokens, result, seen, 2)
    end
end

local function alternatives(env, tokens, offsets, block, cursor_syllable)
    local result, seen = {}, { [block.text] = true }
    if cursor_syllable and block.last > block.first then
        char_alternatives(env, tokens, offsets, block, cursor_syllable, result, seen)
    end
    local by_length = words_from(env, tokens, block.first)
    local function add(length, limit)
        local last = block.first + length - 1
        if last > #tokens then return end
        local key = table.concat(tokens, "", block.first, last)
        local added = 0
        for _, word in ipairs(by_length[length] or {}) do
            if added >= limit or #result >= MAX_ALTS then return end
            if not seen[word[1]] and utf8.len(word[1]) == length then
                seen[word[1]] = true
                result[#result + 1] = { text = word[1], to = offsets[last] + #tokens[last],
                                        share = share_of(span_weights(env, key, length), word[1]) }
                added = added + 1
            end
        end
    end
    local length = block.last - block.first + 1
    if env.is_quanpin and not block.aux_words and (length <= 4 or (block.first == 1 and #tokens <= 4)) then
        add(length, 2)
        add_quanpin_split_alts(env, tokens, offsets, block, result, seen)
    end
    add(length, MAX_SAME_LENGTH_ALTS)
    if length >= 2 and length <= 4 and not block.aux_words and span_has_alt(env, tokens, block.first, block.last)
        and (length > MAX_FUZZY_SYLLABLES or #result < 2) then
        local sub = {}
        for i = block.first, block.last do sub[#sub + 1] = tokens[i] end
        local composed_to = offsets[block.last] + #tokens[block.last]
        local added_composed = 0
        for _, path in ipairs(fuzzy_sentences(env, sub, 4)) do
            if added_composed >= 2 or #result >= MAX_ALTS then break end
            if utf8.len(path[1]) == length and not seen[path[1]] then
                seen[path[1]] = true
                result[#result + 1] = { text = path[1], to = composed_to }
                added_composed = added_composed + 1
            end
        end
    end
    for other = length - 1, 1, -1 do add(other, 1) end
    for other = length + 1, MAX_BLOCK_SYLLABLES do add(other, 1) end
    add(length, MAX_ALTS)
    return result
end

-- key 这段编码下长度为 want 的词，按翻译器的顺序，最多 limit 个。翻页时用，比 words_from 深。
-- 模糊变体的词跨变体按折后 quality 排序后接在精确音后面，同文字去重。
local function span_words(env, key, want, limit)
    local words, seen = {}, {}
    for _, word in ipairs(raw_words(env, key).list) do
        if #words >= limit or word[4] > limit * 3 then break end
        if word[2] == #key and utf8.len(word[1]) == want and not seen[word[1]] then
            seen[word[1]] = true
            words[#words + 1] = word[1]
        end
    end
    local variants = span_variants_for_key(env, key)
    if variants and #words < limit then
        local length = #env.engine.context.input
        local per_cap = math.min(limit, 12)
        local pool, pseen = {}, {}
        for vi = 2, #variants do
            local variant = variants[vi]
            local vraw = raw_words(env, variant.key)
            local per_var = 0
            for _, word in ipairs(vraw.list) do
                if per_var >= per_cap or word[4] > limit * 3 then break end
                if word[2] == #variant.key and utf8.len(word[1]) == want and not seen[word[1]] then
                    local quality = fuzzy_quality(vraw, word, length, variant.cost)
                    if quality > 0 then
                        local item = pseen[word[1]]
                        if item then
                            if quality > item[2] then item[2] = quality end
                        else
                            local added = { word[1], quality, #pool + 1 }
                            pseen[word[1]] = added
                            pool[#pool + 1] = added
                            per_var = per_var + 1
                        end
                    end
                end
            end
        end
        table.sort(pool, function(a, b)
            if a[2] ~= b[2] then return a[2] > b[2] end
            return a[3] < b[3]
        end)
        for _, item in ipairs(pool) do
            if #words >= limit then break end
            if not seen[item[1]] then
                seen[item[1]] = true
                words[#words + 1] = item[1]
            end
        end
    end
    -- 学到的词（nova_learned）按位置规则排进来，和 words_from 一样，见 learned_order。
    local list = want >= 2 and learned.has_any() and code_tokens(key)
    local order, orig = nil, nil
    if list and #list == want then order, orig = learned_order(env, list, 1, #list) end
    if order then
        local items = {}
        for _, text in ipairs(words) do items[#items + 1] = { text, 0 } end
        words = {}
        for _, item in ipairs(place_learned(items, order, orig)) do
            if #words >= limit then break end
            words[#words + 1] = item[1]
        end
    end
    return words
end

local PAGE_LIMIT = 36  -- 翻页时最多列多少个备选

-- 焦点块的全部备选。光标在块中间（选中了一个字）时第一页先列这个字的单字，再列同长度、别的长度的词，
-- 后面接更多的单字和同长度词；光标在块末尾（Tab、点击、翻候选列落在这里，选中的是整块）时整词在前，
-- 单字接在所有词后面：用户要改的多半是整个词。
local function all_alternatives(env, tokens, offsets, block, cursor_syllable, whole)
    local result = alternatives(env, tokens, offsets, block, not whole and cursor_syllable or nil)
    local seen = { [block.text] = true }
    for _, alt in ipairs(result) do seen[alt.text .. ":" .. (alt.from or "")] = true end
    local function more(last, from, list)
        for _, text in ipairs(list) do
            if #result >= PAGE_LIMIT then return end
            local id = text .. ":" .. (from or "")
            if not seen[id] and text ~= block.text then
                seen[id] = true
                result[#result + 1] = { text = text, from = from, to = offsets[last] + #tokens[last] }
            end
        end
    end
    local length = block.last - block.first + 1
    local function more_chars()
        if not (cursor_syllable and length > 1) then return end
        local current = char_sub(block.text, cursor_syllable - block.first + 1, cursor_syllable - block.first + 1)
        local allow_current = cursor_syllable < block.last
        local chars = {}
        for _, text in ipairs(span_words(env, tokens[cursor_syllable], 1, PAGE_LIMIT)) do
            if allow_current or text ~= current then chars[#chars + 1] = text end
        end
        more(cursor_syllable, offsets[cursor_syllable], chars)
    end
    if not whole then more_chars() end
    more(block.last, nil, span_words(env, table.concat(tokens, "", block.first, block.last), length, PAGE_LIMIT))
    if whole then more_chars() end
    return result
end

-- 光标前一个字母所在的块和音节（光标在开头时取第一个字母），以及光标是不是正好在块末尾。
-- 没有焦点或在没打完的字母上时返回 nil。
local function focused_index(env, blocks, offsets, tokens, seg)
    local cursor = tonumber(env.engine.context:get_property("nova_cursor") or "")
    if not cursor then return nil end
    cursor = math.max(cursor - seg._start - 1, 0)
    for i, block in ipairs(blocks) do
        for k = block.first, block.last do
            if cursor >= offsets[k] and cursor < offsets[k] + #tokens[k] then
                -- 第三个返回值：光标正好在块末尾，选中的是整块，见 all_alternatives。
                return i, k, cursor + 1 == offsets[block.last] + #tokens[block.last]
            end
        end
    end
    return nil
end

local function field(...)
    local parts = { ... }
    for i = 1, select("#", ...) do parts[i] = parts[i] == nil and "" or tostring(parts[i]) end
    return table.concat(parts, "\31", 1, select("#", ...))
end

-- 有几个上下文窗口在这块的位置解出了别的词。窗口就是整句时跳过（和整句解码一样）。
local function window_disagreements(env, block, tokens)
    local disagree = 0
    for _, w in ipairs(WINDOWS) do
        local a, b = math.max(1, block.first - w[1]), math.min(#tokens, block.last + w[2])
        if not (a == 1 and b == #tokens) then
            local slot = cache_key(env, table.concat(tokens, "", a, b))
            local text = env.decoded[slot]
            if text == nil then
                text = decode(env, tokens, a, b) or false
                env.decoded[slot] = text
            end
            if text and char_sub(text, block.first - a + 1, block.last - a + 1) ~= block.text then
                disagree = disagree + 1
            end
        end
    end
    return disagree
end

-- 块的词频比例，整句解码是否选了词频较低的词（紫），以及解码器是否拿不准（橙）。
-- 紫的块不再标橙：语法推翻了词频的地方多半是对的，评测里窗口不一致时紫块错 20%，其他块错 43%。
local function measure_block(env, block, tokens)
    local key = table.concat(tokens, "", block.first, block.last)
    local weights = span_weights(env, key, block.last - block.first + 1)
    block.key = key
    block.share = not block.pinned and share_of(weights, block.text) or nil
    -- 一两个字的词不在词频最高的几个里，多半选错了，比例记 0。
    -- 三个字的常是短语，词库里排得靠后不代表错。
    if not block.pinned and block.last - block.first < 2 and next(weights) and not weights[block.text] then
        block.share = 0
    end
    block.corrected = false
    -- 学到的切法（apply_bounds）是用户定的，词频低也不算选错，不列备选。
    if block.share and not block.learned then
        for text in pairs(weights) do
            if text ~= block.text and (share_of(weights, text) or 0) > block.share then block.corrected = true; break end
        end
    end
    -- nova_lm 插件开着时由它按 GPT-2 标橙，这里的窗口解码（每块好几次整段查询）就省掉。
    block.disagree = not block.pinned and not env.lm_orange and window_disagreements(env, block, tokens) or 0
    block.uncertain = not block.corrected and not block.aux_words and block.disagree >= UNCERTAIN_WINDOWS
end

-- 没有焦点时面板上只有一列候选：挂在最后一个选过的块右边、最左边的可疑块（橙、紫）下面，
-- 选完这块变绿，下一次出树时列自然移到右边下一个可疑块，右边没有就收起；没有可疑块时挂在末尾没打完的块下面。
-- 单块短词、全拼整串重切出整词的首块优先。按左边找而不是按最可疑找：继续打字时左边的块最稳，列不会来回跳。
-- 辅助码筛字的块例外：编号全给它，别的块不给备选。
-- nova_lm 插件开着时橙块由它定（这里的 uncertain 恒为假），所以给每个没固定的块都把列表放进
-- block.listed（树里带上、但不标 o），由 nova_lm_filter 挑出挂列的那一块，见 nova_lm.cc。
-- 双拼简拼（sp_abbrev）末尾单声母不自动弹备选，免得候选框每敲一字一闪一收（需要换字按 Tab/↓）。
local function pick_overview(env, blocks, tokens, offsets, partial)
    local context = env.engine and env.engine.context
    local mode = context and context:get_property("nova_overview_mode") or ""
    if mode == "off" then return end
    -- 辅助码筛完还剩几个字的块：编号全给它，按词库顺序列出，别的块这时不给备选。
    local aux_labels = 0
    for _, block in ipairs(blocks) do
        if block.aux_words then
            local last = block.last
            local weights = span_weights(env, block.key, last - block.first + 1)
            local alts = {}
            for _, text in ipairs(block.aux_words) do
                if aux_labels + #alts >= MAX_LABELS then break end
                if text ~= block.text then
                    alts[#alts + 1] = { text = text, to = offsets[last] + #tokens[last], share = share_of(weights, text) }
                end
            end
            if #alts > 0 then block.overview = alts end
            aux_labels = aux_labels + #alts
        end
    end
    if aux_labels > 0 or mode == "focus_only" then return end
    local function list_of(block, limit)
        local alts = alternatives(env, tokens, offsets, block)
        for i = #alts, limit + 1, -1 do alts[i] = nil end
        return #alts > 0 and alts or nil
    end
    -- 单块短词自适应（短词组直选直上屏，继续连打成多块后自动收起回到整句视图）：
    -- 仅当整串输入为单一非固定、非辅助码块时，直接常显同音备选（和候选列一样最多 COLUMN_ALTS 个）。
    if #blocks == 1 and not partial then
        local block = blocks[1]
        if not block.pinned then block.overview = list_of(block, COLUMN_ALTS) end
        return
    end
    -- 1. 全拼整串（2–4 音节）被误切为多块时，若存在合法整串重切实词（如 xinxianquan -> 信息安全、
    -- qiongxiongjie -> 穷凶极恶、gongjingai -> 宫颈癌、danganguan -> 档案馆），直接挂在首块常显备选，免按 Tab。
    -- 比可疑块优先：整串打成一个词时用户要的多半就是它。
    local placed = false
    if env.is_quanpin and #blocks > 1 and #tokens <= 4 and not partial and not blocks[1].pinned then
        local whole_alts, whole_seen = {}, {}
        for _, b in ipairs(blocks) do whole_seen[b.text] = true end
        if add_quanpin_span_splits(env, tokens, offsets, 1, #tokens, whole_alts, whole_seen, 2) > 0 then
            for i = #whole_alts, COLUMN_ALTS + 1, -1 do whole_alts[i] = nil end
            blocks[1].overview = whole_alts
            placed = true
        end
    end
    -- 2. 最左边的可疑块，只找最后一个选过的块右边的：选完一块，列往右走到下一个；右边改完就收起，
    --    不回头挂到左边（左边常是跟着选词重算才变色的块，列跳回去用户会觉得莫名其妙），想改按 Shift+Tab。
    local last_pinned = 0
    for i, block in ipairs(blocks) do if block.pinned then last_pinned = i end end
    local function first_suspicious(from, to)
        for i = from, to do
            local block = blocks[i]
            if not block.pinned and (block.uncertain or block.corrected) then
                block.overview = list_of(block, COLUMN_ALTS)
                if block.overview then return true end
            end
        end
        return false
    end
    placed = placed or first_suspicious(last_pinned + 1, #blocks)
    -- 3. 末尾没打完的块：用户这会儿就在打它。
    if not placed and partial and #blocks > 0 then
        local block = blocks[#blocks]
        if block.last == #tokens and not block.pinned then
            block.overview = list_of(block, PARTIAL_OVERVIEW_ALTS)
            placed = block.overview ~= nil
        end
    end
    -- 模型开着时，别的块也带上列表，模型标橙的块可能不是这里挑的那块。
    if env.lm_orange then
        for _, block in ipairs(blocks) do
            if not block.pinned and not block.overview then block.listed = list_of(block, COLUMN_ALTS) end
        end
    end
end

-- ↓/↑ 换词中时返回开始换词时记下的备选列表和当前序号（0 是原来的词），否则返回 nil。
local function cycling_list(env)
    local context = env.engine.context
    local index, signature = (context:get_property("nova_cycle") or ""):match("^(%d+):(.*)$")
    local cursor = tonumber(context:get_property("nova_cursor") or "") or #context.input
    if signature ~= cursor .. ":" .. context.input then return nil end
    local list = {}
    for from, to, text in (context:get_property("nova_cycle_alts") or ""):gmatch("(%d+):(%d+):([^\n]*)\n") do
        list[#list + 1] = { from = tonumber(from), to = tonumber(to), text = text }
    end
    return list, tonumber(index)
end

-- nova_alt_page 属性：`页码:光标:输入`，光标或输入变了就是第一页。见 nova_tree_keys 的 turn_page。
local function page_of(env)
    local context = env.engine.context
    local page, signature = (context:get_property("nova_alt_page") or ""):match("^(%d+):(.*)$")
    local cursor = tonumber(context:get_property("nova_cursor") or "") or #context.input
    if signature ~= cursor .. ":" .. context.input then return 0 end
    return tonumber(page) or 0
end

-- 树里的键：末尾待定音节写成「首字母 + V」（qV / vV），nova_lm 能按简拼音节解析。
local function display_key(tokens, first, last, partial)
    local parts = {}
    for i = first, last do
        local token = tokens[i]
        if partial and i == #tokens then token = token:sub(1, 1) .. WILDCARD end
        parts[#parts + 1] = token
    end
    return table.concat(parts)
end

local function serialize(env, blocks, tokens, offsets, focus, ages, cursor_syllable, partial, whole)
    for _, block in ipairs(blocks) do measure_block(env, block, tokens) end
    pick_overview(env, blocks, tokens, offsets, partial)
    local lines = {}
    for i, block in ipairs(blocks) do
        local flags = block.pinned and "1" or "0"
        if i == focus then flags = flags .. "f" end
        if block.corrected then flags = flags .. "c" end
        if block.aux_words then flags = flags .. "x" end
        if block.overview then flags = flags .. "o" end
        if block.uncertain then flags = flags .. "u" end
        if block.frozen then flags = flags .. "s" end
        -- 块的文字是学到的词（nova_learned，没被退回）或来自启用的词库插件（nova_dicts）：nova_lm_filter 不改它。
        if learned.active(plain_code(tokens, block.first, block.last) or "", block.text) or dicts.has_word(block.text) then
            flags = flags .. "w"
        end
        local from, to = offsets[block.first], offsets[block.last] + #tokens[block.last]
        flags = flags .. "a" .. (ages[from .. ":" .. to .. ":" .. block.text] or 0)
        local fields = { flags, tostring(offsets[block.first]), tostring(offsets[block.last] + #tokens[block.last]),
                         display_key(tokens, block.first, block.last, partial), field(block.text, block.share) }
        local alts = block.overview or block.listed or {}
        if i == focus then
            -- 焦点块的备选按页给出，每页 MAX_ALTS 个；页码越界时收到最后一页。
            -- ↓/↑ 换词时（nova_cycle 对得上）显示开始换词时记下的列表，当前用的那项高亮，页码跟着它走。
            local all, current = cycling_list(env)
            if not all then
                all = all_alternatives(env, tokens, offsets, block, cursor_syllable, whole)
                local saved = {}
                for _, alt in ipairs(all) do
                    saved[#saved + 1] = string.format("%d:%d:%s\n", alt.from or from, alt.to, alt.text)
                end
                env.engine.context:set_property("nova_focus_alts", table.concat(saved))
            end
            local pages = math.max(1, math.ceil(#all / MAX_ALTS))
            local page = current and current > 0 and math.floor((current - 1) / MAX_ALTS) or math.min(page_of(env), pages - 1)
            alts = {}
            for j = page * MAX_ALTS + 1, math.min(#all, (page + 1) * MAX_ALTS) do
                local alt = all[j]
                -- 都带上起点：换词后焦点块可能变了，数字键要按备选自己的范围固定。
                alts[#alts + 1] = { text = alt.text, share = alt.share, to = alt.to,
                                    from = alt.from or from, code = alt.code }
            end
            if pages > 1 then fields[1] = fields[1] .. "p" .. (page + 1) .. "/" .. pages end
            if current and current > 0 then fields[1] = fields[1] .. "h" .. ((current - 1) % MAX_ALTS + 1) end
        end
        for _, alt in ipairs(alts) do
            if alt.code then
                fields[#fields + 1] = field(alt.text, alt.share, alt.to, alt.from or from, alt.code)
            elseif alt.from then
                fields[#fields + 1] = field(alt.text, alt.share, alt.to, alt.from)
            else
                fields[#fields + 1] = field(alt.text, alt.share, alt.to)
            end
        end
        lines[#lines + 1] = table.concat(fields, "\t")
    end
    return table.concat(lines, "\n")
end

local function top_text(blocks)
    local parts = {}
    for _, block in ipairs(blocks) do parts[#parts + 1] = block.text end
    return table.concat(parts)
end

local function token_offsets(tokens)
    local offsets, at = {}, 0
    for i, token in ipairs(tokens) do
        offsets[i] = at
        at = at + #token
    end
    return offsets
end

-- 打过去的词会跟着后面的字重新解码：没有自动冻结，不管占比多高、稳定了几个音节都一样，
-- 这样前面写错的词能被后面的字改对。只有这几种不再动：
--   用户选过的块（nova_pins 里的 h）；
--   学到的切分（nova_bounds，见 apply_bounds）：上一次用上的左右两块接着保留（最后一块也是），
--   免得后面的字把它并进更长的词（报道 + 查 → 道查）；
--   输入没变时（移动焦点、选词后刷新）整棵树原样保留，不然同一个输入会来回跳。
--   全拼多打一个没打完的字母也会重新解码，让待定音节的补全候选跟着出现。

-- 上一次的树：每块的字段和它已经稳定了几个音节（标记里的数字，现在只供 nova_lm 合并人名用）。
local function previous_blocks(previous)
    local blocks = {}
    for line in previous:gmatch("[^\n]+") do
        local fields = {}
        for value in line:gmatch("[^\t]+") do fields[#fields + 1] = value end
        if #fields >= 5 then
            local text, share = fields[5]:match("^([^\31]*)\31?(%d*)")
            blocks[#blocks + 1] = { from = fields[2], to = fields[3], key = fields[4], text = text,
                                    share = tonumber(share) or 0, age = tonumber(fields[1]:match("a(%d+)")) or 0 }
        end
    end
    return blocks
end

-- 上一次 apply_bounds 用上的学到的边界（nova_bounds_used：`边界的字节偏移:左编码:右编码`）
-- 两侧的块，键是 `起:止:编码`。
local function learned_blocks(used)
    local keys = {}
    for at, left, right in (used or ""):gmatch("(%d+):(%a+):(%a+)") do
        local middle = tonumber(at)
        keys[string.format("%d:%d:%s", middle - #left, middle, left)] = true
        keys[string.format("%d:%d:%s", middle, middle + #right, right)] = true
    end
    return keys
end

-- open_from 是刚选的词的起点：它后面的块不再原样保留，跟着新选的字重新解码。
-- 固定段的键要用真实输入字节（input 子串），不能用树里的显示键：待定音节显示成 qV，
-- 实际输入只有 q，parse_pins 按 input:sub(...) 校验。
local function frozen_lines(previous, same_input, open_from, bounds_used, input)
    local lines = {}
    local learned = learned_blocks(bounds_used)
    for i, block in ipairs(previous) do
        local settled = learned[block.from .. ":" .. block.to .. ":" .. block.key]
        local opened = open_from and tonumber(block.to) > open_from
        local from, to = tonumber(block.from), tonumber(block.to)
        local key = block.key
        if input and from and to and to <= #input then key = input:sub(from + 1, to) end
        if (same_input or settled) and not opened then
            lines[#lines + 1] = string.format("%s:%s:%s:s:%s\n", block.from, block.to, key, block.text)
        end
    end
    return table.concat(lines)
end

-- 新树里每块稳定了几个音节：和上一次同位置同文字的块接着数，打完一个音节加一。
local function block_ages(previous, step)
    local ages = {}
    for _, block in ipairs(previous) do
        ages[block.from .. ":" .. block.to .. ":" .. block.text] = block.age + step
    end
    return ages
end

-- 打大写辅助码就是选字，和数字键选词一样：辅助码所在的整个词当场固定成用户选的（货号 + K）。
-- 之后补打或删掉辅助码，键对不上，这个选择作废，按新的辅助码重新筛选后再固定。
-- 筛完还剩不止一个词时（ui + A 有十、事、史、师……）先不固定，把它们列成备选（x 标记），
-- 用户按数字键选，或者再补一个辅助码筛到只剩一个。
local function choose_by_aux(env, blocks, tokens, offsets)
    local context = env.engine.context
    local chosen, starts = {}, {}
    for _, block in ipairs(blocks) do
        local key = table.concat(tokens, "", block.first, block.last)
        local words = not block.pinned and has_aux(key) and span_words(env, key, block.last - block.first + 1, MAX_LABELS + 1)
        -- 扩展区的生僻字（hk + N 除了好还有 𡚽、㚪）不算，不然几乎每个辅助码都要再选一次。
        if words then
            local common = {}
            for _, text in ipairs(words) do
                local basic = true
                for _, code in utf8.codes(text) do
                    if code < 0x4E00 or code > 0x9FFF then basic = false; break end
                end
                if basic then common[#common + 1] = text end
            end
            words = common
        end
        if words and #words > 1 then
            block.aux_words = words
        elseif words then
            block.pinned = true
            local from = offsets[block.first]
            starts[tostring(from)] = true
            chosen[#chosen + 1] = string.format("%d:%d:%s:h:%s\n", from, from + #key, key, block.text)
        end
    end
    if #chosen == 0 then return end
    -- 同一起点的旧选择换成新的，免得属性越积越长。
    local kept = {}
    for line, from in (context:get_property("nova_pins") or ""):gmatch("((%d+):[^\n]*\n)") do
        if not starts[from] then kept[#kept + 1] = line end
    end
    context:set_property("nova_pins", table.concat(kept) .. table.concat(chosen))
end

-- 学到的边界：用户用 [ ] 伸缩过再上屏的切法（nova_bounds）。一串连着的块，编码正好是某条学过的
-- 左右两块、两头又都落在块的边界上时，换成学到的两块，标成冻结（nova_lm_filter 不再改它）。
-- 里面有用户这次选过的块就不动；带辅助码的也不动，那是用户在筛字。
-- 返回这次对上的条目，每行 `边界的字节偏移:左编码:右编码`，写进 nova_bounds_used：
-- 上屏时 nova_tree_keys 看这条边界还在不在，不在了就把它忘掉。
local function pair_code(tokens, first, last)
    local parts = {}
    for k = first, last do
        if #tokens[k] ~= 2 then return nil end
        parts[#parts + 1] = tokens[k]
    end
    return table.concat(parts)
end

local function apply_bounds(blocks, tokens, offsets)
    local used, p = {}, 1
    while p <= #blocks do
        local first, step = blocks[p].first, 1
        for _, entry in ipairs(bounds.starting_with(tokens[first]:sub(1, 2)) or {}) do
            local middle = first + #entry.left // 2
            local last = middle + #entry.right // 2 - 1
            local q = p
            while blocks[q] and blocks[q].last < last do q = q + 1 end
            if blocks[q] and blocks[q].last == last and pair_code(tokens, first, middle - 1) == entry.left
                and pair_code(tokens, middle, last) == entry.right then
                local chosen = false
                for k = p, q do chosen = chosen or blocks[k].pinned end
                local same = q == p + 1 and blocks[p].last == middle - 1
                if not chosen and (not same or blocks[p].text ~= entry.ltext or blocks[q].text ~= entry.rtext) then
                    for _ = p, q do table.remove(blocks, p) end
                    table.insert(blocks, p, { pinned = false, frozen = true, learned = true, first = middle, last = last, text = entry.rtext })
                    table.insert(blocks, p, { pinned = false, frozen = true, learned = true, first = first, last = middle - 1, text = entry.ltext })
                    same = true
                elseif same and blocks[p].text == entry.ltext and blocks[q].text == entry.rtext then
                    -- 上一键换好的，或解码器自己就这么切、字也一样：照样算学到的。
                    for k = p, q do
                        if not blocks[k].pinned then blocks[k].frozen, blocks[k].learned = true, true end
                    end
                end
                used[#used + 1] = string.format("%d:%s:%s\n", offsets[middle], entry.left, entry.right)
                if same then step = 2 end
                break
            end
        end
        p = p + step
    end
    return table.concat(used)
end

-- 学到的词排第 1 位时（原首选不是常用词，见 learned_order），一串连着的块的编码正好是这个词、两头又落在块的边界上，
-- 换成它，标成学到的（measure_block 不把它当选错；serialize 给它 w 标记，nova_lm_filter 不改它）。长的先试。
-- 用户选过的块不动；冻结的块（学到的切分、输入没变时原样保留的树）只在字已经是它时并起来、标一下。
-- 两头不在块边界上的不换，这时它仍在这一段的备选里（words_from）。
local function apply_learned(env, blocks, tokens)
    if not learned.has_any() then return end
    local p = 1
    while p <= #blocks do
        local q = p
        if not blocks[p].pinned then
            while q < #blocks and not blocks[q + 1].pinned
                and blocks[q + 1].last - blocks[p].first < MAX_WORD_SYLLABLES do q = q + 1 end
        end
        for r = q, p, -1 do
            local first, last = blocks[p].first, blocks[r].last
            if blocks[p].pinned or last == first then break end
            local order, _, orig_first = learned_order(env, tokens, first, last)
            local top = order and order[1]
            if top and not orig_first and learned.active(plain_code(tokens, first, last), top) then
                local parts, frozen = {}, false
                for k = p, r do
                    parts[#parts + 1] = blocks[k].text
                    frozen = frozen or blocks[k].frozen
                end
                if not frozen or table.concat(parts) == top then
                    for _ = p, r do table.remove(blocks, p) end
                    table.insert(blocks, p, { pinned = false, frozen = frozen, learned = true, first = first, last = last,
                                              text = top })
                    break
                end
            end
        end
        p = p + 1
    end
end

-- 返回 nova_tree 属性，以及要替换首选时的新候选。
local function build_tree(env, tokens, seg, cand, stop, partial)
    local context = env.engine.context
    local offsets = token_offsets(tokens)
    local same_input = context:get_property("nova_tree_input") == context.input
    local previous_text = context:get_property("nova_tree") or ""
    -- 末尾单键简拼（双拼简拼混输，nova_qp_tail 由 nova_quanpin 标，是当时的整串编码）：猜的字只给这一步看。
    -- 离开这一步后接着用猜字之前的树（nova_tree_base），和不装插件时没打完的音节一样，
    -- 下一键看到的上一棵树、词块稳定的计数（合并人名用）都和平时相同。
    local base_for = context:get_property("nova_tree_base_for") or ""
    if base_for ~= "" and context.input ~= base_for then
        if context.input:sub(1, #base_for - 2) == base_for:sub(1, #base_for - 2) then
            previous_text = context:get_property("nova_tree_base") or ""
        end
        context:set_property("nova_tree_base", "")
        context:set_property("nova_tree_base_for", "")
    end
    local previous = previous_blocks(previous_text)
    -- nova_open_from：`起点:输入`，nova_tree_keys 选词时写，输入变了就失效。
    local open_from, open_input = (context:get_property("nova_open_from") or ""):match("^(%d+):(.*)$")
    open_from = open_input == context.input and tonumber(open_from) or nil
    -- 只用这一次。不清掉的话，后面的块每次移动光标都重新解码；nova_lm_filter 重选首选时不动焦点块，
    -- 焦点移上去文字就变回解码器的写法，移开又变回去。
    if open_from then context:set_property("nova_open_from", "") end
    local input = context.input:sub(seg._start + 1, seg._end)
    -- 末尾单键简拼：这个键当简拼猜一个字（tadk + l → tadklV「他到了」）。
    -- 停在它前面的那个词和猜的字一起重新解码（他倒 + l → 他到了），更前面的词原样保留（和没打完的音节一样），
    -- 不然每按一个单键，句首的词也会跟着猜的字变（查处 → 查出去），再按一个键又变回来。
    -- 这一步和没打完的音节一样不算稳定。
    local tail_guess = not same_input and context:get_property("nova_qp_tail") == context.input
    local keep = previous
    if tail_guess then
        if base_for ~= context.input then
            context:set_property("nova_tree_base", previous_text)
            context:set_property("nova_tree_base_for", context.input)
        end
        local tail_from = #context.input - 2
        keep = {}
        for _, block in ipairs(previous) do
            if (tonumber(block.to) or tail_from) < tail_from then keep[#keep + 1] = block end
        end
    end
    local dict_hit = dicts.matches_tokens(tokens, MAX_WORD_SYLLABLES)
    local frozen = dict_hit and "" or frozen_lines(keep, same_input or stop ~= seg._end or tail_guess, open_from,
                                                   context:get_property("nova_bounds_used"), input)
    local pins = parse_pins(env, tokens, offsets, input, frozen)
    local default_text = not dict_hit and utf8.len(cand.text) == #tokens and cand.text or nil
    local spans = default_text and decoder_spans(cand, tokens)
    -- nova_redecode：`起:止:输入`，nova_tree_keys 伸缩块时写，输入变了就失效。
    local redecode
    local rfrom, rto, rinput = (context:get_property("nova_redecode") or ""):match("^(%d+):(%d+):(.*)$")
    if rinput == context.input then
        for i = 1, #tokens do
            if offsets[i] == tonumber(rfrom) then redecode = { first = i } end
            if redecode and offsets[i] + #tokens[i] == tonumber(rto) then redecode.last = i break end
        end
        if redecode and not redecode.last then redecode = nil end
    end
    local blocks = build_blocks(env, tokens, pins, default_text, spans, redecode)
    if not blocks then return nil end
    context:set_property("nova_bounds_used", apply_bounds(blocks, tokens, offsets))
    apply_learned(env, blocks, tokens)
    -- 整段输入学到的词按位置规则排好的顺序（`输入<Tab>文字<Tab>文字...`），nova_pairs_filter 照它把第 2 位起的
    -- 放进树和候选列表（在 nova_lm_filter 之后）。打了辅助码时不给：交给辅助码筛字（choose_by_aux）。
    local learned_alts = ""
    if seg._start == 0 and stop == #context.input and not has_aux(input) then
        local order = learned_order(env, tokens, 1, #tokens)
        if order then learned_alts = context.input .. "\t" .. table.concat(order, "\t") end
    end
    if (context:get_property("nova_learned_order") or "") ~= learned_alts then
        context:set_property("nova_learned_order", learned_alts)
    end
    -- 树原样保留时（输入没变、只多了半个音节）分组也不变。
    if not same_input and stop == seg._end then
        local groups = {}
        for _, span in ipairs(spans or {}) do
            groups[#groups + 1] = offsets[span[1]] .. ":" .. (offsets[span[2]] + #tokens[span[2]])
        end
        context:set_property("nova_tree_groups", table.concat(groups, "\n"))
    end
    choose_by_aux(env, blocks, tokens, offsets)
    -- 聚焦选完一块后焦点挪到下一块（见 nova_tree_keys 的 choose）：按新树把光标放到从记下的起点开始那块的末尾。只用一次。
    local focus_next = context:get_property("nova_focus_next") or ""
    if focus_next ~= "" then
        context:set_property("nova_focus_next", "")
        local at, typed = focus_next:match("^(%d+):(.*)$")
        if typed == context.input then
            local rel = tonumber(at) - seg._start
            for _, block in ipairs(blocks) do
                if offsets[block.first] == rel then
                    context:set_property("nova_cursor", tostring(seg._start + offsets[block.last] + #tokens[block.last]))
                    break
                end
            end
        end
    end
    local focus, cursor_syllable, whole = focused_index(env, blocks, offsets, tokens, seg)
    -- 没打完的音节不算稳定，只在完成音节时加一。
    local grew = not same_input and not partial and stop == seg._end and not tail_guess
    local tree = serialize(env, blocks, tokens, offsets, focus, block_ages(previous, grew and 1 or 0),
                           cursor_syllable, partial, whole)
    if not (next(pins) or env.tree_debug or top_text(blocks) ~= cand.text) then return tree end
    -- 待定音节也算在候选里，空格直接上屏补全结果。
    local replacement = Candidate("sentence", seg._start, stop, top_text(blocks), env.tree_debug and tree or "")
    replacement.preedit = cand.preedit
    return tree, replacement
end

-- 打错键 ------------------------------------------------------------------
-- 编码里出现不成立的音节时（librime 的首选只覆盖到这里），前面照常出树，
-- 从这里到末尾是一块原样的字母（标记 t，标橙）。它的备选是改一个键之后编码成立的写法：
-- 相邻键、两键颠倒、多打一个键、漏打一个键。备选带着改好的编码，选中就换掉输入。
-- 只在编码不成立时才算，打对的编码不受影响。
local FIX_WINDOW = 6     -- 往卡住的地方前面看几个音节（漏键、多键时打错的键在卡住处之前）
local FIX_RIGHT = 8      -- 打分时卡住处之后带几个字母
local FIX_ALTS = 3
local FIX_LM_ALTS = 200  -- 交给 GPT-2 重排的写法数
local FIX_COST = { n = 1.0, s = 1.0, d = 2.5, i = 2.5 }  -- 相邻键、颠倒、多打、漏打的罚分
local FIX_BUDGET = 0.03  -- 秒，打字时的上限，超时就用已经算出的
local KEY_ROWS = { "qwertyuiop", "asdfghjkl;", "zxcvbnm,./" }

local NEIGHBOURS = {}
for r, row in ipairs(KEY_ROWS) do
    for i = 1, #row do
        local c = row:sub(i, i)
        if c:match("%a") then
            local list = {}
            for _, d in ipairs({ { 0, -1 }, { 0, 1 }, { -1, 0 }, { -1, 1 }, { 1, -1 }, { 1, 0 } }) do
                local other = KEY_ROWS[r + d[1]]
                local n = other and other:sub(i + d[2], i + d[2]) or ""
                if n:match("^%a$") then list[#list + 1] = n end
            end
            NEIGHBOURS[c] = list
        end
    end
end

-- 两个字母是不是一个音节：翻译器能给出正好两个字母长的字。
local function valid_pair(env, pair)
    local v = env.valid[pair]
    if v == nil then
        v = false
        for _, word in ipairs(raw_words(env, pair).list) do
            if word[2] == 2 then v = true break end
        end
        env.valid[pair] = v
    end
    return v
end

local function all_valid(env, code)
    if #code % 2 == 1 then return false end
    for i = 1, #code, 2 do
        if not valid_pair(env, code:sub(i, i + 1)) then return false end
    end
    return true
end

-- 改一个键的所有写法：{ 编码, 种类, 改动位置 }，位置从 0 数。
local function fix_variants(env, code, broken, full)
    local seen, out = { [code] = true }, {}
    local function add(v, kind, at)
        if not seen[v] then
            seen[v] = true
            if all_valid(env, v) then out[#out + 1] = { v, kind, at } end
        end
    end
    local lo = math.max(0, broken - 2 * FIX_WINDOW)
    for p = lo, math.min(#code - 1, broken + 1) do
        local c = code:sub(p + 1, p + 1)
        local before, after = code:sub(1, p), code:sub(p + 2)
        if p + 1 < #code then add(before .. code:sub(p + 2, p + 2) .. c .. code:sub(p + 3), "s", p) end
        for _, n in ipairs(NEIGHBOURS[c] or {}) do add(before .. n .. after, "n", p) end
        if full then
            add(before .. after, "d", p)
            for b = 97, 122 do add(before .. string.char(b) .. c .. after, "i", p) end
        end
    end
    if full and broken >= #code - 2 then
        for b = 97, 122 do add(code .. string.char(b), "i", #code) end
    end
    return out, lo
end

local function best_score(env, tokens, beam)
    local paths = sentences(env, tokens, nil, beam)
    return paths[1] and paths[1][2], paths[1] and paths[1][1]
end

-- librime 给这串编码解出的整句（带语法模型，比这里的 sentences 准）。解不出整句时返回 nil。
local function librime_sentence(env, key)
    local seg = Segment(0, #key)
    seg.tags = Set { "abc" }
    local translation = env.translator:query(key, seg)
    if not translation then return nil end
    local nxt, this = translation:iter()
    local cand = nxt(this)
    if cand and cand._end == #key then return cand.text end
end

-- 返回排好的备选：{ code = 改好的整段编码, text = 改动处附近解出的字 }。
-- full：也试多打、漏打。这两种每次有近百种写法，每种都要查翻译器，只在用户按空格要求时算。
local function typo_fixes(env, code, broken, full)
    local started = os.clock()
    local variants, lo = fix_variants(env, code, broken, full)
    -- 先算卡住的音节和它附近的音节，便宜的改法在前。打字时有时间上限，排在后面的可能算不到。
    local home = math.floor(broken / 2)
    table.sort(variants, function(a, b)
        local da, db = math.abs(home - math.floor(a[3] / 2)), math.abs(home - math.floor(b[3] / 2))
        if da ~= db then return da < db end
        if FIX_COST[a[2]] ~= FIX_COST[b[2]] then return FIX_COST[a[2]] < FIX_COST[b[2]] end
        return a[1] < b[1]
    end)
    local function window_of(v)
        local width = math.min(#v[1] - lo, broken - lo + FIX_RIGHT)
        width = width - width % 2
        return syllables(v[1]:sub(lo + 1, lo + width))
    end
    -- 前 lo 个字母所有写法都一样，解一次，接在每种写法的窗口前面交给 GPT-2。
    local head = ""
    if lo > 0 then head = librime_sentence(env, code:sub(1, lo)) or "" end
    local scored = {}
    for _, v in ipairs(variants) do
        if not full and os.clock() - started > FIX_BUDGET then break end
        -- 只解卡住处附近一段。
        local window = window_of(v)
        -- 插件开着时只要字（GPT-2 打分），不算词库分数。
        local score, text = 0, nil
        if window and #window > 0 then
            if env.lm_orange then text = librime_sentence(env, table.concat(window))
            else score, text = best_score(env, window) end
        end
        if score and text and utf8.len(text) == #window then
            -- 从改动处前一个音节开始显示，看得出换掉了什么。
            local first = math.max(1, v[3] // 2 - lo // 2)
            local last = math.min(#window, first + 4)
            local shown = text:sub(utf8.offset(text, first), (utf8.offset(text, last + 1) or #text + 1) - 1)
            scored[#scored + 1] = { code = v[1], kind = v[2], at = v[3], score = score - FIX_COST[v[2]], tokens = #window,
                                    text = shown, sentence = head .. text, order = #scored + 1 }
        end
    end
    -- 插件开着时按上面的顺序给 GPT-2 最多 FIX_LM_ALTS 种（词库分数几乎只看切出几个词，区分不了），
    -- 由它重排后留 FIX_ALTS 个；没开时按词库分数取前 FIX_ALTS 个。
    if not env.lm_orange then table.sort(scored, function(a, b) return a.score > b.score end) end
    local fixes = {}
    for i = 1, math.min(env.lm_orange and FIX_LM_ALTS or FIX_ALTS, #scored) do
        local s = scored[i]
        fixes[#fixes + 1] = { code = s.code, text = s.text, kind = s.kind, sentence = s.sentence }
    end
    local dump = os.getenv("NOVA_FIX_DUMP")
    if dump then
        local f = io.open(dump, "a")
        if f then
            for rank, s in ipairs(scored) do
                f:write(table.concat({ code, s.code, s.kind, s.at, string.format("%.3f", s.score), s.tokens, rank }, "\t"), "\n")
            end
            f:write(table.concat({ code, "#time", string.format("%.1f", 1000 * (os.clock() - started)), #variants, full and "full" or "quick" }, "\t"), "\n")
            f:close()
        end
    end
    return fixes
end

-- 原样字母这一块。有备选时只有它带数字键：用户这会儿要改的是这里。
local function tail_line(env, code, broken, fixes)
    local flags = "0t" .. (#fixes > 0 and "o" or "") .. "ua0"
    local fields = { flags, tostring(broken), tostring(#code), code:sub(broken + 1), field(code:sub(broken + 1), nil) }
    for _, fix in ipairs(fixes) do
        fields[#fields + 1] = env.lm_orange and field(fix.text, nil, #code, broken, fix.code, fix.kind, fix.sentence)
                              or field(fix.text, nil, #code, broken, fix.code)
    end
    return table.concat(fields, "\t")
end

local function without_overview(tree)
    local lines = {}
    for line in tree:gmatch("[^\n]+") do
        local fields = {}
        for value in line:gmatch("[^\t]+") do fields[#fields + 1] = value end
        local head, tail = fields[1]:match("^([^a]*)(.*)$")
        fields[1] = head:gsub("o", "") .. tail
        lines[#lines + 1] = table.concat(fields, "\t", 1, math.min(#fields, 5))
    end
    return table.concat(lines, "\n")
end

local function init(env)
    load_lexicon()
    env.valid, env.fixes = {}, {}
    env.translator = Component.Translator(env.engine, "", "script_translator@translator")
    env.cache, env.cache_size, env.weights, env.decoded = {}, 0, {}, {}
    env.raw, env.raw_size = {}, 0
    env.orig, env.aux_chars = {}, {}  -- 学到的词用：原首选、辅助码筛出的字，都跟着 raw 清
    env.learned_gen = learned.generation()
    env.alt, env.alt_prop, env.fuzzy_sig = {}, "", ""
    -- contextual_suggestions 打开时，翻译器按上一次上屏的文字调整分数（poet.h 的 ContextualWeighted），
    -- 上屏后缓存里的分数就过期了，清掉。Esc / 退格清空时同步清理，避免未上屏堆积拖慢 Lua GC。
    local function clear_caches()
        env.cache, env.cache_size, env.weights, env.decoded = {}, 0, {}, {}
        env.raw, env.raw_size = {}, 0
        env.orig, env.aux_chars = {}, {}
        env.valid, env.fixes = {}, {}
        -- 上屏或清空输入后执行一次完整回收，及时释放跨键晋升到老年代的 C++ Translation/Candidate 句柄，
        -- 活跃敲键期间保持仅做亚毫秒级步进回收。
        collectgarbage("collect")
    end
    env.commit = env.engine.context.commit_notifier:connect(clear_caches)
    env.update = env.engine.context.update_notifier:connect(function(ctx)
        if ctx.input == "" and (env.raw_size > 0 or env.cache_size > 0) then
            clear_caches()
        end
    end)
    env.word_penalty = env.engine.schema.config:get_double("nova_sentences/word_penalty") or 0.0
    env.tree_enabled = env.engine.schema.config:get_bool("nova_tree/enabled") or false
    env.tree_debug = env.engine.schema.config:get_bool("nova_tree/debug") or false
    env.lm_enabled = env.engine.schema.config:get_bool("nova_lm/enabled") or false
    env.lm_orange = false
end

local function func(input, env)
    local context = env.engine.context
    if context:get_property("nova_layout_type") == "table" then
        for cand in input:iter() do yield(cand) end
        return
    end
    local composition = context.composition
    local seg = not composition:empty() and composition:back() or nil
    -- 全拼补全打开时，才把末尾没打完的音节算进树。nova_qp_pend 由 nova_quanpin 写，
    -- 带上输入长度防止上一次输入的标记残留：`码长:输入长度:原始前缀`。
    local is_quanpin = context:get_option("quanpin")
    env.is_quanpin = is_quanpin
    env.qp_raw = is_quanpin and (context:get_property("nova_qp_raw") or "") or nil
    env.qp_map = is_quanpin and parse_qp_map(context:get_property("nova_qp_map")) or nil
    env.seg_input = seg and context.input:sub(seg._start + 1, seg._end) or ""
    local tokens, pending, partial
    -- 只有拼音段出树。日期（orq、osj、oxq）这类由 recognizer 认出的段仍带 abc 标签，需排除 date。
    if seg and seg:has_tag("abc") and not seg:has_tag("date") then
        tokens, pending, partial = syllables(context.input:sub(seg._start + 1, seg._end), false, nil)
    end
    local stop = seg and (partial and seg._end or seg._end - #(pending or ""))
    -- 模糊音/补全变体：全拼由 nova_quanpin 写入 nova_qp_alt（含待定音节补全），
    -- 双拼（自然码及所有双拼插件）直接按标准 2 字节自然码 tokens 查 algebra 规则生成，
    -- 保持 zrm 零转码、nova_qp_raw 状态表示完全不混淆。
    local alt_prop, fuzzy_sig
    if is_quanpin then
        alt_prop = context:get_property("nova_qp_alt") or ""
        fuzzy_sig = context:get_property("nova_qp_fuzzy") or ""
    else
        alt_prop, fuzzy_sig = quanpin.fuzzy_alts_for_tokens(context, tokens)
        if (context:get_property("nova_qp_alt") or "") ~= alt_prop then
            context:set_property("nova_qp_alt", alt_prop)
        end
    end
    if alt_prop ~= env.alt_prop then
        env.alt, env.alt_prop = parse_alt(alt_prop), alt_prop
    end
    -- 学到的词（nova_learned）变了（上屏学到、删词、退格作废、别的会话写的）：缓存里的词还是旧的，清掉。
    learned.refresh()
    if fuzzy_sig ~= env.fuzzy_sig or dicts.sync(context) or learned.generation() ~= env.learned_gen then
        env.fuzzy_sig = fuzzy_sig
        env.learned_gen = learned.generation()
        env.cache, env.cache_size, env.weights, env.decoded = {}, 0, {}, {}
    end
    -- 重新出候选就回到树，见 nova_tree_keys 的 list_open。
    if (context:get_property("nova_list") or "") ~= "" then context:set_property("nova_list", "") end
    -- nova_lm_filter 的模型加载好之后写 nova_lm_ready。配置里开着、但插件或模型没装（或还没加载完）时，
    -- 标橙和改错键的排序仍由这里做，不然两边都不做。
    env.lm_orange = env.lm_enabled and context:get_property("nova_lm_ready") == "1"
    -- nova_tree_keys 删了学到的词之后写 nova_flush：缓存里还有那个词，清掉。
    if (context:get_property("nova_flush") or "") ~= "" then
        context:set_property("nova_flush", "")
        env.cache, env.cache_size, env.weights, env.decoded = {}, 0, {}, {}
        env.raw, env.raw_size = {}, 0
        env.orig, env.aux_chars = {}, {}
    end
    local first = true
    local pinned = false
    for cand in input:iter() do
        -- nova_english_tr 出的英文候选只是占位，让菜单不空（菜单空时过滤器不运行）；
        -- 排在哪里由后面的 nova_english 定，这里跳过，不让它当首选出树。
        if cand.type == "english" then goto continue end
        local shown = cand
        -- 自定义短语（nova_phrases）排在第一位时不出树：面板显示普通列表，短语后面是拼音的候选。
        if first and cand.type == "nova_phrase" then tokens = nil end
        if first and env.tree_enabled then
            local tree = ""
            -- 首选停在一个不成立的音节前：后面全部当原样字母，前面照常出树。
            local typo
            if tokens and #tokens >= 1 and cand._end < stop then
                local code = context.input:sub(seg._start + 1, seg._end)
                local at = cand._end - seg._start
                local offsets = token_offsets(tokens)
                for i = 1, #tokens do
                    if offsets[i] == at then
                        local token = tokens[i]
                        -- 末尾待定音节不是打错键，交给补全逻辑。
                        if #token == 2 and not (partial and i == #tokens) and not valid_pair(env, token) then
                            typo = { code = code, broken = at }
                            tokens = { table.unpack(tokens, 1, i - 1) }
                            partial = false
                            stop = cand._end
                        end
                        break
                    end
                end
            end
            if tokens and #tokens >= 1 then
                -- 树出错时退回普通列表，不能让候选消失。
                local ok, result, replacement = pcall(build_tree, env, tokens, seg, cand, stop, partial)
                if ok and result then
                    tree = result
                    pinned = next(parse_pins(env, tokens, token_offsets(tokens), context.input:sub(seg._start + 1, seg._end))) ~= nil
                    shown = replacement or cand
                elseif not ok then
                    log.error("nova_sentences: " .. tostring(result))
                end
            end
            -- 非全拼只打了一个字母：还没有词块，面板不显示，输入框里也只留这个字母。
            -- 全拼的单字母已经是待定 token，会正常出候选。
            -- 键位插件写了 sp_single_letter: true（市场插件「双拼单字母候选」）时照常给普通候选列表：
            -- 引擎按这个键补全出的字（a 出「按、安、哎」），空格上屏第一个。
            if tokens and #tokens == 0 and not typo and not hotkeys.sp_single_letter(context) then
                tree = "\n"
                shown = Candidate("raw", seg._start, seg._end, pending, "")
            end
            if typo and not has_aux(typo.code) then
                local full = context:get_property("nova_fix_full") == context.input
                local key = (full and "F" or "Q") .. typo.code
                local ok, fixes = true, env.fixes[key]
                if not fixes then
                    ok, fixes = pcall(typo_fixes, env, typo.code, typo.broken, full)
                    if ok then env.fixes = { [key] = fixes } end
                end
                if not ok then
                    log.error("nova_sentences: " .. tostring(fixes))
                    fixes = {}
                end
                if #fixes > 0 and tree ~= "" and tree ~= "\n" then tree = without_overview(tree) end
                local line = tail_line(env, typo.code, typo.broken, fixes)
                tree = (tree == "" or tree == "\n") and line or tree .. "\n" .. line
            end
            context:set_property("nova_tree", tree)
            context:set_property("nova_tree_input", context.input)
        end
        yield(shown)
        -- 固定之后只剩这一条整句，别的候选和固定段无关。
        if pinned then break end
        if first then
            first = false
            -- 全拼补全打开时 1 个音节也补：GPT-2 可以据此在同音字/模糊音/待定补全里按上下文重选。
            -- 双拼保持原样（2 个音节起才补），单音节的同音字由 LM 自己的 beam 处理。
            if tokens and (#tokens >= 2 or (partial_enabled and #tokens == 1)) then
                local added, yielded = 0, { [shown.text] = true, [cand.text] = true }
                local function emit_path(text)
                    if added < EXTRA and not yielded[text] and utf8.len(text) == #tokens then
                        yielded[text] = true
                        local extra = Candidate("sentence", seg._start, stop, text, "")
                        extra.preedit = cand.preedit
                        yield(extra)
                        added = added + 1
                    end
                end
                if #tokens >= 2 and #tokens <= 4 and span_has_alt(env, tokens, 1, #tokens) then
                    local f_added = 0
                    for _, path in ipairs(fuzzy_sentences(env, tokens, 4)) do
                        local before = added
                        emit_path(path[1])
                        if added > before then
                            f_added = f_added + 1
                            if f_added >= 2 then break end
                        end
                    end
                end
                for _, path in ipairs(sentences(env, tokens)) do
                    -- 词库里有多于音节数的词条（喜欢你），它们不是这串按键的整句。
                    -- shown 可能已经被树替换（补全/模糊音的读法），不要再作为整句补一遍。
                    emit_path(path[1])
                    if added >= EXTRA then break end
                end
            end
        end
        ::continue::
    end
end

local function fini(env)
    if env.commit then env.commit:disconnect() end
    if env.update then env.update:disconnect() end
end

-- _syllables / _variants / _words_from / _decode / _build_tree 只给离线测试用。
return { init = init, func = func, fini = fini, _syllables = syllables, _variants = span_variants_for_key,
         _words_from = words_from, _decode = decode, _build_tree = build_tree }
