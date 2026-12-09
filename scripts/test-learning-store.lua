-- Run from the repo root: lua scripts/test-learning-store.lua (Lua 5.3+).
-- 学习存储的文件读写：nova_bounds、nova_words、nova_picked、nova_pairs 四个模块对外看得到的行为。
-- 只走各模块的公开函数，钉住现状：写出的字节、读入时跳过非法行和去重的规则、超过上限丢最早的、
-- 隔几秒重读别的会话写的文件、Windows 上目标文件已存在时改名盖不掉也要写得进去，以及文件怎么都盖不掉时的样子。
-- 钉的是现状，不是期望：哪条要改，先改这里再改代码。
-- rime_api 是桩，用户目录是临时目录；os.time 换成假时钟，不真的等几秒；「重启」是把模块从 package.loaded 拿掉重新 require。
package.path = "nova-schema/lua/?.lua;" .. package.path
local dir = os.tmpname()
os.remove(dir)
assert(os.execute("mkdir -p '" .. dir .. "'"))
rime_api = { get_user_data_dir = function() return dir end }

local clock = 1000000
os.time = function() return clock end
local function tick(seconds) clock = clock + seconds end

local B, W, P, R = "nova_bounds.txt", "nova_words.txt", "nova_picked.txt", "nova_pairs.txt"

local function read(name)
    local f = io.open(dir .. "/" .. name, "rb")
    if not f then return nil end
    local data = f:read("a")
    f:close()
    return data
end

local function write(name, data)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    f:write(data)
    f:close()
end

local function remove(name) os.remove(dir .. "/" .. name) end

local function lines(list) return table.concat(list, "\n") .. "\n" end

-- 重启输入法：所有 nova_ 模块重新加载，内存里的状态全丢，只剩文件。
local function restart()
    for name in pairs(package.loaded) do
        if name:match("^nova_") then package.loaded[name] = nil end
    end
    return require("nova_bounds"), require("nova_words"), require("nova_picked"), require("nova_pairs")
end

-- Windows 的 C 运行库：目标文件已存在时 rename 失败。
local real_rename = os.rename
local function windows_rename(from, to)
    local f = io.open(to, "rb")
    if f then
        f:close()
        return nil, to .. ": File exists", 17
    end
    return real_rename(from, to)
end

-- 文件盖不掉也挪不走（没有权限、被别的程序占着）：只有临时文件改名到一个还不存在的名字才成。
local function locked_rename(from, to)
    if from:sub(-4) ~= ".tmp" then return nil, from .. ": Permission denied", 13 end
    return windows_rename(from, to)
end

local n = 0
local function check(cond, msg)
    if not cond then error(msg, 2) end
    n = n + 1
end
local function eq(got, want, msg)
    if got ~= want then
        error(string.format("%s\n  got:  %q\n  want: %q", msg, tostring(got), tostring(want)), 2)
    end
    n = n + 1
end

-- 两个汉字之间的编码：k 映射成两个小写字母（aa、ba、…、zz）。
local letters = "abcdefghijklmnopqrstuvwxyz"
local function syl(k)
    k = k % 676
    return letters:sub(k % 26 + 1, k % 26 + 1) .. letters:sub(k // 26 + 1, k // 26 + 1)
end

local function has_key(list, key)
    for _, entry in ipairs(list or {}) do
        if entry.key == key then return true end
    end
    return false
end

local function test_bounds()
    local bounds = restart()
    remove(B)

    -- key_of
    eq(bounds.key_of("he", "ugwz"), "he\tugwz", "key_of")

    -- put：每行 左编码<Tab>左文字<Tab>右编码<Tab>右文字，追加在末尾。
    bounds.put("he", "和", "ugwz", "实际")
    eq(read(B), "he\t和\tugwz\t实际\n", "bounds put format")
    bounds.put("lqrs", "刘荣", "bkdk", "报道")
    eq(read(B), "he\t和\tugwz\t实际\nlqrs\t刘荣\tbkdk\t报道\n", "bounds put appends")
    local list = bounds.starting_with("he")
    check(list and #list == 1, "starting_with he: one entry")
    local e = list[1]
    check(e.left == "he" and e.ltext == "和" and e.right == "ugwz" and e.rtext == "实际" and e.key == "he\tugwz",
        "starting_with entry fields")
    eq(bounds.starting_with("ug"), nil, "starting_with only by left code")
    eq(bounds.starting_with("zz"), nil, "starting_with none")

    -- 同一串编码、同样的字：什么也不做（不写文件，也不挪到末尾）。文件里留一行非法行，写过就会被清掉。
    write(B, lines({ "he\t和\tugwz\t实际", "BAD LINE", "lqrs\t刘荣\tbkdk\t报道" }))
    bounds.put("he", "和", "ugwz", "实际")
    eq(read(B), lines({ "he\t和\tugwz\t实际", "BAD LINE", "lqrs\t刘荣\tbkdk\t报道" }), "identical put writes nothing")
    bounds.put("ujmk", "山猫", "xx", "鞋")
    eq(read(B), lines({ "he\t和\tugwz\t实际", "lqrs\t刘荣\tbkdk\t报道", "ujmk\t山猫\txx\t鞋" }),
        "identical put did not move the entry; next save drops the bad line")
    -- 同一串编码、字不同：换掉，挪到末尾。
    bounds.put("he", "合", "ugwz", "适即")
    eq(read(B), lines({ "lqrs\t刘荣\tbkdk\t报道", "ujmk\t山猫\txx\t鞋", "he\t合\tugwz\t适即" }),
        "same codes, new text: replaced and moved to end")
    list = bounds.starting_with("he")
    check(#list == 1 and list[1].ltext == "合" and list[1].rtext == "适即", "index follows the replacement")

    -- 非法的 put：不读不写。
    remove(B)
    bounds.put("he", "和", "ug", "是")                     -- 合计 2 个音节
    bounds.put("He", "和", "ugwz", "实际")                 -- 大写
    bounds.put("hex", "和", "ugwz", "实际")                -- 奇数长度
    bounds.put("he", "和和", "ugwz", "实际")               -- 字数和音节数不符
    bounds.put("he", "和", "ugwz", "实\t")                 -- 控制字符
    bounds.put("he", "\xff", "ugwz", "实际")               -- 不是 UTF-8
    bounds.put("he", "和", "abcdefghijklmn", "一二三四五六七") -- 一块 7 个音节
    eq(read(B), nil, "invalid put writes no file")
    -- 边界上合法：一块 6 个音节，两块合计 3 个音节。
    bounds.put("abcdefghijkl", "一二三四五六", "abcdefghijkl", "七八九十百千")
    bounds.put("ab", "啊", "cdef", "从的")
    eq(read(B), lines({ "abcdefghijkl\t一二三四五六\tabcdefghijkl\t七八九十百千", "ab\t啊\tcdef\t从的" }),
        "6-syllable blocks and 3-syllable total accepted")

    -- 排序：左编码第一个音节相同的，两块合计长的在前。
    remove(B)
    bounds.put("he", "和", "ugwz", "实际")           -- 3
    bounds.put("he", "和", "ugwzab", "实际啊")       -- 4
    bounds.put("heuu", "和书", "ab", "啊")           -- 3
    bounds.put("hehe", "和和", "ugwzab", "实际啊")   -- 5
    list = bounds.starting_with("he")
    check(#list == 4, "four entries under he")
    check(list[1].key == "hehe\tugwzab" and list[2].key == "he\tugwzab", "longer first")
    check(has_key({ list[3], list[4] }, "he\tugwz") and has_key({ list[3], list[4] }, "heuu\tab"), "3-syllable entries last")

    -- drop：没有这条时不写；有时删掉。删光了留一个空文件。
    write(B, lines({ "he\t和\tugwz\t实际", "BAD" }))
    bounds.drop("zz\tyy")
    eq(read(B), lines({ "he\t和\tugwz\t实际", "BAD" }), "drop of missing key writes nothing")
    bounds.drop(bounds.key_of("he", "ugwz"))
    eq(read(B), "", "drop last entry leaves an empty file")
    eq(bounds.starting_with("he"), nil, "dropped entry gone from index at once")

    -- drop_block（删词用）：删掉左块或右块正好是这串编码 + 文字的条目，返回删了几条；没有时不写。
    -- 只看编码 + 文字：编码一样、字不一样的留着；文件里的非法行写的时候清掉。
    write(B, lines({ "he\t和\tugwz\t实际", "ugwz\t实际\tab\t啊", "ugwz\t适即\tcd\t从", "lqrs\t刘荣\tugwz\t实际", "BAD" }))
    eq(bounds.drop_block("zz", "啊"), 0, "drop_block of missing block")
    eq(read(B), lines({ "he\t和\tugwz\t实际", "ugwz\t实际\tab\t啊", "ugwz\t适即\tcd\t从", "lqrs\t刘荣\tugwz\t实际", "BAD" }),
        "drop_block of missing block writes nothing")
    eq(bounds.drop_block("ugwz", "实际"), 3, "drop_block counts left and right matches")
    eq(read(B), lines({ "ugwz\t适即\tcd\t从" }), "drop_block keeps same code with other text")
    eq(bounds.starting_with("he"), nil, "drop_block: gone from index at once")
    check(#bounds.starting_with("ug") == 1, "drop_block: others stay in index")
    eq(bounds.drop_block("cd", "从"), 1, "drop_block by right block")
    eq(read(B), "", "drop_block of last entry leaves an empty file")
    -- 和 put/drop 一样先强制重读：别的会话刚写的条目也删得到。
    write(B, lines({ "he\t和\tugwz\t实际" }))
    eq(bounds.drop_block("he", "和"), 1, "drop_block re-reads first")
    eq(read(B), "", "drop_block: other session's entry dropped")

    -- 读入：非法行跳过，CRLF 可以，同一串编码（不管字）只留最后一条、排在最后一条的位置。
    write(B, lines({
        "he\t和\tugwz\t实际",
        "",
        "he\t和\tugwz",
        "he\t和\tugwz\t实际\textra",
        "HE\t和\tugwz\t实际",
        "hex\t和\tugwz\t实际",
        "he\t和和\tugwz\t实际",
        "ab\t啊\tcd\t从",
        "abcd\t啊\x01\tef\t的",
        "ab\t啊\tcdefghijklmnop\t从一二三四五六",
        "lqrs\t刘荣\tbkdk\t报道\r",
        "he\t合\tugwz\t适即",
    }))
    tick(3)
    list = bounds.starting_with("he")
    check(list and #list == 1 and list[1].ltext == "合", "parse: last duplicate wins")
    bounds.put("ujmk", "山猫", "xx", "鞋")
    eq(read(B), lines({ "lqrs\t刘荣\tbkdk\t报道", "he\t合\tugwz\t适即", "ujmk\t山猫\txx\t鞋" }),
        "parse: bad lines dropped, CRLF read, duplicate kept at its last position")

    -- 重读：starting_with 隔 3 秒才重读文件；写（put/drop）每次都先重读。
    bounds = restart()
    write(B, lines({ "he\t和\tugwz\t实际" }))
    check(#bounds.starting_with("he") == 1, "first read")
    write(B, lines({ "he\t和\tugwz\t实际", "hehe\t和和\tugwz\t实际" }))
    tick(2)
    check(#bounds.starting_with("he") == 1, "2s: not re-read")
    tick(1)
    check(#bounds.starting_with("he") == 2, "3s: re-read")
    -- 内容没变就不重新解析：拿到的还是同一张表。
    local before = bounds.starting_with("he")
    tick(3)
    check(rawequal(bounds.starting_with("he"), before), "unchanged file: same index table")
    -- 写之前强制重读，别的会话刚写的条目留着。
    write(B, lines({ "he\t和\tugwz\t实际", "hehe\t和和\tugwz\t实际", "lqrs\t刘荣\tbkdk\t报道" }))
    bounds.put("ujmk", "山猫", "xx", "鞋")
    eq(read(B), lines({ "he\t和\tugwz\t实际", "hehe\t和和\tugwz\t实际", "lqrs\t刘荣\tbkdk\t报道", "ujmk\t山猫\txx\t鞋" }),
        "put re-reads first and keeps the other session's entry")
    -- 强制重读也算一次检查：之后 2 秒内不重读。
    write(B, lines({ "he\t和\tugwz\t实际" }))
    tick(2)
    check(#bounds.starting_with("he") == 2, "forced read resets the timer")
    tick(1)
    check(#bounds.starting_with("he") == 1, "re-read after 3s")
    -- 文件被删：读成空。
    remove(B)
    tick(3)
    eq(bounds.starting_with("he"), nil, "deleted file reads empty")
    bounds.put("ujmk", "山猫", "xx", "鞋")
    eq(read(B), "ujmk\t山猫\txx\t鞋\n", "put after delete")

    -- 上限 2000：读入时不截，写的时候丢最早的。
    bounds = restart()
    local seed = {}
    for i = 1, 2005 do
        seed[i] = syl(i - 1) .. "\t一\t" .. syl((i - 1) // 676) .. "zz\t二三"
    end
    write(B, lines(seed))
    local first_key = syl(0) .. "\t" .. syl(0) .. "zz"
    check(has_key(bounds.starting_with(syl(0)), first_key), "over-cap file fully read")
    bounds.put("zz", "中", "zzzz", "中中")
    local data = read(B)
    eq(select(2, data:gsub("\n", "")), 2000, "capped at 2000 on save")
    eq(data:sub(1, #seed[7] + 1), seed[7] .. "\n", "oldest 6 dropped")
    eq(data:sub(-#"zz\t中\tzzzz\t中中\n"), "zz\t中\tzzzz\t中中\n", "new entry last")
    check(not has_key(bounds.starting_with(syl(0)), first_key), "dropped entry gone from index")

    -- 文件盖不掉也挪不走（没有权限、被占用）：第一次建文件成功，之后的写都丢掉，不报错，临时文件删掉。
    -- 本进程里：新条目不进索引（starting_with 看不到），但留在内存里，下一次写成功时一起写出去。
    bounds = restart()
    remove(B)
    os.rename = locked_rename
    bounds.put("he", "和", "ugwz", "实际")
    eq(read(B), "he\t和\tugwz\t实际\n", "rename-fail: first save creates the file")
    bounds.put("hehe", "和和", "ugwz", "实际")
    eq(read(B), "he\t和\tugwz\t实际\n", "rename-fail: second save lost")
    eq(read(B .. ".tmp"), nil, "rename-fail: temp file removed")
    tick(3)
    list = bounds.starting_with("he")
    check(#list == 1 and list[1].key == "he\tugwz", "rename-fail: index not rebuilt")
    bounds.drop("he\tugwz")
    eq(read(B), "he\t和\tugwz\t实际\n", "rename-fail: drop lost too")
    os.rename = real_rename
    bounds.put("lqrs", "刘荣", "bkdk", "报道")
    eq(read(B), lines({ "hehe\t和和\tugwz\t实际", "lqrs\t刘荣\tbkdk\t报道" }),
        "rename-fail: unsaved changes stayed in memory and go out with the next good save")
    os.rename = locked_rename
    bounds.put("ujmk", "山猫", "xx", "鞋")
    bounds = restart()
    tick(3)
    eq(bounds.starting_with("uj"), nil, "rename-fail: lost after restart")
    os.rename = real_rename
end

local function test_words()
    local _, words = restart()
    remove(W)

    -- bump：每行 编码<Tab>文字<Tab>次数，记一次挪到末尾，返回现在的次数。
    eq(words.bump("lqrs", "刘荣"), 1, "bump first")
    eq(read(W), "lqrs\t刘荣\t1\n", "words format")
    eq(words.bump("ugwz", "实际"), 1, "bump other")
    eq(words.bump("lqrs", "刘荣"), 2, "bump again")
    eq(read(W), "ugwz\t实际\t1\nlqrs\t刘荣\t2\n", "bumped entry moved to end")
    eq(words.bump("lqrs", "六榕"), 1, "same code, other text: own entry")
    eq(read(W), "ugwz\t实际\t1\nlqrs\t刘荣\t2\nlqrs\t六榕\t1\n", "words three entries")

    -- 非法的 bump：返回 0，不读不写。
    remove(W)
    eq(words.bump("lq", "刘"), 0, "single syllable")
    eq(words.bump("LQrs", "刘荣"), 0, "uppercase")
    eq(words.bump("lqr", "刘荣"), 0, "odd length")
    eq(words.bump("lqrs", "刘"), 0, "text length mismatch")
    eq(words.bump("lqrs", "刘\t"), 0, "control char")
    eq(words.bump("abcdefghijklmn", "一二三四五六七"), 0, "7 syllables")
    eq(read(W), nil, "invalid bump writes no file")
    eq(words.bump("abcdefghijkl", "一二三四五六"), 1, "6 syllables accepted")

    -- remove：没有时不写；有时删掉。删光了留空文件。
    write(W, lines({ "lqrs\t刘荣\t2", "BAD" }))
    words.remove("ugwz", "实际")
    eq(read(W), lines({ "lqrs\t刘荣\t2", "BAD" }), "remove of missing word writes nothing")
    words.remove("lqrs", "刘荣")
    eq(read(W), "", "remove last word leaves an empty file")

    -- has（删词时看删没删到东西）：只读，不写；隔 3 秒才重读文件，写（bump/remove）每次都先重读。
    _, words = restart()
    write(W, lines({ "lqrs\t刘荣\t1", "BAD" }))
    check(words.has("lqrs", "刘荣"), "has: listed word")
    check(not words.has("lqrs", "六榕"), "has: same code, other text")
    check(not words.has("lq", "刘"), "has: invalid word")
    eq(read(W), lines({ "lqrs\t刘荣\t1", "BAD" }), "has writes nothing")
    write(W, lines({ "ugwz\t实际\t1" }))
    tick(2)
    check(words.has("lqrs", "刘荣"), "has: not re-read within 3s")
    tick(1)
    check(not words.has("lqrs", "刘荣") and words.has("ugwz", "实际"), "has: re-read after 3s")
    words.remove("ugwz", "实际")
    check(not words.has("ugwz", "实际"), "has: removed word gone at once")

    -- 读入：非法行跳过，CRLF 可以，次数按数字读（007 → 7），同一编码+文字只留最后一行、排在它的位置。
    write(W, lines({
        "lqrs\t刘荣\t3",
        "lqrs\t刘荣",
        "lqrs\t刘荣\tx",
        "lqrs\t刘荣\t-1",
        "lq\t刘\t5",
        "ugwz\t实际\t007\r",
        "lqrs\t刘荣\t5",
        "lqrs\t六榕\t1",
        "",
    }))
    eq(words.bump("ugwz", "实际"), 8, "seeded count continues")
    eq(read(W), lines({ "lqrs\t刘荣\t5", "lqrs\t六榕\t1", "ugwz\t实际\t8" }),
        "parse: bad lines dropped, last duplicate kept at its position")
    eq(words.bump("lqrs", "刘荣"), 6, "last duplicate's count")

    -- 写之前强制重读（words 没有只读的函数，不看时钟）：别的会话刚写的留着，文件被删就从 1 数起。
    remove(W)
    eq(words.bump("lqrs", "刘荣"), 1, "fresh")
    write(W, lines({ "lqrs\t刘荣\t1", "ugwz\t实际\t4" }))
    eq(words.bump("bkdk", "报道"), 1, "other word")
    eq(read(W), lines({ "lqrs\t刘荣\t1", "ugwz\t实际\t4", "bkdk\t报道\t1" }), "bump keeps the other session's entry")
    eq(words.bump("ugwz", "实际"), 5, "count written by the other session")
    remove(W)
    eq(words.bump("ugwz", "实际"), 1, "deleted file: count restarts")

    -- 上限 2000：读入时不截；记一次挪到末尾，写的时候丢最早的。
    _, words = restart()
    local seed = {}
    for i = 1, 2003 do
        seed[i] = syl(i - 1) .. syl((i - 1) // 676) .. "\t一二\t1"
    end
    write(W, lines(seed))
    eq(words.bump(syl(0) .. syl(0), "一二"), 2, "oldest entry still readable before save")
    local data = read(W)
    eq(select(2, data:gsub("\n", "")), 2000, "capped at 2000")
    eq(data:sub(1, #seed[5] + 1), seed[5] .. "\n", "entries 2..4 dropped")
    eq(data:sub(-#"aaaa\t一二\t2\n"), "aaaa\t一二\t2\n", "bumped entry survives at end")

    -- 改名失败：第一次建文件成功，之后的写都丢掉，不报错；本进程里次数照样往上数，重启后丢失。
    _, words = restart()
    remove(W)
    os.rename = locked_rename
    eq(words.bump("lqrs", "刘荣"), 1, "rename-fail: first")
    eq(read(W), "lqrs\t刘荣\t1\n", "rename-fail: first save creates the file")
    eq(words.bump("lqrs", "刘荣"), 2, "rename-fail: counted in memory")
    eq(read(W), "lqrs\t刘荣\t1\n", "rename-fail: second save lost")
    eq(read(W .. ".tmp"), nil, "rename-fail: temp file removed")
    eq(words.bump("lqrs", "刘荣"), 3, "rename-fail: file unchanged, memory kept")
    _, words = restart()
    eq(words.bump("lqrs", "刘荣"), 2, "rename-fail: lost after restart")
    os.rename = real_rename
end

local function test_picked()
    local _, _, picked = restart()
    remove(P)

    -- put：每行一个词，记一次挪到末尾。
    picked.put("刘荣")
    eq(read(P), "刘荣\n", "picked format")
    picked.put("实际")
    picked.put("刘荣")
    eq(read(P), "实际\n刘荣\n", "put moves to end")
    check(picked.has("刘荣") and picked.has("实际") and not picked.has("报道"), "has")

    -- 非法的 put：不读不写。
    _, _, picked = restart()
    remove(P)
    picked.put("的")
    picked.put("")
    picked.put("刘\t荣")
    picked.put("\xff\xfe")
    eq(read(P), nil, "invalid put writes no file")
    check(not picked.has("的"), "single char not stored")

    -- put 已经在末尾的词也重写一遍文件（非法行被清掉）。
    write(P, lines({ "实际", "的", "刘荣" }))
    picked.put("刘荣")
    eq(read(P), lines({ "实际", "刘荣" }), "put always saves")

    -- remove：没有时不写；有时删掉。删光了留空文件。
    write(P, lines({ "实际", "的", "刘荣" }))
    picked.remove("报道")
    eq(read(P), lines({ "实际", "的", "刘荣" }), "remove of missing word writes nothing")
    picked.remove("实际")
    eq(read(P), "刘荣\n", "remove")
    check(not picked.has("实际"), "removed word gone at once")
    picked.remove("刘荣")
    eq(read(P), "", "remove last word leaves an empty file")

    -- 读入：非法行跳过，CRLF 可以，不去空格，重复的只留第一次、排在第一次的位置。
    write(P, lines({ "刘荣", "实际", "刘荣\r", "的", "", "刘\t荣", "\xff\xfe", "刘荣 ", "报道" }))
    picked.put("新词")
    eq(read(P), lines({ "刘荣", "实际", "刘荣 ", "报道", "新词" }), "parse: first duplicate kept at its position")

    -- 重读：has 隔 3 秒才重读文件；写（put/remove）每次都先重读。
    _, _, picked = restart()
    remove(P)
    check(not picked.has("刘荣"), "first read: empty")
    write(P, "刘荣\n")
    tick(2)
    check(not picked.has("刘荣"), "2s: not re-read")
    tick(1)
    check(picked.has("刘荣"), "3s: re-read")
    write(P, lines({ "刘荣", "实际" }))
    picked.put("报道")
    eq(read(P), lines({ "刘荣", "实际", "报道" }), "put re-reads first and keeps the other session's word")
    write(P, "")
    tick(2)
    check(picked.has("实际"), "forced read resets the timer")
    tick(1)
    check(not picked.has("实际"), "re-read after 3s")
    write(P, "刘荣\n")
    tick(3)
    check(picked.has("刘荣"), "re-read")
    remove(P)
    tick(3)
    check(not picked.has("刘荣"), "deleted file reads empty")

    -- 上限 5000：读入时不截，写的时候丢最早的。
    _, _, picked = restart()
    local seed = {}
    for i = 1, 5002 do seed[i] = utf8.char(0x4e00 + i) .. "词" end
    write(P, lines(seed))
    check(picked.has(seed[1]), "over-cap file fully read")
    picked.put("新词")
    local data = read(P)
    eq(select(2, data:gsub("\n", "")), 5000, "capped at 5000")
    eq(data:sub(1, #seed[4] + 1), seed[4] .. "\n", "oldest 3 dropped")
    check(not picked.has(seed[1]) and not picked.has(seed[3]) and picked.has(seed[4]) and picked.has("新词"),
        "dropped words gone from has")

    -- 改名失败：第一次建文件成功，之后的写都丢掉，不报错；本进程里 has 看得到改动，重启后丢失
    -- （删掉的词回来，新记的词没了）。
    _, _, picked = restart()
    remove(P)
    os.rename = locked_rename
    picked.put("刘荣")
    eq(read(P), "刘荣\n", "rename-fail: first save creates the file")
    picked.put("实际")
    eq(read(P), "刘荣\n", "rename-fail: second save lost")
    eq(read(P .. ".tmp"), nil, "rename-fail: temp file removed")
    tick(3)
    check(picked.has("实际"), "rename-fail: new word visible in this process")
    picked.remove("刘荣")
    eq(read(P), "刘荣\n", "rename-fail: remove lost on disk")
    check(not picked.has("刘荣"), "rename-fail: removed in this process")
    _, _, picked = restart()
    check(picked.has("刘荣") and not picked.has("实际"), "rename-fail: after restart the file wins")
    os.rename = real_rename
end

local function test_pairs()
    local _, _, _, pairs_store = restart()
    remove(R)

    -- put：每行 编码<Tab>文字，记一次挪到末尾；lookup 给这串编码最新的一个。
    pairs_store.put("xyyu", "星鱼")
    eq(read(R), "xyyu\t星鱼\n", "pairs format")
    pairs_store.put("ujmk", "山猫")
    pairs_store.put("xyyu", "星鱼")
    eq(read(R), "ujmk\t山猫\nxyyu\t星鱼\n", "put moves to end")
    pairs_store.put("xyyu", "星雨")
    eq(read(R), "ujmk\t山猫\nxyyu\t星鱼\nxyyu\t星雨\n", "same code, other text: own entry")
    eq(pairs_store.lookup("xyyu"), "星雨", "lookup: newest text")
    pairs_store.put("xyyu", "星鱼")
    eq(pairs_store.lookup("xyyu"), "星鱼", "lookup follows the move")
    eq(read(R), "ujmk\t山猫\nxyyu\t星雨\nxyyu\t星鱼\n", "pairs order")
    eq(pairs_store.lookup("bkdk"), nil, "lookup none")

    -- remove（删词用）：删掉这个编码 + 文字，删到了返回 true；没有、不合法时返回 false，不写。
    -- lookup 马上换成同一编码剩下的最新一个。
    eq(pairs_store.remove("xyyu", "星云"), false, "remove of missing word")
    eq(pairs_store.remove("xyy", "星鱼"), false, "remove of invalid word")
    eq(read(R), "ujmk\t山猫\nxyyu\t星雨\nxyyu\t星鱼\n", "remove of missing word writes nothing")
    eq(pairs_store.remove("xyyu", "星鱼"), true, "remove")
    eq(read(R), "ujmk\t山猫\nxyyu\t星雨\n", "remove writes the rest")
    eq(pairs_store.lookup("xyyu"), "星雨", "lookup falls back to the older text at once")
    eq(pairs_store.remove("xyyu", "星雨"), true, "remove the other")
    eq(pairs_store.lookup("xyyu"), nil, "lookup none after removing all")
    -- 先强制重读：别的会话刚写的也删得到。
    write(R, "ujmk\t山猫\nabcd\t啊吧\n")
    eq(pairs_store.remove("abcd", "啊吧"), true, "remove re-reads first")
    eq(read(R), "ujmk\t山猫\n", "remove keeps the other session's entry")
    pairs_store.remove("ujmk", "山猫")
    eq(read(R), "", "remove last word leaves an empty file")

    -- 非法的 put：不读不写；非法编码的 lookup 返回 nil。
    _, _, _, pairs_store = restart()
    remove(R)
    pairs_store.put("xyy", "星鱼")
    pairs_store.put("xyyuu", "星鱼")
    pairs_store.put("XYyu", "星鱼")
    pairs_store.put("xVyV", "星鱼")
    pairs_store.put("xyyu", "星")
    pairs_store.put("xyyu", "星鱼了")
    pairs_store.put("xyyu", "星\t")
    eq(read(R), nil, "invalid put writes no file")
    -- 非法编码的 lookup 不读文件（不算一次检查）：紧接着的合法 lookup 照样读到新文件。
    eq(pairs_store.lookup("xyy"), nil, "lookup short code")
    eq(pairs_store.lookup("xVyV"), nil, "lookup abbreviated code")
    write(R, "xyyu\t星鱼\n")
    tick(1)
    eq(pairs_store.lookup("xyyu"), "星鱼", "invalid lookup did not start the timer")

    -- 读入：非法行跳过，CRLF 可以，同一编码+文字只留最后一行、排在它的位置。
    write(R, lines({
        "xyyu\t星鱼",
        "xyyu\t星雨",
        "xyyu",
        "xyyu\t星鱼\t1",
        "xyy\t星鱼",
        "XYyu\t星鱼",
        "xyyu\t星",
        "ujmk\t山猫\r",
        "xyyu\t星鱼",
        "",
    }))
    tick(3)
    eq(pairs_store.lookup("xyyu"), "星鱼", "parse: last duplicate is newest")
    pairs_store.put("abcd", "啊吧")
    eq(read(R), lines({ "xyyu\t星雨", "ujmk\t山猫", "xyyu\t星鱼", "abcd\t啊吧" }),
        "parse: bad lines dropped, CRLF read, duplicate kept at its last position")

    -- 重读：lookup 隔 3 秒才重读文件；put 每次都先重读。
    _, _, _, pairs_store = restart()
    remove(R)
    eq(pairs_store.lookup("xyyu"), nil, "first read: empty")
    write(R, "xyyu\t星鱼\n")
    tick(2)
    eq(pairs_store.lookup("xyyu"), nil, "2s: not re-read")
    tick(1)
    eq(pairs_store.lookup("xyyu"), "星鱼", "3s: re-read")
    write(R, "xyyu\t星鱼\nujmk\t山猫\n")
    pairs_store.put("abcd", "啊吧")
    eq(read(R), "xyyu\t星鱼\nujmk\t山猫\nabcd\t啊吧\n", "put re-reads first and keeps the other session's entry")
    write(R, "")
    tick(2)
    eq(pairs_store.lookup("ujmk"), "山猫", "forced read resets the timer")
    tick(1)
    eq(pairs_store.lookup("ujmk"), nil, "re-read after 3s")
    write(R, "ujmk\t山猫\n")
    tick(3)
    eq(pairs_store.lookup("ujmk"), "山猫", "re-read")
    remove(R)
    tick(3)
    eq(pairs_store.lookup("ujmk"), nil, "deleted file reads empty")

    -- 上限 2000：读入时不截；记一次挪到末尾，写的时候丢最早的。
    _, _, _, pairs_store = restart()
    local seed = {}
    for i = 1, 2003 do
        seed[i] = syl(i - 1) .. syl((i - 1) // 676) .. "\t" .. utf8.char(0x4e00 + i) .. "一"
    end
    write(R, lines(seed))
    local first_text = utf8.char(0x4e00 + 1) .. "一"
    eq(pairs_store.lookup("aaaa"), first_text, "over-cap file fully read")
    pairs_store.put("aaaa", first_text)
    local data = read(R)
    eq(select(2, data:gsub("\n", "")), 2000, "capped at 2000")
    eq(data:sub(1, #seed[5] + 1), seed[5] .. "\n", "entries 2..4 dropped")
    eq(data:sub(-#(seed[1] .. "\n")), seed[1] .. "\n", "re-put entry survives at end")
    eq(pairs_store.lookup(seed[2]:sub(1, 4)), nil, "dropped entry gone from lookup")

    -- 改名失败：第一次建文件成功，之后的写都丢掉，不报错；本进程里 lookup 看得到，重启后丢失。
    _, _, _, pairs_store = restart()
    remove(R)
    os.rename = locked_rename
    pairs_store.put("xyyu", "星鱼")
    eq(read(R), "xyyu\t星鱼\n", "rename-fail: first save creates the file")
    pairs_store.put("ujmk", "山猫")
    eq(read(R), "xyyu\t星鱼\n", "rename-fail: second save lost")
    eq(read(R .. ".tmp"), nil, "rename-fail: temp file removed")
    tick(3)
    eq(pairs_store.lookup("ujmk"), "山猫", "rename-fail: visible in this process")
    _, _, _, pairs_store = restart()
    eq(pairs_store.lookup("ujmk"), nil, "rename-fail: lost after restart")
    os.rename = real_rename
end

-- Windows 上改名盖不掉已有的文件：save 先把旧文件挪成 .bak 再改名，四个模块第二次起的写都要落盘。
local function test_windows_rename()
    local bounds, words, picked, pairs_store = restart()
    for _, name in ipairs({ B, W, P, R }) do remove(name) end
    os.rename = windows_rename

    bounds.put("he", "和", "ugwz", "实际")
    bounds.put("hehe", "和和", "ugwz", "实际")
    eq(read(B), lines({ "he\t和\tugwz\t实际", "hehe\t和和\tugwz\t实际" }), "windows: bounds second save lands")
    check(#bounds.starting_with("he") == 2, "windows: bounds index rebuilt")
    bounds.drop("he\tugwz")
    eq(read(B), "hehe\t和和\tugwz\t实际\n", "windows: bounds drop lands")

    eq(words.bump("lqrs", "刘荣"), 1, "windows: words first")
    eq(words.bump("lqrs", "刘荣"), 2, "windows: words second")
    eq(read(W), "lqrs\t刘荣\t2\n", "windows: words second save lands")
    words.remove("lqrs", "刘荣")
    eq(read(W), "", "windows: words remove lands")

    picked.put("刘荣")
    picked.put("实际")
    eq(read(P), "刘荣\n实际\n", "windows: picked second save lands")
    picked.remove("刘荣")
    eq(read(P), "实际\n", "windows: picked remove lands")

    pairs_store.put("xyyu", "星鱼")
    pairs_store.put("ujmk", "山猫")
    eq(read(R), "xyyu\t星鱼\nujmk\t山猫\n", "windows: pairs second save lands")

    for _, name in ipairs({ B, W, P, R }) do
        eq(read(name .. ".tmp"), nil, "windows: no temp file left: " .. name)
        eq(read(name .. ".bak"), nil, "windows: no backup left: " .. name)
    end

    bounds, words, picked, pairs_store = restart()
    tick(3)
    check(picked.has("实际") and not picked.has("刘荣"), "windows: picked survives restart")
    eq(pairs_store.lookup("ujmk"), "山猫", "windows: pairs survives restart")
    check(#bounds.starting_with("he") == 1, "windows: bounds survives restart")

    -- 旧文件挪走了、新文件却改名不过来：把旧文件挪回去，文件和原来一样，不留 .tmp 和 .bak。
    local moved = false
    os.rename = function(from, to)
        if from:sub(-4) == ".tmp" then return nil, "denied", 13 end
        moved = moved or to:sub(-4) == ".bak"
        return real_rename(from, to)
    end
    picked.put("报道")
    check(moved, "rollback: old file was moved aside first")
    eq(read(P), "实际\n", "rollback: old file restored")
    eq(read(P .. ".tmp"), nil, "rollback: temp file removed")
    eq(read(P .. ".bak"), nil, "rollback: backup moved back")

    -- 写到一半进程没了：文件不在、.bak 在。读 .bak；下一次写成功后 .bak 清掉。
    os.rename = windows_rename
    remove(P)
    write(P .. ".bak", "归档\n")
    bounds, words, picked, pairs_store = restart()
    check(picked.has("归档"), "recover: reads the backup when the file is missing")
    picked.put("按钮")
    eq(read(P), "归档\n按钮\n", "recover: next save writes the file")
    picked.put("震惊")
    eq(read(P), "归档\n按钮\n震惊\n", "recover: later saves land")
    eq(read(P .. ".bak"), nil, "recover: backup gone")
    os.rename = real_rename
end

local function main()
    test_bounds()
    test_words()
    test_picked()
    test_pairs()
    test_windows_rename()
end

local ok, err = xpcall(main, debug.traceback)
os.rename = real_rename
for _, name in ipairs({ B, W, P, R }) do
    remove(name)
    remove(name .. ".tmp")
    remove(name .. ".bak")
end
os.remove(dir)
if not ok then
    print("FAIL after " .. n .. " learning-store checks: " .. tostring(err))
    os.exit(1)
end
print("PASS " .. n .. " learning-store checks (nova_bounds, nova_words, nova_picked, nova_pairs)")
