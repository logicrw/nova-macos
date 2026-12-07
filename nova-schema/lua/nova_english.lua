-- nova_english -- 中英混输。排在 nova_lm_filter 后面，这时树（nova_tree）和首选都已经定了。
-- 判断方法和词库来自 nova-windows#11（bayard 的调优包）；词库是 rime-ice 的英文词库，见 en_dicts/。
--
-- 全拼：只看打的字母能不能切成完整的拼音音节（不算简拼、纠错、模糊音），不看中文解得怎样：
-- 全拼会把任何字母串硬凑成中文（because 凑成「个 彩色」），解码结果不可靠。
--   1. 整串是英文词、切不成音节（wifi、because、python）：英文当首选。
--   2. 整串还在打一个英文词（pyth 是 python 的前缀、或者一串根本不是拼音的字母）：原样字母当首选。
--      开头就是完整音节的（zhegeprom）交给第 3 条。
--   3. 一句中文里夹英文词（zhegeprompthenhao）：英文词原样，其余每段中文单独查一次，拼成首选。
--      这条首选不经过 GPT-2 整句模型，只在整串切不成音节时才出。
--   第 2、3 条里只是英文词前缀的那段，如果是完整音节加一个没打完的音节（beij、laidaolepar 的 par），
--   当作还在打中文，不然首选会来回跳。整个英文词（bank、paris）照样出：
--   词库里约 7% 的词（bank、basic、again）就是这个样子，挡掉就打不出来了。代价是打 laidao 的路上
--   打到 laid 时首选会先变成英文。
--   4. 整串是英文词、也切得成音节（make、you）：中文照旧当首选，英文排第 2 位。
--      例外：中文首选里没有一个多字词、全是单字凑的（meeting 是「么额挺」、time 是「提么」），英文当首选。
-- 双拼（自然码、小鹤等）：几乎任何字母串都是合法的双拼码，判断不了是不是英文。
--   只在中文没有候选时英文当首选（小鹤的 will），其余英文排第 2 位，翻页（PageDown）能选到。
--
-- 首选是英文时，整串显示成一个块，空格上屏；中文首选留作这一块的备选（数字键选）。
-- 只管从头开始的整串：输入里有用户选过的块时不出英文。大写开头的输入由 recognizer 整串留成英文，走不到这里。
-- 上屏的是用户打的字母，不按词库改大小写。
-- 开关 english（设置里的「中英混输」），默认开。

local quanpin = require("nova_quanpin")

-- 用户目录里的同名文件优先。en_custom.dict.yaml 不随安装包带，用户自己加词用。
local DICTS = { "en_dicts/en.dict.yaml", "en_dicts/en_ext.dict.yaml", "en_dicts/en_custom.dict.yaml" }

-- 两个字母的只认这些：词库里其余两字母词（my、do、by）大多也是常用的简拼。
local SHORT = {
    ok = true, ai = true, ui = true, ux = true, os = true, io = true, db = true, js = true, ts = true,
    py = true, go = true, ci = true, cd = true, pr = true, mr = true, id = true, ip = true, vm = true,
    ml = true, dl = true, cv = true, qa = true, vs = true, ws = true, uv = true, tv = true, pc = true,
}

local base_words, base_prefixes
local words     -- 小写词 -> true；一个词库都读不到时是 false
local prefixes  -- 三个字母以上的词的前缀（两个字母起）
local max_len = 0
local en_plugin_stamp = nil

local function add_word(w, dst_words, dst_prefixes)
    if #w >= 3 or SHORT[w] then
        dst_words[w] = true
        if #w > max_len then max_len = #w end
        if #w >= 3 then
            for i = 2, #w - 1 do dst_prefixes[w:sub(1, i)] = true end
        end
    end
end

local function is_en_dict_plugin(dir)
    local f = io.open(dir .. "manifest.yaml", "rb")
    if not f then return false end
    local text = f:read("a") or ""
    f:close()
    for line in text:gsub("\r", ""):gmatch("[^\n]+") do
        local v = line:match("^lang:%s*['\"]?([%w_-]+)['\"]?")
        if v then return v == "en" end
    end
    return false
end

local function sync_plugin_en_dicts(ctx)
    if not words or not base_words then return end
    local dirs = ctx and ctx.get_property and (ctx:get_property("nova_dicts") or "") or ""
    local gen = ctx and ctx.get_property and (ctx:get_property("nova_plugins_gen") or "") or ""
    local stamp = gen .. "\n" .. dirs
    if stamp == en_plugin_stamp then return end
    en_plugin_stamp = stamp
    words, prefixes = {}, {}
    for k, v in pairs(base_words) do words[k] = v end
    for k, v in pairs(base_prefixes) do prefixes[k] = v end
    if dirs == "" then return end
    for dir in dirs:gmatch("[^\r\n]+") do
        if dir ~= "" then
            local path = dir:match("[/\\]$") and dir or (dir .. "/")
            if is_en_dict_plugin(path) then
                local f = io.open(path .. "words.tsv", "rb")
                if f then
                    for raw in (f:read("a") or ""):gsub("\r", ""):gmatch("[^\n]+") do
                        if raw ~= "" and raw:sub(1, 1) ~= "#" then
                            local w = raw:match("^([^\t]+)")
                            if w and w:match("^[A-Za-z][A-Za-z0-9'.-]*$") then
                                add_word(w:lower(), words, prefixes)
                            end
                        end
                    end
                    f:close()
                end
            end
        end
    end
end

local function find_file(name)
    for _, dir in ipairs({ rime_api.get_user_data_dir(), rime_api.get_shared_data_dir() }) do
        local path = dir .. "/" .. name
        local f = io.open(path, "r")
        if f then f:close() return path end
    end
end

-- 标准的 Rime 词库：`---` 到 `...` 是文件头，后面每行 `词\t码`，码就是小写的词。
local function load_dict(path)
    local body = false
    for line in io.lines(path) do
        if not body then
            body = line:match("^%.%.%.%s*$") ~= nil
        elseif line ~= "" and line:sub(1, 1) ~= "#" then
            local code = line:match("^[^\t]*\t([^\t]+)") or line
            code = code:match("^%s*(%a+)%s*$")
            if code then
                local w = code:lower()
                if #w >= 3 or SHORT[w] then
                    words[w] = true
                    if #w > max_len then max_len = #w end
                    if #w >= 3 then
                        for i = 2, #w - 1 do prefixes[w:sub(1, i)] = true end
                    end
                end
            end
        end
    end
end

local function load_words()
    if words ~= nil then return end
    words, prefixes = {}, {}
    local loaded = false
    for _, name in ipairs(DICTS) do
        local path = find_file(name)
        if path then
            load_dict(path)
            loaded = true
        end
    end
    if not loaded then
        log.error("nova_english: en_dicts/*.dict.yaml not found")
        words = false
    else
        base_words, base_prefixes = {}, {}
        for k, v in pairs(words) do base_words[k] = v end
        for k, v in pairs(prefixes) do base_prefixes[k] = v end
    end
end

-- 用户打的字母。全拼和别家双拼在引擎里已经换成了自然码，原样的字母在 nova_qp_raw。
-- 自然码平时没有 nova_qp_raw；打开双拼简拼（sp_abbrev）时也经过 nova_quanpin，有就用它（末尾的 l 在引擎里是 lV）。
local function typed(ctx)
    local raw = ctx:get_property("nova_qp_raw") or ""
    if ctx:get_option("zrm") and raw == "" then return ctx.input end
    return raw
end

-- 树里有没有用户选过的块（标记首字符 1）。
local function chosen_in(tree)
    for line in tree:gmatch("[^\n]+") do
        if line:sub(1, 1) == "1" then return true end
    end
    return false
end

local function line_count(tree)
    local n = 0
    for _ in tree:gmatch("[^\n]+") do n = n + 1 end
    return n
end

-- nova_quanpin 切出的单元：kind s 是完整音节（syl 不为空是纠错或模糊音），j 简拼，p 没打完的音节，g 乱码字母。
local function is_clean(u)
    return u.kind == "s" and u.syl == nil
end

local function all_clean(units, from, to)
    if from > to then return false end
    for i = from, to do
        if not is_clean(units[i]) then return false end
    end
    return true
end

-- from 到 to 前面都是完整音节，只有最后一个是没打完的音节或声母：还在打中文（beij、par）。
local function typing_chinese(units, from, to)
    local last = units[to]
    return to > from and (last.kind == "p" or last.kind == "j") and all_clean(units, from, to - 1)
end

-- 一段自然码查一次 script_translator，取第一条候选。
local function translate(env, code)
    local seg = Segment(0, #code)
    seg.tags = Set { "abc" }
    local tr = env.translator:query(code, seg)
    if tr then
        for cand in tr:iter() do
            if cand.text ~= "" and cand._end == #code then return cand.text end
            break
        end
    end
    return nil
end

-- 查询一段自然码的所有候选（用于焦点块展开备选，最多 limit 条）。
local function query_alts(env, code, skip_text, limit)
    local alts, seen = {}, {}
    if skip_text and skip_text ~= "" then seen[skip_text] = true end
    local seg = Segment(0, #code)
    seg.tags = Set { "abc" }
    local tr = env.translator:query(code, seg)
    if not tr then return alts end
    for cand in tr:iter() do
        if cand._end == #code and cand.text ~= "" and not seen[cand.text] then
            seen[cand.text] = true
            alts[#alts + 1] = cand.text
            if #alts >= limit then break end
        end
    end
    return alts
end

-- 解析上游 nova_tree 的词块，供中英混输复用中文段已分好的词块与备选。
local function parse_upstream_tree(tree)
    local blocks = {}
    for line in (tree or ""):gmatch("[^\n]+") do
        local fields = {}
        for value in line:gmatch("[^\t]+") do fields[#fields + 1] = value end
        local from, to = tonumber(fields[2]), tonumber(fields[3])
        if from and to and fields[5] then
            local text = fields[5]:match("^([^\31]*)") or ""
            blocks[#blocks + 1] = { from = from, to = to, text = text, line = line }
        end
    end
    return blocks
end

-- 上游词块恰好完整覆盖 [c0, c1] 时直接复用（保留 GPT-2 选词、概览/焦点备选与词块边界）。
local function upstream_slice(upstream, c0, c1)
    local slice, cur = {}, c0
    for _, b in ipairs(upstream) do
        if b.from >= c0 and b.to <= c1 then
            if b.from ~= cur then return nil end
            slice[#slice + 1] = b
            cur = b.to
        end
    end
    if cur == c1 and #slice > 0 then return slice end
    return nil
end

-- 上游词块跨界无法直接复用时，按词库贪心把中文段切成词块（每块保留准确自然码范围，
-- 支持 Tab 聚焦、数字改字与 [ / ] 伸缩分词）。
local function segment_chinese(env, cn_units)
    local blocks, i, n = {}, 1, #cn_units
    while i <= n do
        local best_j, best_text
        -- 优先找最长非 sentence 词条（词库整词，最多 4 个音节）。
        for j = math.min(n, i + 3), i, -1 do
            local sub = {}
            for k = i, j do sub[#sub + 1] = cn_units[k].code end
            local sub_code = table.concat(sub)
            local seg = Segment(0, #sub_code)
            seg.tags = Set { "abc" }
            local tr = env.translator:query(sub_code, seg)
            if tr then
                for cand in tr:iter() do
                    if cand._end == #sub_code and cand.text ~= "" then
                        if j == i or cand.type ~= "sentence" then
                            best_j, best_text = j, cand.text
                        end
                    end
                    break
                end
            end
            if best_j then break end
        end
        if not best_j then
            -- 兜底：整段剩余一次翻译成一个块
            local sub = {}
            for k = i, n do sub[#sub + 1] = cn_units[k].code end
            local sub_code = table.concat(sub)
            local text = translate(env, sub_code)
            if not text then return nil end
            blocks[#blocks + 1] = { c0 = cn_units[i].c0, c1 = cn_units[n].c1, code = sub_code, text = text }
            break
        end
        local sub = {}
        for k = i, best_j do sub[#sub + 1] = cn_units[k].code end
        blocks[#blocks + 1] = { c0 = cn_units[i].c0, c1 = cn_units[best_j].c1,
                                code = table.concat(sub), text = best_text }
        i = best_j + 1
    end
    return blocks
end

-- 中文夹英文：从左到右，每个位置找最长的、切不成音节的英文词（最后一段可以是英文词的前缀），
-- 找不到就把这个单元算作中文。中文和英文都有时返回分段列表，否则返回 nil。
local function build_mixed(env, raw, units)
    if #units < 2 then return nil end
    local spans, r, c = {}, 0, 0
    for i, u in ipairs(units) do
        spans[i] = { r0 = r, r1 = r + #u.raw, c0 = c, c1 = c + #u.code, code = u.code }
        r = r + #u.raw
        c = c + #u.code
    end

    local function dict_match(from)
        local r0 = spans[from].r0
        for to = #units, from, -1 do
            local r1 = spans[to].r1
            local len = r1 - r0
            if len >= 2 and len <= max_len then
                local sub = raw:sub(r0 + 1, r1)
                local hit = words[sub]
                    or (to == #units and len >= 3 and prefixes[sub] and not typing_chinese(units, from, to))
                if hit and not all_clean(units, from, to) then return to, sub end
            end
        end
    end

    -- 单元 i 是完整音节，它的前半段也是一个完整音节，剩下的字母连着后面的单元是英文词（至少 5 个字母）。
    -- 返回最长的：前半段的自然码、英文词、英文词止的单元。
    local function split_match(i)
        local u, best = units[i], nil
        for k = 1, #u.raw - 1 do
            local okp, pre = pcall(quanpin._tokenize, u.raw:sub(1, k), "", false, "quanpin")
            if okp and pre and #pre == 1 and is_clean(pre[1]) then
                local r0 = spans[i].r0 + k
                for to = #units, i + 1, -1 do
                    local len = spans[to].r1 - r0
                    if len >= 5 and len <= max_len and (not best or len > #best.word) then
                        local sub = raw:sub(r0 + 1, spans[to].r1)
                        if words[sub] and not all_clean(units, i + 1, to) then
                            best = { code = pre[1].code, word = sub, to = to }
                            break
                        end
                    end
                end
            end
        end
        return best
    end

    local function append_cn(parts, sp, override_code)
        local last = parts[#parts]
        local cn_unit = { c0 = sp.c0, c1 = sp.c1, code = override_code or sp.code }
        if last and last.cn_units then
            last.cn_units[#last.cn_units + 1] = cn_unit
            last.c1 = sp.c1
            last.code = last.code .. cn_unit.code
        else
            parts[#parts + 1] = { c0 = sp.c0, c1 = sp.c1, code = cn_unit.code, cn_units = { cn_unit } }
        end
    end

    local parts, has_en, has_cn, i = {}, false, false, 1
    while i <= #units do
        local to, word = dict_match(i)
        local en_from = i
        -- le 和后面的 t 碰巧拼成 let（laidaoletokyo）：下一个单元起有更长的英文词时，这个单元留给中文。
        if to and is_clean(units[i]) and i < #units then
            local _, next_word = dict_match(i + 1)
            if next_word and #next_word > #word then to = nil end
        end
        -- 英文词从一个完整音节的中间开始（wodeiphone 切成 wo dei phone，iphone 的 i 被 dei 吃了）：
        -- 前半段（de）当中文，后面的英文词比从下一个单元起找到的更长时才这样断。
        if is_clean(units[i]) and i < #units then
            local s = split_match(i)
            local _, next_word = dict_match(i + 1)
            if s and (not next_word or #s.word > #next_word) and (not to or #s.word > #word) then
                append_cn(parts, spans[i], s.code)
                has_cn, to, word, en_from = true, s.to, s.word, i + 1
            end
        end
        -- 词库里没有的英文（变量名、生词）：从切不成音节的单元起，连着的切不成音节的单元算一个英文词，
        -- 中间夹的一两个字母的音节也算进去（qwerty 里的 er）。
        if not to and not is_clean(units[i]) then
            local j, bad, odd, corrected, total = i, 0, 0, 0, 0
            while j <= #units do
                local u = units[j]
                if not is_clean(u) then
                    total = total + 1
                    if u.kind == "s" then corrected = corrected + 1
                    else bad = bad + 1 end
                    if u.kind == "g" or u.kind == "p" then odd = odd + 1 end
                    j = j + 1
                elseif #u.raw <= 2 and j < #units and not is_clean(units[j + 1]) then
                    total = total + 1
                    j = j + 1
                else
                    break
                end
            end
            j = j - 1
            -- 纠错/模糊音已经是中文音节，不能单独作为 OOV 的证据。变量名里也可能有纠错
            -- 单元（vllm 的 vl）；至少还有两个未解出的单元时才把它算进英文。
            local foreign = odd >= 1 or bad >= 4 or (corrected > 0 and bad >= 2)
            if spans[j].r1 - spans[i].r0 >= 4 and foreign and bad * 2 >= total
                and (corrected == 0 or bad >= 2) then
                to, word = j, raw:sub(spans[i].r0 + 1, spans[j].r1)
            end
        end
        -- 英文词后面只剩一个切不成音节的字母（qwert + y、复数的 s）：一起算进英文。
        if to and to + 1 == #units and not is_clean(units[#units]) and #units[#units].raw == 1 then
            to, word = #units, word .. units[#units].raw
        end
        if to then
            parts[#parts + 1] = { en = word, c0 = spans[en_from].c0, c1 = spans[to].c1 }
            has_en, i = true, to + 1
        else
            append_cn(parts, spans[i])
            has_cn, i = true, i + 1
        end
    end
    if not has_en or not has_cn then return nil end

    for _, p in ipairs(parts) do
        if not p.en then
            local text = translate(env, p.code)
            if not text then return nil end
            p.text = text
        end
    end
    return parts
end

-- 这段自然码在词库里有没有一个整词（马克、我们）：script_translator 覆盖整段的第一条候选
-- 不是拼出来的句子（type sentence）就算有。
local function is_lexicon_word(env, code)
    local seg = Segment(0, #code)
    seg.tags = Set { "abc" }
    local tr = env.translator:query(code, seg)
    if not tr then return false end
    for cand in tr:iter() do
        if cand._end == #code then return cand.type ~= "sentence" end
    end
    return false
end

-- 整串切得成音节、句中夹着英文词（mingtiankaimeeting）：连着的几个音节的字母是英文词
-- （至少 2 个音节、5 个字母，me e ting），这几个音节在词库里不是一个整词、里面和跨边的地方
-- 也没有多音节的词时，换成英文，前后的中文各查一次。取最长的一段。
local function codes(units, i, j)
    local t = {}
    for k = i, j do t[#t + 1] = units[k].code end
    return table.concat(t)
end

-- a..b 这段里或者跨着它的边有没有一个多音节的整词：的女儿（de nv er 是 denver）、
-- 客户满意（hu man 是 human）。有就是中文。只看 4 个音节以内的词。
local function overlaps_word(env, units, a, b)
    for i = math.max(1, a - 3), b do
        for j = math.max(i + 1, a), math.min(#units, i + 3) do
            if not (i == a and j == b) and is_lexicon_word(env, codes(units, i, j)) then return true end
        end
    end
    return false
end

local function lexicon_run(env, units)
    local found = {}
    for a = 1, #units - 1 do
        local raw = units[a].raw
        for b = a + 1, #units do
            raw = raw .. units[b].raw
            if #raw > max_len then break end
            if #raw >= 5 and words[raw] and not (a == 1 and b == #units) then
                found[#found + 1] = { a = a, b = b, raw = raw }
            end
        end
    end
    table.sort(found, function(x, y) return #x.raw > #y.raw end)
    local best
    for _, f in ipairs(found) do
        if not is_lexicon_word(env, codes(units, f.a, f.b)) and not overlaps_word(env, units, f.a, f.b) then
            best = f
            break
        end
    end
    if not best then return nil end
    local offsets, c = {}, 0
    for i, u in ipairs(units) do
        offsets[i] = c
        c = c + #u.code
    end
    offsets[#units + 1] = c

    local parts = {}
    if best.a > 1 then
        local cn_units, sub = {}, {}
        for i = 1, best.a - 1 do
            cn_units[#cn_units + 1] = { c0 = offsets[i], c1 = offsets[i + 1], code = units[i].code }
            sub[#sub + 1] = units[i].code
        end
        local sub_code = table.concat(sub)
        local t = translate(env, sub_code)
        if not t then return nil end
        parts[#parts + 1] = { c0 = offsets[1], c1 = offsets[best.a], code = sub_code, cn_units = cn_units, text = t }
    end
    parts[#parts + 1] = { en = best.raw, c0 = offsets[best.a], c1 = offsets[best.b + 1] }
    if best.b < #units then
        local cn_units, sub = {}, {}
        for i = best.b + 1, #units do
            cn_units[#cn_units + 1] = { c0 = offsets[i], c1 = offsets[i + 1], code = units[i].code }
            sub[#sub + 1] = units[i].code
        end
        local sub_code = table.concat(sub)
        local t = translate(env, sub_code)
        if not t then return nil end
        parts[#parts + 1] = { c0 = offsets[best.b + 1], c1 = offsets[#units + 1], code = sub_code, cn_units = cn_units, text = t }
    end
    return parts
end

-- 全拼的首选该不该换成英文：返回 (纯英文字符串, nil) 或 (nil, 中英混输分段列表)。
local function quanpin_pick(env, word, tree)
    local groups = quanpin._groups(env.engine.context)
    local ok, units = pcall(quanpin._tokenize, word, "", false, "quanpin", next(groups) and groups or nil)
    if not ok or not units or #units == 0 then return nil, nil end
    if all_clean(units, 1, #units) then
        -- 整串是英文词、也切得成音节时，看中文是不是一个字一个字凑出来的：树里每块是一个词，
        -- 块数等于音节数就是没有一个多字词（meeting 是「么 额 挺」、time 是「提 么」）。
        -- 马克、那么、我们是一块，照旧中文。
        if words[word] and #units >= 2 and line_count(tree) == #units then return word, nil end
        local okr, parts = pcall(lexicon_run, env, units)
        return nil, (okr and parts or nil)
    end
    if words[word] then return word, nil end
    if #word < 3 then return nil, nil end
    local jian, odd = 0, 0
    for _, u in ipairs(units) do
        if u.kind == "j" then jian = jian + 1
        elseif u.kind ~= "s" then odd = odd + 1 end
    end
    -- 还在打一个英文词。只有一个中文词（zgr 是「中国人」）时，三个字母的不换，免得抢了简拼。
    local prefix = prefixes[word] and (odd > 0 or jian >= 2)
    local foreign = odd >= 2 or (jian + odd >= 4 and (jian + odd) * 2 >= #word)
    if (prefix or foreign) and ((#word >= 4 and prefix) or line_count(tree) ~= 1)
        and not is_clean(units[1]) and not typing_chinese(units, 1, #units) then
        return word, nil
    end
    if #word >= 4 then
        local ok2, parts = pcall(build_mixed, env, word, units)
        if ok2 and parts then return nil, parts end
    end
    return nil, nil
end

-- 只有一块、覆盖整串的树：`标记\t起\t止\t键\t文字\t备选...`，格式见 nova_sentences 的树状候选一节。
-- 备选覆盖整串（起点 0、止在末尾），选它时 nova_tree_keys 直接在菜单里找这条候选上屏。
local function english_tree(code, text, alts)
    local fields = { "0ea0", "0", tostring(#code), code, text .. "\31" }
    for _, alt in ipairs(alts) do
        fields[#fields + 1] = alt .. "\31\31" .. #code
    end
    return table.concat(fields, "\t")
end

-- 中英混输多块树：英文段独立成块（带 e 标记），中文段优先复用上游 nova_sentences/GPT-2 的词块与备选，
-- 上游跨界时再按词库切块；确保 Tab / ←→ / [ / ] / 数字改字都能对中文段单独切分修改（nova-windows#27）。
local function build_mixed_tree(env, ctx, code, parts, upstream_tree)
    local upstream = parse_upstream_tree(upstream_tree)
    local cursor = tonumber(ctx:get_property("nova_cursor") or "")
    local lines, texts = {}, {}

    local function emit_block(c0, c1, key, text, is_en, alts)
        local focused = cursor ~= nil and cursor > c0 and cursor <= c1
        local flags = is_en and "0e" or "0"
        if focused then flags = flags .. "f" end
        flags = flags .. "a0"
        local fields = { flags, tostring(c0), tostring(c1), key, text .. "\31" }
        if focused then
            local saved = {}
            for _, alt in ipairs(alts or {}) do
                fields[#fields + 1] = string.format("%s\31\31%d\31%d", alt, c1, c0)
                saved[#saved + 1] = string.format("%d:%d:%s\n", c0, c1, alt)
            end
            ctx:set_property("nova_focus_alts", table.concat(saved))
        end
        lines[#lines + 1] = table.concat(fields, "\t")
        texts[#texts + 1] = text
    end

    for _, p in ipairs(parts) do
        if p.en then
            local seg_code = code:sub(p.c0 + 1, p.c1)
            local alts = {}
            if cursor ~= nil and cursor > p.c0 and cursor <= p.c1 then
                local cn_fb = translate(env, seg_code)
                if cn_fb and cn_fb ~= p.en then alts[1] = cn_fb end
            end
            emit_block(p.c0, p.c1, seg_code, p.en, true, alts)
        else
            local slice = upstream_slice(upstream, p.c0, p.c1)
            if slice then
                for _, b in ipairs(slice) do
                    lines[#lines + 1] = b.line
                    texts[#texts + 1] = b.text
                end
            else
                local segs = p.cn_units and segment_chinese(env, p.cn_units) or nil
                if segs and #segs > 0 then
                    for _, sb in ipairs(segs) do
                        local alts = {}
                        if cursor ~= nil and cursor > sb.c0 and cursor <= sb.c1 then
                            alts = query_alts(env, sb.code, sb.text, 5)
                        end
                        emit_block(sb.c0, sb.c1, sb.code, sb.text, false, alts)
                    end
                else
                    local alts = {}
                    if cursor ~= nil and cursor > p.c0 and cursor <= p.c1 then
                        alts = query_alts(env, p.code, p.text, 5)
                    end
                    emit_block(p.c0, p.c1, p.code, p.text, false, alts)
                end
            end
        end
    end

    return table.concat(texts), table.concat(lines, "\n")
end

local function init(env)
    load_words()
    env.translator = Component.Translator(env.engine, "", "script_translator@translator")
end

local function func(input, env)
    local ctx = env.engine.context
    sync_plugin_en_dicts(ctx)
    local seg = not ctx.composition:empty() and ctx.composition:back() or nil
    local word = typed(ctx)
    if not words or not ctx:get_option("english") or not seg or seg._start ~= 0 or seg._end ~= #ctx.input
        or not seg:has_tag("abc") or seg:has_tag("date") or not word:match("^%l%l+$") then
        for cand in input:iter() do yield(cand) end
        return
    end
    local is_quanpin = ctx:get_option("quanpin")
    local known = words[word] == true
    if not known and not is_quanpin then
        for cand in input:iter() do yield(cand) end
        return
    end
    local code = ctx.input:sub(seg._start + 1, seg._end)
    local first, after = nil, 0
    for cand in input:iter() do
        if not first then
            first = cand
            local tree = ctx:get_property("nova_tree") or ""
            if chosen_in(tree) or cand.type == "date" or cand.type == "nova_phrase" then
                -- 用户已经在树里选过字，或首选是日期/符号/自定义短语，不插英文抢首位。
                yield(cand)
                for rest in input:iter() do yield(rest) end
                return
            end
            local pure_en, mixed_parts
            if is_quanpin then pure_en, mixed_parts = quanpin_pick(env, word, tree) end
            if mixed_parts then
                local top, new_tree = build_mixed_tree(env, ctx, code, mixed_parts, tree)
                ctx:set_property("nova_tree", new_tree)
                ctx:set_property("nova_tree_input", ctx.input)
                yield(Candidate("english", seg._start, seg._end, top, ""))
                if cand.text ~= top then yield(cand) end
                for rest in input:iter() do
                    if rest.text ~= top then yield(rest) end
                end
                if known and top ~= word then yield(Candidate("english", seg._start, seg._end, word, "")) end
                return
            end
            if pure_en then
                local alts = {}
                if cand.text ~= pure_en then alts[1] = cand.text end
                ctx:set_property("nova_tree", english_tree(code, pure_en, alts))
                ctx:set_property("nova_tree_input", ctx.input)
                yield(Candidate("english", seg._start, seg._end, pure_en, ""))
                if cand.text ~= pure_en then yield(cand) end
                for rest in input:iter() do
                    if rest.text ~= pure_en then yield(rest) end
                end
                return
            end
            yield(cand)
        else
            if known and after == 0 then yield(Candidate("english", seg._start, seg._end, word, "")) end
            after = after + 1
            if not known or cand.text ~= word then yield(cand) end
        end
    end
    if not known then return end
    -- 没有候选：英文是唯一的候选。只有一条中文候选时英文补在它后面。
    if not first then
        ctx:set_property("nova_tree", english_tree(code, word, {}))
        ctx:set_property("nova_tree_input", ctx.input)
        yield(Candidate("english", seg._start, seg._end, word, ""))
    elseif after == 0 then
        yield(Candidate("english", seg._start, seg._end, word, ""))
    end
end

-- nova_english_tr、nova_phrases 共用：整串是不是英文词。
local function has(word)
    load_words()
    return words and words[word] == true or false
end

return { init = init, func = func, typed = typed, has = has }
