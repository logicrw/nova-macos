-- nova_bounds -- 学到的词块边界。
-- 用户用 [ ] 伸缩过一个词块再上屏，边界两侧的两块记进用户目录下的 nova_bounds.txt，每行：
--   左编码<Tab>左文字<Tab>右编码<Tab>右文字
-- 编码是不带辅助码的双拼，音节连写（he、ugwz）。下次打到同一串编码、两头又正好落在解码器的
-- 词边界上时，nova_sentences 直接按这条切，见它的 apply_bounds。用户把学到的切法改掉再上屏，
-- 这条被删掉，见 nova_learn_policy 的 learn_bounds。Shift+Delete 删词时，左块或右块是被删的词的条目
-- 也一起删掉，见 drop_block。
-- 同一个会话里 nova_sentences 和 nova_tree_keys 共用这张表；别的会话写的，隔几秒重读文件拿到。
-- 文件读写用 nova_store：隔几秒重读，先写临时文件再改名。
-- 改条目之前先记账（nova_undo）：上屏后紧跟退格时，这次上屏学到的边界撤销。
local store = require("nova_store")
local undo = require("nova_undo")
local M = {}

local FILE = "nova_bounds.txt"
local CHECK_SECONDS = 3
local MAX_ENTRIES = 2000   -- 超过时丢掉最早学的
local MAX_SYLLABLES = 6    -- 一块最多几个音节，和 nova_sentences 查词的最长词一致
-- 两块加起来至少几个音节。两个单字之间的边界不学：切法只有这一种，要改的是字，那归用户词库。
local MIN_SYLLABLES = 3

local index = {}    -- 左编码的第一个音节 → 这些条目，长的在前

local function key_of(left, right)
    return left .. "\t" .. right
end

local function valid_block(code, text)
    return code:match("^%l+$") and #code % 2 == 0 and #code <= MAX_SYLLABLES * 2
        and not text:find("[\0-\31\127]") and utf8.len(text) == #code / 2
end

local function valid(left, ltext, right, rtext)
    return valid_block(left, ltext) and valid_block(right, rtext) and #left + #right >= MIN_SYLLABLES * 2
end

-- file.entries 按学到的先后。
local file = store.new({
    name = FILE,
    check_seconds = CHECK_SECONDS,
    max_entries = MAX_ENTRIES,
    parse = function(line)
        local left, ltext, right, rtext = line:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)$")
        if left and valid(left, ltext, right, rtext) then
            return { left = left, ltext = ltext, right = right, rtext = rtext, key = key_of(left, right) }
        end
    end,
    format = function(entry)
        return table.concat({ entry.left, entry.ltext, entry.right, entry.rtext }, "\t")
    end,
    -- 同一串编码只留最后一条。
    key = function(entry) return entry.key end,
    keep = "last",
})

local function rebuild()
    index = {}
    for _, entry in ipairs(file.entries) do
        local first = entry.left:sub(1, 2)
        index[first] = index[first] or {}
        table.insert(index[first], entry)
    end
    for _, list in pairs(index) do
        table.sort(list, function(a, b) return #a.left + #a.right > #b.left + #b.right end)
    end
end

local function load(force)
    if file:load(force) then rebuild() end
end

-- 写不成时不重建索引：内存里的改动这次查不到，见 nova_store 的 save。
local function save()
    if file:save() then rebuild() end
end

-- 左编码第一个音节是 pair 的条目，长的在前。
function M.starting_with(pair)
    load(false)
    return index[pair]
end

function M.put(left, ltext, right, rtext)
    if not valid(left, ltext, right, rtext) then return end
    load(true)
    local key = key_of(left, right)
    local entries = file.entries
    for i, entry in ipairs(entries) do
        if entry.key == key then
            if entry.ltext == ltext and entry.rtext == rtext then return end
            undo.touch(FILE, file, rebuild)
            table.remove(entries, i)
            break
        end
    end
    undo.touch(FILE, file, rebuild)
    entries[#entries + 1] = { left = left, ltext = ltext, right = right, rtext = rtext, key = key }
    save()
end

function M.drop(key)
    load(true)
    local entries = file.entries
    for i, entry in ipairs(entries) do
        if entry.key == key then
            undo.touch(FILE, file, rebuild)
            table.remove(entries, i)
            save()
            return
        end
    end
end

-- 删掉左块或右块正好是这串编码 + 文字的条目（删词用），返回删了几条；一条都没有时不写文件。
function M.drop_block(code, text)
    load(true)
    local entries, count = file.entries, 0
    for i = #entries, 1, -1 do
        local entry = entries[i]
        if (entry.left == code and entry.ltext == text) or (entry.right == code and entry.rtext == text) then
            undo.touch(FILE, file, rebuild)
            table.remove(entries, i)
            count = count + 1
        end
    end
    if count > 0 then save() end
    return count
end

M.key_of = key_of

return M
