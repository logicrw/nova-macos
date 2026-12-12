-- nova_picked -- 用户改过、以前由 nova_tree_keys 写进用户词库的词（nova-macos#19），每行一个词，在用户目录下的 nova_picked.txt。
-- 学到的词从阶段 4a 起记在 nova_learned（带编码），用户词库关掉了，学词、删词、w 标记都不再读写这个文件；
-- 只在第一次用上 nova_learned 时由它的 migrate 读一次（不改它），把这里的词迁过去。文件留着不删，便于回退。
-- 这个模块没有调用方了，留着给回退和测试用。
-- 文件读写用 nova_store：隔几秒重读，先写临时文件再改名。
local store = require("nova_store")
local M = {}

local FILE = "nova_picked.txt"
local CHECK_SECONDS = 3
local MAX_ENTRIES = 5000  -- 超过时丢掉最早记的

local set = {}  -- file.entries 里的词

local function valid(text)
    local count = utf8.len(text)
    return count and count >= 2 and not text:find("[\0-\31\127]")
end

-- file.entries 是词，按记的先后，每记一次移到末尾。
local file = store.new({
    name = FILE,
    check_seconds = CHECK_SECONDS,
    max_entries = MAX_ENTRIES,
    parse = function(line)
        if valid(line) then return line end
    end,
    format = function(word) return word end,
    -- 同一个词只留第一行。
    key = function(word) return word end,
    keep = "first",
})

local function reset_set()
    set = {}
    for _, word in ipairs(file.entries) do set[word] = true end
end

local function load(force)
    if file:load(force) then reset_set() end
end

-- 超过上限时 nova_store 丢掉了最早的词，set 跟着重建；写不成也一样。
local function save()
    file:save()
    reset_set()
end

local function drop(text)
    local list = file.entries
    for i, word in ipairs(list) do
        if word == text then
            table.remove(list, i)
            return true
        end
    end
    return false
end

-- 记一个词，移到末尾。
function M.put(text)
    if not valid(text) then return end
    load(true)
    drop(text)
    local list = file.entries
    list[#list + 1] = text
    set[text] = true
    save()
end

function M.has(text)
    load(false)
    return set[text] == true
end

-- 删掉这个词；没有就什么也不做。
function M.remove(text)
    load(true)
    if drop(text) then
        set[text] = nil
        save()
    end
end

return M
