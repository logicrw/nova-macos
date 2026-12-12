-- nova_quanpin -- 全拼输入。开关 quanpin（方案选单里的「双拼/全拼」）打开时，字母键在这里处理。
--
-- 用户打的拼音（原始字母）切成音节，每个音节换成自然码双拼，Rime 的输入（ctx.input）始终是双拼编码。
-- 解码、词块树、改错按键、GPT-2 插件都照双拼工作，不用知道全拼。
-- 面板的字母行显示原始拼音：nova_qp_raw 是拼音，nova_qp_map 是双拼每个位置（0..#输入）对应的拼音位置，
-- 逗号分隔。两个属性为空时面板直接显示输入。
--
-- 切音节：音节的二元词频（nova_quanpin.txt，scripts/wanxiang/quanpin_table.py 生成）上做 Viterbi，
-- 末尾可以是没打完的音节（按以它开头的音节的总词频打分），切不成音节的字母每个罚 40（log 量纲）。
-- 单独一个声母（b p m f d t n l g k h j q x r z c s y w，以及 zh ch sh）可以当简拼音节：nh 是你好，
-- 罚 ABBREV（见下面的常量）。简拼写成「声母键 + 通配符 V」两个字符（nVhV），和别的音节一样宽，
-- 下游的位置运算不用改；schema 的 abbrev 规则让词库认得这种编码。
-- 末尾没打完的音节也参与候选：只打了声母时保留一个双拼键，让引擎按这个声母补全；
-- 已经带了韵母字母（zho、zhon、ten）时猜词频最高的完整音节，其余高频补全作为备选，
-- 由 nova_sentences 合并（muq 出「目前」，zhon 出「中」）。前面是简拼时末尾仍当简拼（nh）。
-- 全拼的合法音节另外挂上模糊音变体码（nova_qp_alt），同样由 nova_sentences 合并。
-- 每打一个字母只重切最后 3 个单元，前面的不再变。6486 句评测逐键切分，整句切对 98.9%（加简拼之前量的）。
--   单元：s 音节（双拼两个字母）、j 简拼音节（声母键 + V）、
--   p 末尾没打完的音节（声母键，或按前缀猜出来的完整音节码）、
--   g 切不成音节的字母（原样）、a 大写辅助码（原样）、d 隔音符 '（不占双拼）、
--   x 整段原样（符号插件 o 引导的编码，如日期 orq、符号表 ofh）。
-- 拼音光标可以停在任意字母前后，包括音节中间（shi 的 h、i 前面）：逐个字母移动（默认 ←/→）按拼音字母走，
-- 按音节跳（默认 Option/Ctrl+←/→）停在单元之间，用哪组键见 nova_hotkeys。双拼光标 nova_cursor 照旧给
-- 词块树和焦点用：停在音节中间时取这个音节的第二个编码位置，前一个编码字母仍在这个音节里，焦点就是它所在的块。
-- 拼音位置记在 nova_qp_caret（`拼音位置:双拼光标`），双拼光标被别处改了（Tab、Home、点词块）就不再作数，
-- 按双拼光标换算，见 raw_cursor_of。面板按它画光标；点拼音字母时面板写 nova_qp_click 再发 F20，见 func。
-- 在中间打字、退格、Delete 改的是光标处的拼音，前后各一两个单元跟着重切（wobu|shi 退格成 wobusi 再切），
-- 光标留在改动处；固定段和树照双拼的改动平移（nova_tree_keys.replace_input）。
-- 输入被别处改了（选打错键的备选、空格上屏前半句）时，没变的头尾单元保留拼音，变了的部分从双拼反推。
-- 输入里有字母以外的字符（邮箱、网址）或以大写开头（英文）时，这次输入不再管，原样交给 Rime。
--
-- 别家双拼也走这里。每种双拼是一个插件（docs/plugins.md）：plugins/<id>/keys.tsv 是「两个键 → 音节」，
-- manifest.yaml 的 semicolon 说明用不用 ; 键。用户目录的 plugins/ 优先，其次是 app 自带的（共享目录）。
-- 用哪个由 app 设的会话属性 nova_layout 决定（插件 id），同时 zrm、quanpin 两个开关都是关的；
-- app 还设 nova_layout_dir（校验过的那份插件的文件夹），有它就只读那里：用户目录里同 id 的插件坏了时，
-- app 用的是内置的，这里也要读内置的。
-- 旧的单选开关 flypy、mspy、sogou 也还认，对到同名的插件。plugins_gen 属性变了（导入、删除插件）就重读表。
-- 打的键每两个一组，查表得到音节，再换成自然码。末尾单独一个键当没打完的音节。
-- 不切音节、不纠错、没有简拼。用 ; 的方案（微软、搜狗的 ing），; 只在前面是没打完的音节时才当拼音，
-- 别的时候照旧是选词键。选自然码时这个处理器什么都不做。

local tree_keys = require("nova_tree_keys")
local layouts = require("nova_layout")
local hotkeys = require("nova_hotkeys")

local TABLE_FILE = "nova_quanpin.txt"
local GARBAGE = -40.0
-- 简拼音节的罚分，要介于正常音节（二元分数一般在 -3 到 -12）和 GARBAGE 之间。
local ABBREV = -20.0
-- 简拼音节编码里跟在声母键后面的通配符，和 nova.schema.yaml 的 abbrev 规则一致。
local WILDCARD = "V"
-- 全拼常见别名，切分时和正规拼法当成同一个音节：
-- ① 无两点：词库与自然码按 v 记 ü（nve/lve），用户输入 nue/lue 直接等价映射，
--    避免被 Viterbi 切成 nu+e（怒阿/努额）或 lu+e（卤鹅/路额）。
-- ② 按发音打 ü：j/q/x/y 后面的 ü 规范写作 u，很多人习惯按发音打 v（jv 居、xve 学、qvan 全、yvn 云），
--    等价成 ju/xue/quan/yun。这些拼法本来都不合法（没有 v 开头的音节，j/q/x/y 也不会在音节末尾），
--    合法输入的切分不受影响；不加的话 jv 会被当成按错邻键纠成 nv（女）。
local SYLL_ALIAS = { nue = "nve", lue = "lve" }
for _, initial in ipairs({ "j", "q", "x", "y" }) do
    for _, final in ipairs({ "", "e", "an", "n" }) do
        SYLL_ALIAS[initial .. "v" .. final] = initial .. "u" .. final
    end
end

-- 模糊音。只在全拼层展开：合法音节保留用户打的码，另外发布同字节长的变体码，
-- 由 nova_sentences 在查询时合并。分组名和 nova.schema.yaml 的开关一致。
local FUZZY_INITIALS = {
    { "zh", "z", "zcs" },
    { "ch", "c", "zcs" },
    { "sh", "s", "zcs" },
    { "n", "l", "nl" },
    { "f", "h", "fh" },
    { "r", "l", "rl" },
}
local FUZZY_FINALS = {
    { "ang", "an", "nasal" },
    { "eng", "en", "nasal" },
    { "ing", "in", "nasal" },
    { "iang", "ian", "nasal" },
    { "uang", "uan", "nasal" },
}
local FUZZY_GROUPS = { "zcs", "nasal", "nl", "fh", "rl" }
-- 参考 nova_sentences 的 FUZZY_COST，单位和 log(quality) 一样；合并规则数越多罚得越重。
local FUZZY_ALT_COST = 2.5
-- 待定音节猜了一个完整音节后，其余高频补全的罚分（第 2 名起）。
local PEND_ALT_COST = 1.0
local PREFIX_SYLS = 8
-- 不成立但像模糊音的整串，作为音节参与切分。比 typo 的 -22 轻很多：
-- zuang 这样的串如果只罚 -10，会被“zuang = zuan + 待定 g”的高前缀频率盖过，出不了装/专。
local FUZZY_TYPO = -4.0
-- 模糊音拼法落在末尾时多给一点分：suang 会被算成 suan + 待定 g，
-- 有这个词频相近的竞争时，整段模糊读法（shuang）要更容易胜出。只加在结尾，不干扰句子中间。
local FUZZY_SUFFIX_BONUS = 2.0
-- 拼音纠错：切不成音节的一段字母，按打错一个键（相邻两键颠倒、漏一键、多按一个邻键或重复键、
-- 按到邻键）换成最常用的那个音节，罚 CORRECT。不含元音的一段不纠（是简拼）；
-- 比 GARBAGE 轻，切不成的才纠。纠过的单元 raw 仍是打的字母（面板和光标照旧），syl 是纠成的音节。
-- 末尾的一段要是还能打成音节（某个音节的前缀），当没打完，不纠。
-- CORRECT 比一个简拼（ABBREV）重：nih 可以是 ni + h 简拼，也可以是 niu 按到邻键，按简拼切，
-- 夹在全拼里的简拼照旧切出来。再轻纠得更多，但夹简拼的整句掉到 40%–60%。
-- 评测（gold.tsv 1898 句，整句切分）：拼对的切分不变、零误纠；全打简拼 99.2% 不变；
-- 全拼夹一个简拼 97.3% -> 96.9%；末尾以外打错一个键的整句纠回约 45%（颠倒、按到邻键纠得最多）。
local CORRECT = -22.0
-- QWERTY 上每个字母的邻键。
local NEIGHBOR = {
    q = "wa", w = "qeas", e = "wrsd", r = "etdf", t = "ryfg", y = "tugh", u = "yihj", i = "uojk",
    o = "ipkl", p = "ol", a = "qwsz", s = "awedzx", d = "serfxc", f = "drtgcv", g = "ftyhvb",
    h = "gyujbn", j = "huiknm", k = "jiolm", l = "kop", z = "asx", x = "zsdc", c = "xdfv",
    v = "cfgb", b = "vghn", n = "bhjm", m = "njk",
}
local WINDOW = 3
local BACKSPACE, DELETE, APOSTROPHE, SEMICOLON = 0xff08, 0xffff, 0x27, 0x3b
-- 面板点了拼音字母之后发这个键（F20），和 nova_tree_keys 的 REFRESH 是同一个键。
local REFRESH = 0xffd1
-- 双拼的声母键反推拼音声母（没打完的音节从双拼反推时用）。
local INITIAL_OF = { v = "zh", i = "ch", u = "sh" }
-- 能单独当简拼的声母，对应的双拼声母键。
local INITIAL_KEY = { zh = "v", ch = "i", sh = "u" }
for letter in ("bpmfdtnlgkhjqxrzcsyw"):gmatch(".") do INITIAL_KEY[letter] = letter end

local T  -- 表，所有会话共用，第一次用时读

local find_file = layouts.find_file
-- 双拼方案表在 nova_layout（T.sp、T.sp_key… 就是 layouts.store 里的同一张表）。
local load_shuangpin = layouts.load

-- 音节拆成声母（zh/ch/sh 或单辅音，或空）和韵母。y/w 按声母算。
local function split_syllable(s)
    local two = s:sub(1, 2)
    local initial = ""
    if two == "zh" or two == "ch" or two == "sh" then
        initial = two
    elseif s:match("^[bpmfdtnlgkhjqxrzcsyw]") then
        initial = s:sub(1, 1)
    end
    return initial, s:sub(#initial + 1)
end

local function merge_groups(a, b)
    if not a or a == "" then return b end
    if not b or b == "" or a == b then return a end
    return a < b and a .. "," .. b or b .. "," .. a
end

-- 一个声母/韵母在有这条规则时可能变成什么。第一条是原样，后面是变体。
local function rule_variants(value, rules, extra)
    local out = { { value, nil, 0 } }
    local function apply_list(list)
        if not list then return end
        for _, rule in ipairs(list) do
            local a, b, group, cost = rule[1], rule[2], rule[3], rule[4] or 1
            if value == a then
                out[#out + 1] = { b, group, cost }
            elseif value == b then
                out[#out + 1] = { a, group, cost }
            end
        end
    end
    apply_list(rules)
    apply_list(extra)
    return out
end

local function groups_enabled(groups, enabled)
    if not groups or groups == "" then return true end
    for group in groups:gmatch("[^,]+") do
        if not enabled[group] then return false end
    end
    return true
end

-- T.fuzzy[音节]：合法变体；T.fuzzy_typo[不成立的拼法]：最常用的目标音节。
-- 同一音节里声母和韵母规则可以叠加（zang → zhang、zan、zhan），cost 记叠加了几条。
local function build_fuzzy()
    T.fuzzy, T.fuzzy_typo, T.maxfuzzy = {}, {}, 0
    local function add_typo(typed, target, groups, cost)
        if T.code[typed] then return end
        local slot = T.fuzzy_typo[typed]
        if not slot then slot = {}; T.fuzzy_typo[typed] = slot end
        local key = groups or ""
        local old = slot[key]
        if not old or T.uni[target] > T.uni[old.target] then
            slot[key] = { target = target, groups = groups, cost = cost }
        end
        T.maxfuzzy = math.max(T.maxfuzzy, #typed)
    end
    for syllable in pairs(T.code) do
        local initial, final = split_syllable(syllable)
        local initials = rule_variants(initial, FUZZY_INITIALS, T.algebra_initials)
        local finals = rule_variants(final, FUZZY_FINALS, T.algebra_finals)
        local seen, alts = {}, {}
        for _, iopt in ipairs(initials) do
            for _, fopt in ipairs(finals) do
                local alt = iopt[1] .. fopt[1]
                local groups = merge_groups(iopt[2], fopt[2])
                local seen_key = alt .. "\0" .. (groups or "")
                if alt ~= syllable and not seen[seen_key] then
                    seen[seen_key] = true
                    local cost = iopt[3] + fopt[3]
                    if T.code[alt] then
                        alts[#alts + 1] = { alt = alt, groups = groups, cost = cost }
                    elseif groups then
                        add_typo(alt, syllable, groups, cost)
                    end
                end
            end
        end
        for _, rule in ipairs(T.algebra_syllables or {}) do
            local a, b, group, cost = rule[1], rule[2], rule[3], rule[4] or 1
            local alt
            if syllable == a then alt = b elseif syllable == b then alt = a end
            if alt and alt ~= syllable then
                local seen_key = alt .. "\0" .. group
                if not seen[seen_key] then
                    seen[seen_key] = true
                    if T.code[alt] then
                        alts[#alts + 1] = { alt = alt, groups = group, cost = cost }
                    else
                        add_typo(alt, syllable, group, cost)
                    end
                end
            end
        end
        T.fuzzy[syllable] = alts
    end
end

local function algebra_is_replace(dir)
    local f = io.open(dir .. "manifest.yaml", "rb")
    if not f then return false end
    local text = f:read("a") or ""
    f:close()
    for line in text:gsub("\r", ""):gmatch("[^\n]+") do
        local m = line:match("^mode:%s*['\"]?([%w_-]+)['\"]?")
        if m then return m == "replace" end
    end
    return false
end

local function load_algebra(dirs)
    local initials, finals, syllables = {}, {}, {}
    for dir in (dirs or ""):gmatch("[^\r\n]+") do
        if dir ~= "" then
            local path = dir:match("[/\\]$") and dir or (dir .. "/")
            if algebra_is_replace(path) then
                initials, finals, syllables = {}, {}, {}
            end
            local f = io.open(path .. "rules.tsv", "r")
            if f then
                for raw_line in f:lines() do
                    local line = raw_line:gsub("\r$", "")
                    if line ~= "" and not line:match("^#") then
                        local parts = {}
                        for part in (line .. "\t"):gmatch("([^\t]*)\t") do
                            parts[#parts + 1] = part
                        end
                        if (#parts == 3 or #parts == 4) and parts[2]:match("^[a-z]+$") and parts[3]:match("^[a-z]+$")
                            and parts[2] ~= parts[3] then
                            local cost = 1
                            if #parts == 4 and parts[4] ~= "" then cost = tonumber(parts[4]) end
                            if cost and cost > 0 then
                                local kind = parts[1]
                                local rule = { parts[2], parts[3], "algebra", cost }
                                if kind == "initial" then
                                    initials[#initials + 1] = rule
                                elseif kind == "final" then
                                    finals[#finals + 1] = rule
                                elseif kind == "syllable" then
                                    syllables[#syllables + 1] = rule
                                end
                            end
                        end
                    end
                end
                f:close()
            end
        end
    end
    T.algebra_initials, T.algebra_finals, T.algebra_syllables = initials, finals, syllables
    T.has_algebra = #initials > 0 or #finals > 0 or #syllables > 0
end

local function sync_algebra(ctx)
    if not T or not ctx then return end
    local gen = ctx:get_property("nova_plugins_gen") or ""
    local dirs = ctx:get_property("nova_algebra_dirs") or ""
    local sig = gen .. "\n" .. dirs
    if T.algebra_sig ~= sig then
        local had = T.has_algebra
        load_algebra(dirs)
        T.algebra_sig = sig
        if had or T.has_algebra then build_fuzzy() end
    end
end

-- 现在启用的模糊音分组（由 type: algebra 插件驱动），以及稳定的签名（改动时清 nova_sentences 缓存）。
local function fuzzy_groups(ctx)
    sync_algebra(ctx)
    local set, names = {}, {}
    if T.has_algebra then
        set["algebra"] = true
        names[#names + 1] = "algebra:" .. (T.algebra_sig or ""):gsub("\n", "|")
    end
    return set, table.concat(names, ",")
end

local function load_table()
    if T then return T end
    T = { code = {}, uni = {}, bi = {}, lu = {}, lp = {}, prefix_syl = {}, prefix_code = {},
          inv = {}, rev = {}, maxl = 1, fix = {}, maxfix = 0, fuzzy = {}, fuzzy_typo = {}, maxfuzzy = 0,
          algebra_initials = {}, algebra_finals = {}, algebra_syllables = {}, has_algebra = false, algebra_sig = "\n",
          sp = layouts.store.sp, sp_key = layouts.store.sp_key, sp_first = layouts.store.sp_first,
          sp_semicolon = layouts.store.sp_semicolon, sp_gen = layouts.store.sp_gen,
          sp_initial = layouts.store.sp_initial, sp_initial_key = layouts.store.sp_initial_key }
    local path = find_file(TABLE_FILE)
    if not path then
        log.error("nova_quanpin: " .. TABLE_FILE .. " not found")
        return T
    end
    local total = 0
    for line in io.lines(path) do
        local kind, a, b, count = line:match("^(%a)\t(%S+)\t(%S+)\t(%d+)")
        if kind == "s" then
            count = tonumber(count)
            T.code[a], T.uni[a] = b, count
            total = total + count
            T.maxl = math.max(T.maxl, #a)
            if not T.inv[b] or count > T.uni[T.inv[b]] then T.inv[b] = a end
            local rev = T.rev[b]
            if not rev then rev = {}; T.rev[b] = rev end
            rev[#rev + 1] = a
        elseif kind == "b" then
            T.bi[a .. " " .. b] = tonumber(count)
        end
    end
    local mass, best = {}, {}
    for syllable, count in pairs(T.uni) do
        T.lu[syllable] = math.log((count + 1) / total)
        for i = 1, #syllable - 1 do
            local prefix = syllable:sub(1, i)
            mass[prefix] = (mass[prefix] or 0) + count
            if not best[prefix] or count > T.uni[best[prefix]] then best[prefix] = syllable end
            local list = T.prefix_syl[prefix]
            if not list then list = {}; T.prefix_syl[prefix] = list end
            list[#list + 1] = syllable
        end
    end
    for prefix, m in pairs(mass) do
        T.lp[prefix] = math.log((m + 1) / total)
        -- 全拼补全开关关闭时沿用旧行为：待定音节只占一个双拼键，
        -- 不提前猜成某个完整音节。
        T.prefix_code[prefix] = T.code[best[prefix]]:sub(1, 1)
    end
    -- 别名打到一半（xvan 打到 xv、xva）按对应正规拼法的前缀（xu、xua）算，不会先被切成 xu + a。
    for alias, canon in pairs(SYLL_ALIAS) do
        for i = 2, #alias do
            local a, c = alias:sub(1, i), canon:sub(1, i)
            if not T.lp[a] and T.lp[c] then
                T.lp[a], T.prefix_code[a], T.prefix_syl[a] = T.lp[c], T.prefix_code[c], T.prefix_syl[c]
            end
        end
    end
    -- 每个前缀只留最常用的几个补全音节，待定音节猜主码和备选时用。
    for _, list in pairs(T.prefix_syl) do
        table.sort(list, function(a, b) return T.uni[a] > T.uni[b] end)
        for i = #list, PREFIX_SYLS + 1, -1 do list[i] = nil end
    end
    -- 纠错表：打错一个键的拼法 -> 最常用的音节。本身是音节的拼法不收；短于 2 个字母的不收（是简拼）。
    local function add(typo, syllable)
        -- 不含元音的不收：那是一串简拼（zd 是「知道」，不是 ze 按错了邻键）。
        if #typo < 2 or T.code[typo] or SYLL_ALIAS[typo] or not typo:find("[aeiouv]") then return end
        local old = T.fix[typo]
        if not old or T.uni[syllable] > T.uni[old] then T.fix[typo] = syllable end
        T.maxfix = math.max(T.maxfix, #typo)
    end
    for s in pairs(T.uni) do
        local n = #s
        for k = 1, n do
            local before, ch, after = s:sub(1, k - 1), s:sub(k, k), s:sub(k + 1)
            add(before .. after, s)  -- 漏一键
            for nb in (NEIGHBOR[ch] or ""):gmatch(".") do
                add(before .. nb .. after, s)          -- 按到邻键
                add(before .. nb .. ch .. after, s)    -- 多按一个邻键（在前）
                add(before .. ch .. nb .. after, s)    -- 多按一个邻键（在后）
            end
            add(before .. ch .. ch .. after, s)        -- 重复按了一下
            if k < n and ch ~= s:sub(k + 1, k + 1) then  -- 相邻两键颠倒
                add(before .. s:sub(k + 1, k + 1) .. ch .. s:sub(k + 2), s)
            end
        end
    end
    build_fuzzy()
    return T
end

-- 现在要转码的输入方式："quanpin"、别家双拼插件的 id，或者 nil（自然码、形码、读不到的插件，这里不管）。见 nova_layout。
-- 双拼简拼混输：键位插件 keys.yaml 写了 sp_mixed: true（市场插件「双拼简拼混输」）时打开。
-- 属性 nova_sp_mixed=1 也能打开，只给测试用。
local function sp_mixed(ctx)
    return ctx:get_property("nova_sp_mixed") == "1" or hotkeys.sp_mixed(ctx)
end

local function layout_of(ctx)
    local r = layouts.resolve(ctx)
    if r.transcoded then return r.id end
    -- 双拼简拼混输（nova_sp_mixed）：自然码也要滑动切分，原样走这里（自然码的转码就是原样）。
    if r.native and sp_mixed(ctx) and load_shuangpin(r.id, ctx:get_property("nova_plugins_gen") or "") then return r.id end
    return nil
end

-- 别家双拼的一串键切成单元：每两个键一个音节，末尾单独一个键是没打完的音节。
-- abbrev（开关 sp_abbrev，默认关）：末尾单独一个声母键当简拼（声母键 + V，和全拼的简拼一样），
-- 只打 l 出「了」，iifjl（小鹤）出「吃饭了」。前面有切不成音节的键时不换：两两配对已经错开了。
local function sp_segment(text, layout, abbrev)
    local sp, first, out = T.sp[layout], T.sp_first[layout], {}
    local i = 1
    local clean = true
    while i <= #text do
        local pair = text:sub(i, i + 1)
        local syllable = #pair == 2 and sp[pair]
        if syllable then
            out[#out + 1] = { raw = pair, code = T.code[syllable], kind = "s", syl = syllable }
            i = i + 2
        elseif #pair == 1 and abbrev and clean and T.sp_initial[layout][pair] then
            out[#out + 1] = { raw = pair, code = T.sp_initial[layout][pair] .. WILDCARD, kind = "j" }
            i = i + 1
        elseif #pair == 1 and first[pair] then
            out[#out + 1] = { raw = pair, code = first[pair], kind = "p" }
            i = i + 1
        else
            local ch = text:sub(i, i)
            out[#out + 1] = { raw = ch, code = ch == ";" and "" or ch, kind = "g" }
            clean = false
            i = i + 1
        end
    end
    return out
end

-- 双拼简拼混输（nova_sp_mixed）：
-- 滑动切分：从左往右，两个键是合法音节就取这个音节，否则这一个键当声母（声母键 + V，和全拼的简拼一样；
-- a/e/o 这类零声母键按这个键最常见音节的首字母）。整串按两两对齐本来就全是合法音节时，结果和对齐切分一样，
-- 只有对不齐的输入才会出现简拼。末尾单独一个键也当简拼（tadkl 出「他到了」，按数字键选字），
-- 只有整段就这一个键时照旧是没打完的音节（单打一个键归「双拼单键出字」管）。
local function sp_initial_code(layout, ch)
    local ini = T.sp_initial[layout][ch]
    if ini then return ini end
    if ch:match("[aeo]") then return T.sp_first[layout][ch] end
end

-- closed：这段后面紧跟着用户打的分隔符 '：整段只有一个键时也当声母，不当没打完的音节。
local function sp_slide(text, layout, after_abbr, closed)
    local sp, first, out = T.sp[layout], T.sp_first[layout], {}
    local i = 1
    while i <= #text do
        local pair = text:sub(i, i + 1)
        local syllable = #pair == 2 and sp[pair]
        local ch = text:sub(i, i)
        local prev_j = (#out > 0 and out[#out].kind == "j") or (#out == 0 and after_abbr)
        local ini = sp_initial_code(layout, ch)
        if syllable then
            out[#out + 1] = { raw = pair, code = T.code[syllable], kind = "s", syl = syllable }
            i = i + 2
        elseif i == #text and #out == 0 and not prev_j and not closed and first[ch] then
            out[#out + 1] = { raw = ch, code = first[ch], kind = "p" }
            i = i + 1
        elseif ini then
            out[#out + 1] = { raw = ch, code = ini .. WILDCARD, kind = "j" }
            i = i + 1
        else
            out[#out + 1] = { raw = ch, code = ch == ";" and "" or ch, kind = "g" }
            i = i + 1
        end
    end
    return out
end

-- 纯简拼：按两键对齐一个完整音节都切不出（偶数长度），而且每一对两个键都按声母读时能对上一个两字的词，
-- 就全按声母（avwm 是 av|wm，都不是音节，「按照」「我们」都有，出 a'v'w'm；小鹤 vw 虽然是 zhei，但跨在两对中间，
-- 不算）。qkwm 的 qk 是音节，照滑动切分出 qk'w'm「请我们」。整词由 lookup(code, chars) 判定（不算拼出来的整句）。
local function sp_pure(text, layout, units, lookup)
    if not lookup or #text < 2 or #text > 8 or #text % 2 == 1 then return units end
    local sp, all = T.sp[layout], {}
    for i = 1, #text, 2 do
        if sp[text:sub(i, i + 1)] then return units end
        local a = sp_initial_code(layout, text:sub(i, i))
        local b = sp_initial_code(layout, text:sub(i + 1, i + 1))
        if not a or not b or not lookup(a .. WILDCARD .. b .. WILDCARD, 2) then return units end
        all[#all + 1] = { raw = text:sub(i, i), code = a .. WILDCARD, kind = "j" }
        all[#all + 1] = { raw = text:sub(i + 1, i + 1), code = b .. WILDCARD, kind = "j" }
    end
    return all
end

-- 音节 b 跟在 a 后面的分数。a 为 "" 时只看 b 自己的词频。
local function bigram(a, b)
    if a == "" then return T.lu[b] end
    local c = T.bi[a .. " " .. b] or 0
    return math.log(0.7 * c / T.uni[a] + 0.3 * math.exp(T.lu[b]))
end

-- 一串小写字母切成单元。prev 是它前面的音节（没有时为 ""），after_abbr 是它前面的单元是不是简拼，
-- at_start 是它是不是整个输入的开头。
local function segment(text, prev, after_abbr, fuzzy, partial, at_start)
    local n = #text
    local best = {}
    for i = 0, n do best[i] = {} end
    best[0][prev] = { 0.0 }
    for i = 0, n - 1 do
        for last, entry in pairs(best[i]) do
            local score = entry[1]
            for l = 1, math.min(T.maxl, n - i) do
                local s = text:sub(i + 1, i + l)
                local canon = SYLL_ALIAS[s] or s
                if T.code[canon] then
                    local v = score + bigram(last, canon)
                    local old = best[i + l][canon]
                    if not old or v > old[1] then best[i + l][canon] = { v, i, last, s, "s", canon ~= s and canon or nil } end
                end
            end
            for l = 2, math.min(T.maxfix, n - i) do
                local s = text:sub(i + 1, i + l)
                local fix = T.fix[s]
                if fix and (i + l < n or not T.lp[s]) then
                    local v = score + bigram(last, fix) + CORRECT
                    local old = best[i + l][fix]
                    if not old or v > old[1] then best[i + l][fix] = { v, i, last, s, "s", fix } end
                end
            end
            -- 模糊音拼法（zuang、suang、sei）作为整音节参与切分，不然会被切成 zu + ang。
            if fuzzy then
                for l = 2, math.min(T.maxfuzzy, n - i) do
                    local s = text:sub(i + 1, i + l)
                    local slot = T.fuzzy_typo[s]
                    if slot then
                        local pick
                        for _, entry in pairs(slot) do
                            if groups_enabled(entry.groups, fuzzy) and (not pick
                                or entry.cost < pick.cost
                                or (entry.cost == pick.cost and T.uni[entry.target] > T.uni[pick.target])) then
                                pick = entry
                            end
                        end
                        -- 本身还是某个音节的前缀时（zua 是 zuan 的前缀），留给待定音节逻辑：
                        -- 主码猜最常用的补全，模糊前缀（zhua）作为备选，两边的字都能看到。
                        if pick and not T.lp[s] then
                            local bonus = i + l == n and FUZZY_SUFFIX_BONUS or 0
                            local v = score + bigram(last, pick.target) + FUZZY_TYPO * pick.cost + bonus
                            local old = best[i + l][pick.target]
                            if not old or v > old[1] then
                                best[i + l][pick.target] = { v, i, last, s, "s", pick.target }
                            end
                        end
                    end
                end
            end
            local v = score + GARBAGE
            local old = best[i + 1][""]
            if not old or v > old[1] then best[i + 1][""] = { v, i, last, text:sub(i + 1, i + 1), "g" } end
            for l = 1, math.min(2, n - i) do
                local s = text:sub(i + 1, i + l)
                if INITIAL_KEY[s] then
                    v = score + ABBREV
                    old = best[i + l][""]
                    if not old or v > old[1] then best[i + l][""] = { v, i, last, s, "j" } end
                end
            end
        end
    end
    local top, top_i, top_last, top_part = nil, n, nil, nil
    for last, entry in pairs(best[n]) do
        if not top or entry[1] > top then top, top_last, top_part = entry[1], last, nil end
    end
    local top_entry = top_last and top_last ~= "" and best[n][top_last]
    local clean_end = top_entry and top_entry[5] == "s" and (top_entry[6] == nil or SYLL_ALIAS[top_entry[4]] == top_entry[6])
    for i = math.max(0, n - T.maxl + 1), n - 1 do
        local part = text:sub(i + 1)
        local lp = T.lp[part]
        -- 没打完的部分本身是音节时，只按完整音节和前一个音节一起算（上面 best[n] 已经算过）。
        -- 按前缀总频率算会偏向后面还有字母：enen 会切成 e + nen(g)，打不出「嗯嗯」。
        -- 已经能以完整音节收尾时，不让单字母待定尾巴（n/g/r）把它拆散：
        -- 否则 yigen / lianggen / suoyin / namen 会因为 yi+ge、suo+yi 词频太高被拆成 yi+ge+n，打不出「一根」「索引」。
        -- 别名（xv 是 xu）本身就是完整音节，和正规拼法一样不算没打完。
        if lp and not T.code[SYLL_ALIAS[part] or part] and not (clean_end and #part == 1) then
            for last, entry in pairs(best[i]) do
                if not top or entry[1] + lp > top then top, top_i, top_last, top_part = entry[1] + lp, i, last, part end
            end
        end
    end
    -- 整个串本身是合法音节（只是比较生僻，biang、feng），却被当成了「完整音节 + 待定尾巴」时，
    -- 优先整音节；模糊音变体在 nova_sentences 查询时再合并（biang 会列出 bian 的字）。
    local text_canon = SYLL_ALIAS[text] or text
    if top_part and T.code[text_canon] and T.fuzzy[text_canon] and #T.fuzzy[text_canon] > 0 and best[n][text_canon] then
        top_i, top_last, top_part = n, text_canon, nil
    end
    local out = {}
    -- 没打完的部分自己就是音节时（xi 后面可能还有 an），先按这个音节出字，接着打再重切。
    if top_part and T.code[top_part] then
        out[1] = { raw = top_part, code = T.code[top_part], kind = "s" }
    elseif top_part then
        local code
        if not partial then
            -- 全拼补全关闭：和旧版一样只留一个双拼键，末尾的字母不参与解码。
            code = T.prefix_code[top_part] or INITIAL_KEY[split_syllable(top_part)] or top_part:sub(1, 1)
        elseif INITIAL_KEY[top_part] then
            -- 只有声母时保留一个双拼键，让引擎按这个声母补全所有音节。
            -- 主码用用户实际打的声母键（z 就是 z，zh 才是 v），模糊音的另一边作为备选。
            code = INITIAL_KEY[top_part]
        else
            -- 已经带了韵母字母（zho、zhon、ten、zua）时猜词频最高的完整音节，
            -- 否则引擎会把它们都压成声母键，zhon 会出所有 zh 音节。
            local list = T.prefix_syl[top_part]
            code = list and list[1] and T.code[list[1]]
            if not code then
                local initial = split_syllable(top_part)
                code = INITIAL_KEY[initial] or top_part:sub(1, 1)
            end
        end
        out[1] = { raw = top_part, code = code, kind = "p" }
    end
    local i, last = top_i, top_last
    while i > 0 do
        local entry = best[i][last]
        local raw, kind, fix = entry[4], entry[5], entry[6]
        local code = raw
        if kind == "s" then code = T.code[fix or raw] elseif kind == "j" then code = INITIAL_KEY[raw] .. WILDCARD end
        table.insert(out, 1, { raw = raw, code = code, kind = kind, syl = fix })
        i, last = entry[2], entry[3]
    end
    -- 末尾单独一个声母、前面是简拼：也当简拼。前面是完整音节时仍留着不动，见文件头。
    -- 整个输入只有这一个声母时也当简拼（n 出「你、那」）：前面没有词，不会搅动什么。
    local tail, before = out[#out], out[#out - 1]
    if tail and tail.kind == "p" and INITIAL_KEY[tail.raw]
        and (before and before.kind == "j" or not before and (after_abbr or at_start)) then
        tail.code, tail.kind = INITIAL_KEY[tail.raw] .. WILDCARD, "j"
    end
    return out
end

-- 一段原始字母（可能夹着大写和 '）切成单元。prev、after_abbr、at_start 同上。
local function tokenize(raw, prev, after_abbr, layout, fuzzy, partial, at_start, abbrev, slide, lookup)
    local sp = layout and layout ~= "quanpin"
    local out, pos = {}, 1
    while pos <= #raw do
        local run = raw:match(sp and "^[%l;]+" or "^%l+", pos)
        if run then
            -- 后面紧跟大写（辅助码）时不当简拼：辅助码只跟在完整音节后面。
            local aux_next = raw:sub(pos + #run, pos + #run):match("%u")
            -- 用户自己打的分隔符 '：紧挨着它的单独一个键当声母（h'd 是 h + d，不是 hd 这个音节）。
            local delim_before = pos > 1 and raw:sub(pos - 1, pos - 1) == "'"
            local delim_after = raw:sub(pos + #run, pos + #run) == "'"
            local units = sp and (slide and not aux_next
                    and sp_pure(run, layout, sp_slide(run, layout, (after_abbr and pos == 1) or delim_before, delim_after),
                        lookup)
                    or sp_segment(run, layout, abbrev and not aux_next))
                or segment(run, prev, after_abbr, fuzzy, partial, at_start and pos == 1)
            for _, unit in ipairs(units) do out[#out + 1] = unit end
            pos = pos + #run
        else
            local ch = raw:sub(pos, pos)
            out[#out + 1] = { raw = ch, code = ch == "'" and "" or ch, kind = ch == "'" and "d" or "a" }
            pos = pos + 1
        end
        local last = out[#out]
        prev = last and last.kind == "s" and (last.syl or last.raw) or ""
        after_abbr = last ~= nil and last.kind == "j"
    end
    return out
end

local function concat(units, field, from, to)
    local parts = {}
    for i = from or 1, to or #units do parts[#parts + 1] = units[i][field] end
    return table.concat(parts)
end

-- 双拼编码反推单元（输入被别处改了时用）。layout 是别家双拼时，单元的 raw 写成那家的键。
local function from_code(code, layout)
    local sp_key = layout and T.sp_key[layout]
    local out, pos = {}, 1
    while pos <= #code do
        local pair = code:match("^%l%l", pos)
        local syllable = pair and T.inv[pair]
        local key = code:match("^%l" .. WILDCARD, pos)
        if syllable and sp_key then
            out[#out + 1] = { raw = sp_key[syllable] or pair, code = pair, kind = "s", syl = syllable }
            pos = pos + 2
        elseif syllable then
            out[#out + 1] = { raw = syllable, code = pair, kind = "s" }
            pos = pos + 2
        elseif key and sp_key then
            -- 双拼的简拼（sp_abbrev）：raw 是那家的声母键。
            local ikey = T.sp_initial_key[layout] and T.sp_initial_key[layout][key:sub(1, 1)]
            out[#out + 1] = { raw = ikey or key:sub(1, 1), code = key, kind = "j" }
            pos = pos + 2
        elseif key then
            out[#out + 1] = { raw = INITIAL_OF[key:sub(1, 1)] or key:sub(1, 1), code = key, kind = "j" }
            pos = pos + 2
        else
            local ch = code:sub(pos, pos)
            if ch:match("%u") then
                out[#out + 1] = { raw = ch, code = ch, kind = "a" }
            elseif pos == #code and sp_key then
                -- 三家的声母键和自然码相同（zh ch sh 也是 v i u），没打完的音节原样就是那家的键。
                out[#out + 1] = { raw = ch, code = ch, kind = "p" }
            elseif pos == #code then
                out[#out + 1] = { raw = INITIAL_OF[ch] or ch, code = ch, kind = "p" }
            else
                out[#out + 1] = { raw = ch, code = ch, kind = "g" }
            end
            pos = pos + 1
        end
    end
    return out
end

-- 让 env.units 和 ctx.input 对上。没变的头尾单元原样保留。
local function sync(env, ctx)
    local input = ctx.input
    if input == env.code then return end
    local units = env.units or {}
    local head, pos = {}, 1
    for _, unit in ipairs(units) do
        if input:sub(pos, pos + #unit.code - 1) ~= unit.code then break end
        head[#head + 1] = unit
        pos = pos + #unit.code
    end
    local tail, stop = {}, #input
    for i = #units, #head + 1, -1 do
        local unit = units[i]
        if stop - #unit.code + 1 < pos or input:sub(stop - #unit.code + 1, stop) ~= unit.code then break end
        table.insert(tail, 1, unit)
        stop = stop - #unit.code
    end
    local middle = from_code(input:sub(pos, stop), env.layout)
    for _, unit in ipairs(middle) do head[#head + 1] = unit end
    for _, unit in ipairs(tail) do head[#head + 1] = unit end
    env.units, env.code = head, input
end

-- 每个单元的拼音起止和双拼起止。
local function spans(units)
    local list, r, c = {}, 0, 0
    for i, unit in ipairs(units) do
        list[i] = { r, r + #unit.raw, c, c + #unit.code }
        r, c = r + #unit.raw, c + #unit.code
    end
    return list
end

-- 拼音位置 r 对应的双拼光标：在单元边界上时是前面那个单元的双拼末尾；在单元中间时是这个单元的
-- 第二个编码位置（只有一个编码字母的单元取末尾），前一个编码字母在这个单元里，焦点算这个单元的块。
local function code_cursor(units, r)
    local c = 0
    for _, s in ipairs(spans(units)) do
        if r >= s[2] then c = s[4]
        elseif r > s[1] then return math.min(s[3] + 1, s[4])
        else break end
    end
    return c
end

-- 拼音光标：返回 拼音位置, 有没有焦点, 双拼光标（length 是双拼输入的长度）。
-- nova_qp_caret 记的双拼光标和 nova_cursor 一样、拼音位置也对得上这个双拼光标时，用它记的拼音位置；
-- 否则按双拼光标换算：前面那个单元的拼音末尾（音节中间的双拼位置对到音节开头）。
local function raw_cursor_of(ctx, units, length)
    local sp = spans(units)
    local raw_length = #sp > 0 and sp[#sp][2] or 0
    local cursor = tonumber(ctx:get_property("nova_cursor") or "")
    if not cursor then return raw_length, false, length end
    cursor = math.min(math.max(0, cursor), length)
    local r, c = (ctx:get_property("nova_qp_caret") or ""):match("^(%d+):(%d+)$")
    r, c = tonumber(r), tonumber(c)
    if r and c == cursor and r <= raw_length and code_cursor(units, r) == cursor then return r, true, cursor end
    local raw = 0
    for _, s in ipairs(sp) do
        if s[4] <= cursor then raw = s[2] end
    end
    return raw, true, cursor
end

-- 拼音光标移到 r。focused=false 时回到末尾、没有焦点。移动光标时备选回到第一页。
local function set_raw_cursor(ctx, units, r, focused)
    if focused then
        local c = code_cursor(units, r)
        ctx:set_property("nova_cursor", tostring(c))
        ctx:set_property("nova_qp_caret", r .. ":" .. c)
    else
        ctx:set_property("nova_cursor", "")
        ctx:set_property("nova_qp_caret", "")
    end
    ctx:set_property("nova_alt_page", "")
end

-- 按音节跳时停的拼音位置：开头和每个单元的末尾。隔音符 ' 前后算一处（停在 ' 前面）。
local function raw_boundaries(units)
    local list = { 0 }
    for i, s in ipairs(spans(units)) do
        if (units[i].kind ~= "d" or i == #units) and s[2] ~= list[#list] then list[#list + 1] = s[2] end
    end
    return list
end

-- 一个单元的模糊/补全备选，码长和主码相同，nova_sentences 替换后位置不用换算。
local function unit_alternates(unit, groups)
    local out, seen = {}, {}
    local function add(code, cost)
        if code and code ~= unit.code and #code == #unit.code and not seen[code] then
            seen[code] = true
            out[#out + 1] = { code = code, cost = cost or FUZZY_ALT_COST }
        end
    end
    if unit.kind == "p" then
        local raw = unit.raw or ""
        if #unit.code == 1 then
            -- 只打了声母：主码就是用户实际打的声母键；这里补上模糊配对的键
            -- （z↔v、c↔i、s↔u、n↔l），两边的补全都查。
            local function check_initial_rules(rules)
                for _, rule in ipairs(rules or {}) do
                    local a, b, group, cost = rule[1], rule[2], rule[3], rule[4] or 1
                    local target
                    if raw == a then target = b elseif raw == b then target = a end
                    if target and groups[group] and INITIAL_KEY[target] then
                        add(INITIAL_KEY[target], FUZZY_ALT_COST * cost)
                    end
                end
            end
            check_initial_rules(FUZZY_INITIALS)
            check_initial_rules(T.algebra_initials)
        else
            -- 带了韵母字母：先猜了一个完整音节，其余高频补全是备选。
            local list = T.prefix_syl[raw]
            if list then
                for rank = 2, #list do
                    add(T.code[list[rank]], PEND_ALT_COST + 0.5 * (rank - 2))
                end
            end
            -- 再把声母换成模糊音、剩下的韵母前缀保留，找那边的补全（zon 也会出中）。
            local initial, final = split_syllable(raw)
            local function check_prefix_initial_rules(rules)
                for _, rule in ipairs(rules or {}) do
                    local a, b, group, cost = rule[1], rule[2], rule[3], rule[4] or 1
                    local alt_initial
                    if initial == a then alt_initial = b elseif initial == b then alt_initial = a end
                    if alt_initial and groups[group] then
                        local alt_prefix = alt_initial .. final
                        local alts = T.prefix_syl[alt_prefix] or {}
                        local base_cost = FUZZY_ALT_COST * cost
                        -- 换完声母后剩下正好是个音节时（zua → zhua），先列它；
                        -- 否则列以它开头的高频补全（zon → zhong、zhou）。
                        if T.code[alt_prefix] then add(T.code[alt_prefix], base_cost) end
                        local rank = 0
                        for i = 1, #alts do
                            if alts[i] ~= alt_prefix then
                                rank = rank + 1
                                add(T.code[alts[i]], base_cost + 0.5 * rank)
                                if rank >= 2 then break end
                            end
                        end
                    end
                end
            end
            check_prefix_initial_rules(FUZZY_INITIALS)
            check_prefix_initial_rules(T.algebra_initials)
        end
    elseif unit.kind == "s" and unit.code:match("^[a-z][a-z]$") then
        -- 完整音节：同码的所有读音（lo 同时是 lo/luo）的合法模糊变体。
        for _, syllable in ipairs(T.rev[unit.code] or {}) do
            for _, alt in ipairs(T.fuzzy[syllable] or {}) do
                if groups_enabled(alt.groups, groups) then
                    add(T.code[alt.alt], FUZZY_ALT_COST * (alt.cost > 0 and alt.cost or 1))
                end
            end
        end
    end
    table.sort(out, function(a, b)
        if a.cost ~= b.cost then return a.cost < b.cost end
        return a.code < b.code
    end)
    return out
end

local function publish(env, ctx)
    local units = env.units or {}
    local map, r = { "0" }, 0
    for _, unit in ipairs(units) do
        -- 音节中间的双拼位置对到音节开头，这样点拼音里任何一个字母都落到音节末尾（见 NovaLayout）。
        for k = 1, #unit.code do map[#map + 1] = tostring(k == #unit.code and r + #unit.raw or r) end
        r = r + #unit.raw
    end
    ctx:set_property("nova_qp_raw", concat(units, "raw"))
    ctx:set_property("nova_qp_map", table.concat(map, ","))
    local raw_cursor, focused, cursor = raw_cursor_of(ctx, units, #(env.code or ctx.input))
    ctx:set_property("nova_qp_caret", focused and (raw_cursor .. ":" .. cursor) or "")
    -- 末尾单键简拼（双拼简拼混输）：最后一个单元是单独一个声母键、紧跟在完整音节后面（tadk + l）。
    -- 这个键是什么只在这里定一次：nova_sentences 按这个标记处理（前面的词原样保留，最后一个词和猜的字
    -- 一起重新解码），不再看输入长什么样自己猜。值是当时的整串编码，输入对不上就不作数。
    local tail = ""
    local last, before = units[#units], units[#units - 1]
    if env.layout ~= "quanpin" and last and before and last.kind == "j" and #last.raw == 1
        and before.kind == "s" and sp_mixed(ctx) then
        tail = env.code or ctx.input
    end
    if (ctx:get_property("nova_qp_tail") or "") ~= tail then ctx:set_property("nova_qp_tail", tail) end
    -- 模糊音和未完成音节的补全备选只有全拼有。
    if env.layout ~= "quanpin" then
        ctx:set_property("nova_qp_pend", "")
        ctx:set_property("nova_qp_alt", "")
        ctx:set_property("nova_qp_fuzzy", "")
        return
    end
    local groups, signature = fuzzy_groups(ctx)
    local lines, merged = {}, {}
    for _, unit in ipairs(units) do
        local alts = unit_alternates(unit, groups)
        if #alts > 0 then
            local entry = merged[unit.code]
            if not entry then entry = { list = {}, seen = {} }; merged[unit.code] = entry end
            for _, alt in ipairs(alts) do
                if not entry.seen[alt.code] then
                    entry.seen[alt.code] = true
                    entry.list[#entry.list + 1] = alt
                end
            end
        end
    end
    for code, entry in pairs(merged) do
        table.sort(entry.list, function(a, b)
            if a.cost ~= b.cost then return a.cost < b.cost end
            return a.code < b.code
        end)
        local parts = {}
        for _, alt in ipairs(entry.list) do parts[#parts + 1] = string.format("%s,%.1f", alt.code, alt.cost) end
        lines[#lines + 1] = code .. ":" .. table.concat(parts, "|")
    end
    table.sort(lines)
    local last = units[#units]
    local pending = ""
    if last and last.kind == "p" and #last.code > 0 then
        -- 码长:输入长度:原始前缀。nova_sentences 用它区分“待定”和“完整音节”，
        -- 输入长度对上才算数，避免上一次输入残留的标记。
        pending = string.format("%d:%d:%s", #last.code, #(env.code or ctx.input), last.raw)
    end
    ctx:set_property("nova_qp_alt", table.concat(lines, ";"))
    ctx:set_property("nova_qp_fuzzy", signature)
    ctx:set_property("nova_qp_pend", pending)
end

local function reset(env, ctx)
    env.units, env.code = {}, ""
    if (ctx:get_property("nova_qp_raw") or "") ~= "" then
        ctx:set_property("nova_qp_raw", "")
        ctx:set_property("nova_qp_map", "")
    end
    if (ctx:get_property("nova_qp_caret") or "") ~= "" then ctx:set_property("nova_qp_caret", "") end
    if (ctx:get_property("nova_qp_click") or "") ~= "" then ctx:set_property("nova_qp_click", "") end
    if (ctx:get_property("nova_qp_alt") or "") ~= "" then ctx:set_property("nova_qp_alt", "") end
    if (ctx:get_property("nova_qp_pend") or "") ~= "" then ctx:set_property("nova_qp_pend", "") end
    if (ctx:get_property("nova_qp_fuzzy") or "") ~= "" then ctx:set_property("nova_qp_fuzzy", "") end
    if (ctx:get_property("nova_qp_tail") or "") ~= "" then ctx:set_property("nova_qp_tail", "") end
end

-- 整段原样交给符号插件的编码：启用的符号插件（type: punct）里选了 o 引导的分类，o 加分类名（orq、ofh）。
-- 用的时候才 require：nova_phrases 经 nova_hooks 间接 require 了本模块，模块加载时互相 require 会成环。
local function is_special(ctx, raw)
    if raw:sub(1, 1) ~= "o" then return false end
    local ok, phrases = pcall(require, "nova_phrases")
    if not ok or type(phrases) ~= "table" or not phrases.is_symbol_code then return false end
    local ok2, yes = pcall(phrases.is_symbol_code, ctx, raw)
    return ok2 and yes == true
end

-- 把 units 换成新单元，按双拼的改动设 ctx.input。raw_cursor 是新的拼音光标（nil 表示末尾、没有焦点）。
local function apply(env, ctx, units, raw_cursor)
    local raw = concat(units, "raw")
    -- 搜狗、微软等双拼以 o 当零声母（oj 是 an、oh 是 ang），大牛以 o 当 zh，小鹤 oz 是 ou：
    -- o 加一个字母是当前打法的合法音节时按音节出字，不抢成单字母符号表（符号用 /j 或完整类别名）。
    local valid_o_syl = #raw == 2 and #units == 1 and units[1].kind == "s"
    if is_special(ctx, raw) and not valid_o_syl then units = { { raw = raw, code = raw, kind = "x" } } end
    if raw == "" then
        env.units, env.code = {}, ""
        tree_keys.clear_clause(ctx)
        return
    end
    local old, new = ctx.input, concat(units, "code")
    local p = 0
    while p < #old and p < #new and old:byte(p + 1) == new:byte(p + 1) do p = p + 1 end
    local q = 0
    while q < #old - p and q < #new - p and old:byte(#old - q) == new:byte(#new - q) do q = q + 1 end
    local inserted = new:sub(p + 1, #new - q)
    -- 只改了末尾单键简拼那个单元（tadklV + e → tadkle）：和不装插件时在末尾接着打一样，
    -- 前面用户调过的边界、并过的块照样有效（见 nova_tree_keys.replace_input 的 tail_only）。
    local tail_only = ctx:get_property("nova_qp_tail") == old and p >= #old - 2
    env.units, env.code = units, new
    set_raw_cursor(ctx, units, raw_cursor or 0, raw_cursor ~= nil)
    -- 先同步发布输入相关的属性，再改 ctx.input。push_input/pop_input 内部就会触发候选过滤器，
    -- update notifier 要等这一轮处理完才跑。发布晚一步，过滤器就会把待定音节当成完整音节，
    -- 或者用上一键的备选。标记里的输入长度用新编码的长度，而不是还没更新的 ctx.input。
    publish(env, ctx)
    -- 只在末尾加字母、删字母时和双拼打字一样走 push_input / pop_input，不平移固定段。
    if new:sub(1, #old) == old and #new > #old then
        ctx:push_input(new:sub(#old + 1))
    elseif old:sub(1, #new) == new and #old > #new then
        ctx:pop_input(#old - #new)
    elseif old ~= new then
        tree_keys.replace_input(ctx, p, #old - p - q, inserted, inserted:match("^%u$") ~= nil, tail_only)
    end
    if old == new then ctx:refresh_non_confirmed_composition() end
end

-- 在拼音位置 at 删去 removed 个字母、插入 text，重切改动附近的单元。
local function edit(env, ctx, at, removed, text, at_end)
    local units = env.units
    local sp = spans(units)
    -- 改动所在的单元：插入时是 at 前面那个，删除时是被删字母所在的那个。
    local j = #units
    for i, s in ipairs(sp) do
        if (removed > 0 and at < s[2]) or (removed == 0 and at <= s[2] and at > s[1]) then j = i break end
        if removed == 0 and at == 0 then j = 0 break end
    end
    -- 一次删好几个字母时（删到末尾、删一个词块），窗口要盖住最后一个被删字母所在的单元。
    local last = j
    for i, s in ipairs(sp) do
        if removed > 1 and at + removed - 1 < s[2] then last = i break end
    end
    local lo, hi
    if at_end then lo, hi = math.max(1, math.min(#units - WINDOW + 1, j - 1)), #units
    else lo, hi = math.max(1, j - 1), math.min(#units, last + 2) end
    -- 双拼简拼混输：配对会整体错位，纯简拼还要看整段，从头到尾重切。
    local slide = env.layout ~= "quanpin" and sp_mixed(ctx)
    if slide then lo, hi = 1, #units end
    local start = lo <= #units and sp[lo][1] or at
    local window = concat(units, "raw", lo, hi)
    window = window:sub(1, at - start) .. text .. window:sub(at - start + removed + 1)
    local prev = ""
    local after_abbr = lo > 1 and units[lo - 1].kind == "j"
    for i = lo - 1, 1, -1 do
        if units[i].kind == "s" then prev = units[i].syl or units[i].raw break end
        if units[i].kind ~= "d" then break end
    end
    local new = {}
    for i = 1, lo - 1 do new[#new + 1] = units[i] end
    for _, unit in ipairs(tokenize(window, prev, after_abbr, env.layout, env.fuzzy, false, lo == 1, false,
            slide, slide and env.word_lookup)) do new[#new + 1] = unit end
    for i = hi + 1, #units do new[#new + 1] = units[i] end
    -- 光标留在改动处的拼音位置，可以在音节中间。
    apply(env, ctx, new, not at_end and at + #text or nil)
end

-- 纯简拼判定用的查词：code（自然码，简拼写成声母键 + V）在主词典里有没有恰好 chars 个字、盖住整串的词。
-- 用一个独立的 script_translator 实例（和 nova_hooks 的 nova.lookup 一样），结果按编码缓存。
local LOOKUP_CACHE_MAX = 512
local function make_word_lookup(env)
    local tr, cache, size = nil, {}, 0
    return function(code, chars)
        local key = code .. "#" .. chars
        local hit = cache[key]
        if hit ~= nil then return hit end
        if tr == nil then
            local ok, t = pcall(Component.Translator, env.engine, "", "script_translator@translator")
            tr = ok and t or false
        end
        hit = false
        if tr then
            local seg = Segment(0, #code)
            seg.tags = Set { "abc" }
            local ok, translation = pcall(function() return tr:query(code, seg) end)
            if ok and translation then
                local n = 0
                for cand in translation:iter() do
                    n = n + 1
                    if cand._end == #code and cand.type ~= "sentence" and utf8.len(cand.text) == chars then
                        hit = true
                        break
                    end
                    if n >= 8 then break end
                end
            end
        end
        if size >= LOOKUP_CACHE_MAX then cache, size = {}, 0 end
        cache[key], size = hit, size + 1
        return hit
    end
end

local function init(env)
    load_table()
    env.word_lookup = make_word_lookup(env)
    local ctx = env.engine.context
    sync_algebra(ctx)
    env.units, env.code, env.passthrough = {}, "", false
    env.update = ctx.update_notifier:connect(function(c)
        env.layout = layout_of(c)
        if not env.layout or c.input == "" then
            env.passthrough = false
            reset(env, c)
            return
        end
        if env.passthrough then return end
        if c.input:match("[^%a]") or c.input:match("^%u") then
            env.passthrough = true
            reset(env, c)
            return
        end
        sync(env, c)
        publish(env, c)
    end)
end

local function fini(env)
    env.update:disconnect()
end

local function func(key, env)
    if key:release() or key:super() then return 2 end
    local ctx = env.engine.context
    env.layout = layout_of(ctx)
    if not env.layout or ctx:get_option("ascii_mode") then return 2 end
    -- 逐个字母移动、按音节跳在这里按拼音处理（键可以带 Alt/Ctrl，见 nova_hotkeys）；别的带 Alt/Ctrl 的键交给后面。
    local action, step = hotkeys.action(key, ctx)
    local move = action == "letter" or action == "syllable"
    -- 交换字母、删到末尾、删一个词块（emacs 键位这类插件绑，见 nova_tree_keys 的 edit_action）要按拼音字母改，
    -- 在这里做；退格、Delete、清空由 nova_tree_keys 补发普通的键，再走下面的拼音删法。
    local edit_act = action == "transpose" or action == "kill_line" or action == "kill_block"
    local chorded = key:alt() or key:ctrl()
    if chorded and not move and not edit_act then return 2 end
    if env.layout == "quanpin" then
        local groups = fuzzy_groups(ctx)
        env.fuzzy = next(groups) and groups or nil
    else
        env.fuzzy = nil
    end
    local code = key.keycode
    local lower = code >= 0x61 and code <= 0x7a
    local upper = code >= 0x41 and code <= 0x5a
    if ctx.input == "" then
        if key:alt() or key:ctrl() then return 2 end
        if not lower then return 2 end
        env.units, env.code, env.passthrough = {}, "", false
        edit(env, ctx, 0, 0, string.char(code), true)
        return 1
    end
    -- 编辑动作在这两种情况下不做事、也不交给后面（后面按双拼编码改，会和拼音对不上）。
    if env.passthrough then return edit_act and 1 or 2 end
    -- 选了列表里的候选、只确认了前半段时，交给 Rime。
    local seg = ctx.composition:back()
    if not seg or seg._start ~= 0 then return edit_act and 1 or 2 end
    sync(env, ctx)
    publish(env, ctx)
    local units = env.units
    local raw_length = #concat(units, "raw")
    local raw_cursor, focused = raw_cursor_of(ctx, units, #ctx.input)
    local inside = raw_cursor < raw_length
    -- 点了面板上的拼音字母：光标移到这个字母后面。
    if code == REFRESH then
        local click = tonumber(ctx:get_property("nova_qp_click") or "")
        if not click then return 2 end
        ctx:set_property("nova_qp_click", "")
        set_raw_cursor(ctx, units, math.min(math.max(0, click), raw_length), true)
        ctx:refresh_non_confirmed_composition()
        return 1
    end
    -- 用 ; 的方案（微软、搜狗的 ing）：跟在没打完的音节后面才是拼音。打开双拼简拼时，没打完的声母键是简拼单元（j）。
    local last = units[#units]
    if code == SEMICOLON and env.layout ~= "quanpin" and not inside and last and #last.raw == 1
        and (last.kind == "p" or last.kind == "j") and T.sp[env.layout] and T.sp[env.layout][last.raw .. ";"] then
        edit(env, ctx, raw_length, 0, ";", true)
        return 1
    end
    -- 带 Ctrl/Alt 的到这里只会是移动和编辑动作，不能当字母打进去（Ctrl+B 的键码就是 b）。
    if (lower or upper or code == APOSTROPHE) and not chorded then
        if code == APOSTROPHE and raw_length == 0 then return 2 end
        if inside then edit(env, ctx, raw_cursor, 0, string.char(code), false)
        else edit(env, ctx, raw_length, 0, string.char(code), true) end
        return 1
    end
    if code == BACKSPACE and not chorded then
        if inside then
            if raw_cursor > 0 then edit(env, ctx, raw_cursor - 1, 1, "", false) end
        else
            edit(env, ctx, raw_length - 1, 1, "", true)
        end
        return 1
    end
    if code == DELETE and not key:shift() and not chorded then
        if inside then edit(env, ctx, raw_cursor, 1, "", raw_cursor + 1 >= raw_length) end
        return inside and 1 or 2
    end
    -- 交换光标两侧的拼音字母，光标往后移一个；光标在末尾时交换最后两个（同 emacs 的 C-t）。
    if action == "transpose" then
        local raw = concat(units, "raw")
        local a = inside and raw_cursor - 1 or raw_length - 2
        if a >= 0 and a + 2 <= raw_length then
            edit(env, ctx, a, 2, raw:sub(a + 2, a + 2) .. raw:sub(a + 1, a + 1), not inside or a + 2 >= raw_length)
        end
        return 1
    end
    -- 删到末尾（kill_line）、删光标前/后的那个词块（kill_block），一次删掉，只重切改动处的几个单元。
    if action == "kill_line" or action == "kill_block" then
        local from, to = raw_cursor, raw_length
        if action == "kill_block" then
            -- 词块的位置是双拼编码；块边界都在单元边界上，换成拼音位置。
            local _, _, code_pos = raw_cursor_of(ctx, units, #ctx.input)
            local function raw_at(c)
                local r = 0
                for _, s in ipairs(spans(units)) do
                    if s[4] <= c then r = s[2] end
                end
                return r
            end
            from, to = nil, nil
            for line in (ctx:get_property("nova_tree") or ""):gmatch("[^\n]+") do
                local a, b = line:match("^[^\t]*\t(%d+)\t(%d+)")
                a, b = tonumber(a), tonumber(b)
                if a and step < 0 and a < code_pos and code_pos <= b then from, to = raw_at(a), raw_cursor end
                if a and step > 0 and a <= code_pos and code_pos < b then from, to = raw_cursor, raw_at(b) end
            end
            if not from then return 1 end
        end
        if from >= to then return 1 end
        if from == 0 and to >= raw_length then tree_keys.clear_clause(ctx) return 1 end
        edit(env, ctx, from, to - from, "", to >= raw_length)
        return 1
    end
    -- 逐个字母移动、按音节跳，规则和 nova_tree_keys 一样：没有焦点时往左从末尾算、往右不动；
    -- 往右到末尾时焦点留在最后一块，再往右取消焦点。
    if move then
        local target
        if step < 0 then
            local from = focused and raw_cursor or raw_length
            if action == "letter" then
                target = math.max(0, from - 1)
            else
                local list = raw_boundaries(units)
                target = 0
                for i = #list, 1, -1 do if list[i] < from then target = list[i] break end end
            end
            set_raw_cursor(ctx, units, target, true)
        else
            if not focused then return 1 end
            if action == "letter" then
                target = raw_cursor + 1
            else
                for _, b in ipairs(raw_boundaries(units)) do if b > raw_cursor then target = b break end end
            end
            if not target or target > raw_length or (target == raw_length and not inside) then
                set_raw_cursor(ctx, units, raw_length, false)
            else
                set_raw_cursor(ctx, units, target, true)
            end
        end
        ctx:refresh_non_confirmed_composition()
        return 1
    end
    return 2
end

-- 当前的双拼方案用不用 ; 键（nova_raw_keys 用）。
local function uses_semicolon(ctx)
    if not T then return false end
    local layout = layout_of(ctx)
    return layout ~= nil and layout ~= "quanpin" and T.sp_semicolon[layout] == true
end

-- 供 nova_hooks（Plugin API v2）查询当前打法：方案 id、"quanpin"、"table"，什么都没有时 "zrm"。见 nova_layout。
local function active_layout(ctx)
    load_table()
    return layouts.resolve(ctx).id
end

local function sp_pair_to_zrm(pair, layout)
    load_table()
    local sp = T.sp[layout or "zrm"]
    if type(sp) ~= "table" or type(pair) ~= "string" then return nil end
    if #pair == 2 then
        local syl = sp[pair]
        return syl and T.code[syl] or nil
    end
    if #pair == 0 or #pair % 2 ~= 0 then return nil end
    local parts = {}
    for i = 1, #pair, 2 do
        local syl = sp[pair:sub(i, i + 1)]
        local z = syl and T.code[syl]
        if not z then return nil end
        parts[#parts + 1] = z
    end
    return table.concat(parts)
end

local function sp_initial_to_zrm(ch, layout)
    load_table()
    local ini = T.sp_initial[layout or "zrm"]
    if type(ini) ~= "table" or type(ch) ~= "string" or #ch ~= 1 then return nil end
    local ikey = ini[ch]
    return ikey and (ikey .. WILDCARD) or nil
end

local function sp_keys_copy(layout)
    load_table()
    local sp = T.sp[layout or "zrm"]
    if type(sp) ~= "table" then return {} end
    local out = {}
    for pair, syl in pairs(sp) do
        local z = T.code[syl]
        if z then out[pair] = z end
    end
    return out
end

local function pinyin_to_zrm(py)
    load_table()
    if type(py) ~= "string" or py == "" then return nil end
    local parts = {}
    for syl in py:gmatch("%S+") do
        local z = T.code[SYLL_ALIAS[syl] or syl]
        if not z then return nil end
        parts[#parts + 1] = z
    end
    return #parts > 0 and table.concat(parts) or nil
end

local function fuzzy_alts_for_tokens(ctx, tokens)
    local groups, signature = fuzzy_groups(ctx)
    if not next(groups) or not tokens or #tokens == 0 then return "", signature end
    load_table()
    local lines, seen_code = {}, {}
    for _, tok in ipairs(tokens) do
        -- 只对不含辅助码的 2 字节标准自然码音节展开模糊变体，避免破坏形码筛字。
        if type(tok) == "string" and #tok == 2 and tok:match("^[a-z][a-z]$") and not seen_code[tok] then
            seen_code[tok] = true
            local alts = unit_alternates({ kind = "s", code = tok }, groups)
            if #alts > 0 then
                local parts = {}
                for _, alt in ipairs(alts) do
                    parts[#parts + 1] = string.format("%s,%.1f", alt.code, alt.cost)
                end
                lines[#lines + 1] = tok .. ":" .. table.concat(parts, "|")
            end
        end
    end
    table.sort(lines)
    return table.concat(lines, ";"), signature
end

-- 全拼切分歧义（如 xian -> xi+an「西安」、qie -> qi+e「企鹅」、fangan -> fang+an「方案」/fan+gan「反感」）：
-- 返回与当前编码不同的所有合法两音节切分对应的 4 字节自然码。
local function alt_splits(raw, cur_code)
    if type(raw) ~= "string" or #raw < 3 or #raw > 12 or not raw:match("^%l+$") then return nil end
    load_table()
    local out, seen = nil, {}
    for k = 1, #raw - 1 do
        local s1 = SYLL_ALIAS[raw:sub(1, k)] or raw:sub(1, k)
        local s2 = SYLL_ALIAS[raw:sub(k + 1)] or raw:sub(k + 1)
        local c1, c2 = T.code[s1], T.code[s2]
        if c1 and c2 then
            local code = c1 .. c2
            if code ~= cur_code and not seen[code] then
                seen[code] = true
                out = out or {}
                out[#out + 1] = code
            end
        end
    end
    return out
end

-- 对一段 1–4 音节的全拼单元生成所有「单处局部重切」变体（某 1 音节 1->2，或相邻 2 音节 2->2），
-- 覆盖 xianshi->西安市(2->3)、xinxianquan->信息安全(3->4)、gongjingai->宫颈癌(3->3)、danganguan->档案馆(3->3) 等。
local function alt_splits_for_span(raw_pieces, codes)
    if not raw_pieces or not codes or #raw_pieces ~= #codes or #codes == 0 or #codes > 4 then return nil end
    local out, seen = nil, {}
    local function push(code)
        if not seen[code] then
            seen[code] = true
            out = out or {}
            out[#out + 1] = code
        end
    end
    local function build(i, j, repl)
        local parts = {}
        for k = 1, i - 1 do parts[#parts + 1] = codes[k] end
        parts[#parts + 1] = repl
        for k = j + 1, #codes do parts[#parts + 1] = codes[k] end
        return table.concat(parts)
    end
    for i = 1, #codes do
        local sp1 = alt_splits(raw_pieces[i], codes[i])
        if sp1 then
            for _, alt in ipairs(sp1) do push(build(i, i, alt)) end
        end
        if i < #codes then
            local sp2 = alt_splits(raw_pieces[i] .. raw_pieces[i + 1], codes[i] .. codes[i + 1])
            if sp2 then
                for _, alt in ipairs(sp2) do push(build(i, i + 1, alt)) end
            end
        end
    end
    return out
end

-- _tokenize / _alternates 只给离线测试用；_load 还给 nova_english 查音节表。
return { init = init, func = func, fini = fini, _tokenize = tokenize, _load = load_table,
         _alternates = unit_alternates, _groups = fuzzy_groups, uses_semicolon = uses_semicolon,
         active_layout = active_layout, sp_pair_to_zrm = sp_pair_to_zrm,
         sp_initial_to_zrm = sp_initial_to_zrm, sp_keys_copy = sp_keys_copy,
         pinyin_to_zrm = pinyin_to_zrm, fuzzy_alts_for_tokens = fuzzy_alts_for_tokens,
         alt_splits = alt_splits, alt_splits_for_span = alt_splits_for_span }
