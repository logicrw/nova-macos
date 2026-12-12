-- nova_learned -- 学到的词：用户明确选过的词（2 到 6 个音节，学哪些见 nova_learn_policy）。
-- 不进 librime 的用户词库（schema 里关掉了），由 nova_sentences 在查一段编码的词时并进去，排第几位注入时现算，
-- 见它的 learned_order：
--   原首选（翻译器对这段编码给出的第一个同样长度的词）是常用词时它排第 1 位，学到的词从第 2 位起；
--   不是常用词时学到的词排第 1 位，「被退回」的排在原首选后面。同一段编码有几个时，最近手动选的在前。
-- 用户目录下的 nova_learned.txt，每行：
--   编码<Tab>文字<Tab>时间<Tab>被退回<Tab>次数
-- 次数是手动选它上屏的次数（1.0.6 之前的行没有这一列，按 1 算），nova_sentences 拿它和词频比谁排第 1。
-- 编码是不带辅助码的双拼，音节连写（lqrs），和 nova_bounds.txt 一样。时间是最近一次手动选它并上屏的时刻（os.time()，秒），
-- 只用来排同一段编码下几个词的先后，不过期；迁过来的旧词是 0。被退回是 0 或 1：学到的词排第 1 位时，用户把它换成
-- 别的词再上屏就标成 1（reject），再被手动选中（put）时清掉。空格上屏不改这里的任何东西。
-- 条目按最近一次手动选的先后排在文件里，最早的在前；超过上限丢最早的。
-- Shift+Delete 删词时删掉（remove）。上屏后紧跟退格时，这次上屏的改动整个撤销，见 nova_undo。
-- 第一次运行（文件还不存在）时从 nova_picked.txt 迁过来，见 migrate。
-- 文件读写用 nova_store：隔几秒重读，先写临时文件再改名。查询（lookup、has 等）只看内存里的索引，
-- 不读文件；要看别的会话写的，先调 refresh（nova_sentences 每次出候选调一次）。
local store = require("nova_store")
local undo = require("nova_undo")
local M = {}

local FILE = "nova_learned.txt"
local CHECK_SECONDS = 3
local MAX_ENTRIES = 5000   -- 超过时丢掉最早选的
local MIN_SYLLABLES = 2    -- 单字不学，交给 GPT-2
local MAX_SYLLABLES = 6    -- 和 nova_sentences 查词的最长词一致

local by_code = {}     -- 编码 → 这段编码学到的词（没被退回的在前，各自最近选的在前）
local active_set = {}  -- `编码<Tab>文字` → 没被退回
local all_set = {}     -- `编码<Tab>文字` → 有这一条
local text_set = {}    -- 文字 → 有这一条（哪个编码都算）
local count = 0
local generation = 0   -- 每重建一次索引加一，nova_sentences 据此清掉缓存

local function key_of(code, text)
    return code .. "\t" .. text
end

local function valid(code, text)
    return type(code) == "string" and type(text) == "string" and code:match("^%l+$") ~= nil and #code % 2 == 0
        and #code >= MIN_SYLLABLES * 2 and #code <= MAX_SYLLABLES * 2
        and not text:find("[\0-\31\127]") and utf8.len(text) == #code / 2
end

-- file.entries 按最近一次手动选的先后，每选一次移到末尾。
local file = store.new({
    name = FILE,
    check_seconds = CHECK_SECONDS,
    max_entries = MAX_ENTRIES,
    parse = function(line)
        local code, text, time, rejected, picks = line:match("^([^\t]+)\t([^\t]+)\t(%d+)\t([01])\t?(%d*)$")
        if code and valid(code, text) then
            return { code = code, text = text, time = tonumber(time), rejected = rejected == "1",
                     picks = math.max(tonumber(picks) or 1, 1), key = key_of(code, text) }
        end
    end,
    -- 第 5 列是手动选过的次数，只选过 1 次的不写（和旧版文件一样，降级回旧版也读得懂）。
    format = function(entry)
        local fields = { entry.code, entry.text, tostring(entry.time), entry.rejected and "1" or "0" }
        if (entry.picks or 1) > 1 then fields[5] = tostring(entry.picks) end
        return table.concat(fields, "\t")
    end,
    -- 同一个编码和文字只留最后一行。
    key = function(entry) return entry.key end,
    keep = "last",
})

local function reindex()
    by_code, active_set, all_set, text_set, count = {}, {}, {}, {}, 0
    for i, entry in ipairs(file.entries) do
        local list = by_code[entry.code]
        if not list then list = {}; by_code[entry.code] = list end
        list[#list + 1] = { text = entry.text, time = entry.time, rejected = entry.rejected, picks = entry.picks or 1,
                            order = i }
        all_set[entry.key] = true
        if not entry.rejected then active_set[entry.key] = true end
        text_set[entry.text] = true
        count = count + 1
    end
    for _, list in pairs(by_code) do
        table.sort(list, function(a, b)
            if a.rejected ~= b.rejected then return not a.rejected end
            if a.time ~= b.time then return a.time > b.time end
            return a.order > b.order
        end)
    end
    generation = generation + 1
end

local function load(force)
    if file:load(force) then reindex() end
end

-- 写不成也重建索引：内存里的改动照样查得到，下一次写成功时一起写出去，见 nova_store 的 save。
local function save()
    file:save()
    reindex()
end

local function find(code, text)
    local key = key_of(code, text)
    for i, entry in ipairs(file.entries) do
        if entry.key == key then return i end
    end
    return nil
end

-- 隔几秒看一次文件，别的会话写了就重读。
function M.refresh()
    load(false)
end

function M.has_any()
    return count > 0
end

-- 这段编码学到的词 { { text, rejected, picks }, ... }：没被退回的在前，各自最近选的在前。没有时是 nil。不要改它。
function M.lookup(code)
    return by_code[code]
end

-- 有这一条（被退回的也算）。
function M.has(code, text)
    return all_set[key_of(code, text)] == true
end

-- 有这一条、没被退回（nova_sentences 的 w 标记：nova_lm_filter 不改它）。
function M.active(code, text)
    return active_set[key_of(code, text)] == true
end

-- 哪个编码下学过这个文字（nova_sentences 不对它做二次切分）。
function M.has_text(text)
    return text_set[text] == true
end

function M.generation()
    return generation
end

-- 用户手动选了这个词并上屏：记下（或刷新）时间、清掉被退回、次数加一，移到末尾。
function M.put(code, text)
    if not valid(code, text) then return end
    load(true)
    undo.touch(FILE, file, reindex)
    local entries = file.entries
    local old = find(code, text)
    local picks = 1
    if old then
        picks = (entries[old].picks or 1) + 1
        table.remove(entries, old)
    end
    entries[#entries + 1] = { code = code, text = text, time = os.time(), rejected = false, picks = picks,
                              key = key_of(code, text) }
    save()
end

-- 用户把它换成了别的词再上屏：标成被退回（位置和时间不变）。没有这一条、或已经是被退回时不写文件。
function M.reject(code, text)
    if not valid(code, text) then return false end
    load(true)
    local i = find(code, text)
    if not i or file.entries[i].rejected then return false end
    undo.touch(FILE, file, reindex)
    local entry = file.entries[i]
    file.entries[i] = { code = entry.code, text = entry.text, time = entry.time, rejected = true, picks = entry.picks,
                        key = entry.key }
    save()
    return true
end

-- 删掉这一条（Shift+Delete 删词），删到了返回 true；没有时不写文件。
function M.remove(code, text)
    if not valid(code, text) then return false end
    load(true)
    local i = find(code, text)
    if not i then return false end
    undo.touch(FILE, file, reindex)
    table.remove(file.entries, i)
    save()
    return true
end

-- 还没迁过：nova_learned.txt 和它的 .bak 都不在（.bak 在是别的会话正写到一半，见 nova_store）。
function M.pending_migration()
    local dir = rime_api.get_user_data_dir() .. "/"
    for _, name in ipairs({ FILE, FILE .. ".bak" }) do
        local f = io.open(dir .. name, "r")
        if f then
            f:close()
            return false
        end
    end
    return true
end

-- 老用户迁移：第一次运行（nova_learned.txt 和它的 .bak 都不在）时，把 nova_picked.txt 里的词迁进来。
-- nova_picked 只记了文字（按记的先后，最早的在前），编码由 code_of(文字) 推，推不出（返回 nil）的不迁。
-- 迁过来的时间都是 0、没被退回，先后照 nova_picked 里的。只读 nova_picked.txt，不改它；
-- 迁完写出 nova_learned.txt（没有可迁的也写一个空文件），之后不再迁。
-- 返回迁了几个、没迁的几个；文件已经在时什么也不做，返回 nil。
function M.migrate(code_of)
    if not M.pending_migration() then return nil end
    local dir = rime_api.get_user_data_dir() .. "/"
    local words = {}
    local f = io.open(dir .. "nova_picked.txt", "r")
    if f then
        for line in f:read("a"):gmatch("[^\r\n]+") do words[#words + 1] = line end
        f:close()
    end
    load(true)
    local entries, moved, skipped = file.entries, 0, 0
    for _, text in ipairs(words) do
        local code = utf8.len(text) and code_of(text)
        if code and valid(code, text) then
            local old = find(code, text)
            if old then table.remove(entries, old) end
            entries[#entries + 1] = { code = code, text = text, time = 0, rejected = false, key = key_of(code, text) }
            moved = moved + 1
        else
            skipped = skipped + 1
        end
    end
    save()
    return moved, skipped
end

return M
