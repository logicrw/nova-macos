-- nova_words -- 换上的 2 字词，选过几次。
-- 阶段 4a 起「2 字换词要选满 2 次」整个去掉了，学词不再读写这个文件（nova_learn_policy 的规则 4）；
-- 文件留着不删，这个模块没有调用方了，留着给回退和测试用。下面是原来的用法。
-- 用户把一个范围原来显示的字整块换成同范围、2 个音节、不同的字（句子中间选词、↓/↑ 换词、整段换备选都算）时，
-- 这个词先在用户目录下的 nova_words.txt 记一次，每行：
--   编码<Tab>文字<Tab>次数
-- 编码是不带辅助码的双拼，音节连写（lqrs），和 nova_bounds.txt 一样。这个文件不进用户词库，解码器也不读它，
-- 所以记的这几次不影响排序。同一个词记满 2 次后写进用户词库、从这里删掉；别的路写进用户词库时也从这里删掉。
-- 什么时候记、什么时候写见 nova_learn_policy（learn_words、alternative 里的 bump_word），nova_learn 去做。
-- Shift+Delete 删词时也会删掉这里还没记满的，见 nova_learn_policy 的 delete。
-- 文件读写用 nova_store：隔几秒重读，先写临时文件再改名。
local store = require("nova_store")
local M = {}

local FILE = "nova_words.txt"
local CHECK_SECONDS = 3
local MAX_ENTRIES = 2000   -- 超过时丢掉最早记的
local MAX_SYLLABLES = 6    -- 一个词最多几个音节，和 nova_sentences 查词的最长词一致

local function key_of(code, text)
    return code .. "\t" .. text
end

local function valid(code, text)
    return code:match("^%l+$") and #code % 2 == 0 and #code >= 4 and #code <= MAX_SYLLABLES * 2
        and not text:find("[\0-\31\127]") and utf8.len(text) == #code / 2
end

-- file.entries 按记的先后，每记一次移到末尾。
local file = store.new({
    name = FILE,
    check_seconds = CHECK_SECONDS,
    max_entries = MAX_ENTRIES,
    parse = function(line)
        local code, word, count = line:match("^([^\t]+)\t([^\t]+)\t(%d+)$")
        if code and valid(code, word) then
            return { code = code, text = word, count = tonumber(count), key = key_of(code, word) }
        end
    end,
    format = function(entry)
        return table.concat({ entry.code, entry.text, entry.count }, "\t")
    end,
    -- 同一个词只留最后一行。
    key = function(entry) return entry.key end,
    keep = "last",
})

-- 记一次，这一行移到末尾，返回现在的次数。
function M.bump(code, text)
    if not valid(code, text) then return 0 end
    file:load(true)
    local key, count = key_of(code, text), 0
    local entries = file.entries
    for i, entry in ipairs(entries) do
        if entry.key == key then
            count = entry.count
            table.remove(entries, i)
            break
        end
    end
    count = count + 1
    entries[#entries + 1] = { code = code, text = text, count = count, key = key }
    file:save()
    return count
end

-- 这个词有没有记录（删词时看删没删到东西）。只读；隔几秒才重读文件，和 nova_picked 的 has 一样。
function M.has(code, text)
    file:load(false)
    local key = key_of(code, text)
    for _, entry in ipairs(file.entries) do
        if entry.key == key then return true end
    end
    return false
end

-- 删掉这个词的记录；没有就什么也不做。
function M.remove(code, text)
    file:load(true)
    local key = key_of(code, text)
    local entries = file.entries
    for i, entry in ipairs(entries) do
        if entry.key == key then
            table.remove(entries, i)
            file:save()
            return
        end
    end
end

return M
