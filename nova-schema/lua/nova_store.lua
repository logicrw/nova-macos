-- nova_store -- 用户目录下一个按行存的文本文件：读、隔几秒重读、先写临时文件再改名、超过上限丢最早的。
-- nova_bounds、nova_words、nova_picked、nova_pairs 各用它管自己的文件。这里不管一行写的是什么：
-- 一行怎么解析、怎么写回、哪些行算同一条由调用方传进来。条目在内存里按先后排，最早的在前；
-- 调用方直接改 entries（删掉、挪到末尾、追加），改完调 save。
--
-- 用法：
--   local file = require("nova_store").new({
--       name = "nova_words.txt",    -- 用户目录下的文件名
--       check_seconds = 3,          -- 不强制时，隔多少秒才再读一次文件
--       max_entries = 2000,         -- 写的时候超过就丢最早的；读入时不截
--       parse = function(line) end, -- 一行（不带换行）→ 条目；非法行返回 nil，跳过
--       format = function(entry) end, -- 条目 → 一行（不带换行）
--       key = function(entry) end,  -- 可选：key 相同的行只留一条
--       keep = "last",              -- 留哪一条："last"（默认）留最后一条、排在它的位置；"first" 留第一条
--   })
--   file:load(force)  -- 读文件。不强制时隔 check_seconds 秒才真的读；强制读也重新计时。
--                     -- 文件内容和上次读到、写出的不一样、重新解析了才返回 true，调用方据此重建自己的索引。
--   file.entries      -- 条目，最早的在前。重新解析时换成新表，不要存到别处。
--   file:save()       -- 截到 max_entries、写出，写成功返回 true。Windows 上改名盖不掉已有的文件，
--                     -- 这时先把旧文件挪成 .bak 再改名，见 save。写不成（临时文件打不开、改名失败）时
--                     -- 文件不动、不报错，entries 里的改动留在内存里，下一次写成功时一起写出去；
--                     -- 这中间文件被别的会话改了的话，下次读会重新解析，这些改动就没了。
-- 文件按文本方式读写（"r"、"w"），一行一条，每行以换行结尾，没有条目时是空文件；读的时候 \r\n 也认。
local M = {}

local File = {}
File.__index = File

function M.new(options)
    local file = setmetatable({}, File)
    file.name = options.name
    file.check_seconds = options.check_seconds
    file.max_entries = options.max_entries
    file.parse_line = options.parse
    file.format_line = options.format
    file.key = options.key
    file.keep_first = options.keep == "first"
    file.entries = {}
    file.content = nil  -- 上次读到或写出的文件内容
    file.checked = nil  -- 上次读文件的时间
    return file
end

function File:path()
    return rime_api.get_user_data_dir() .. "/" .. self.name
end

function File:parse(text)
    local key, list, keys, at = self.key, {}, {}, {}
    for line in text:gmatch("[^\r\n]+") do
        local entry = self.parse_line(line)
        if entry ~= nil then
            local k = key and key(entry)
            if k == nil then
                list[#list + 1] = entry
            elseif not (self.keep_first and at[k]) then
                list[#list + 1] = entry
                keys[#list], at[k] = k, #list
            end
        end
    end
    if not key or self.keep_first then return list end
    -- 同一个 key 只留最后一条。
    local kept = {}
    for i, entry in ipairs(list) do
        if keys[i] == nil or at[keys[i]] == i then kept[#kept + 1] = entry end
    end
    return kept
end

function File:load(force)
    local now = os.time()
    if not force and self.checked and now - self.checked < self.check_seconds then return false end
    self.checked = now
    -- 文件不在而 .bak 在：别的会话正写到一半（见 save），或者上次写到一半进程没了。读 .bak，那是完整的旧内容。
    local file = io.open(self:path(), "r") or io.open(self:path() .. ".bak", "r")
    local text = file and file:read("a") or ""
    if file then file:close() end
    if text == self.content then return false end
    self.content = text
    self.entries = self:parse(text)
    return true
end

function File:save()
    local entries = self.entries
    while #entries > self.max_entries do table.remove(entries, 1) end
    local lines = {}
    for _, entry in ipairs(entries) do lines[#lines + 1] = self.format_line(entry) end
    local text = #lines > 0 and table.concat(lines, "\n") .. "\n" or ""
    -- 先写到旁边再改名，别的会话不会读到写了一半的文件。
    local path = self:path()
    local temp = path .. ".tmp"
    local file = io.open(temp, "w")
    if not file then return false end
    file:write(text)
    file:close()
    if not os.rename(temp, path) then
        -- Windows 的 rename 不能盖掉已有的文件：先把旧文件挪成 .bak，再把新的改名过来。
        -- 第二步不成就把旧文件挪回去，文件不动。挪不走旧文件（没有权限、被占用）时也是文件不动。
        local backup = path .. ".bak"
        os.remove(backup)
        if not os.rename(path, backup) then os.remove(temp) return false end
        if not os.rename(temp, path) then
            os.rename(backup, path)
            os.remove(temp)
            return false
        end
        os.remove(backup)
    end
    self.content = text
    return true
end

return M
