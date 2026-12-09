-- nova_layout -- 输入方式（双拼方案、全拼、形码）的唯一判定，以及双拼方案表。
--
-- 以前「现在是哪种输入方式」在 nova_quanpin（layout_of、active_layout 两套，答案不完全一样）和别的文件
-- （直接看 zrm、quanpin 开关）里各判各的。现在都问这里：
--   layout.resolve(ctx) = {
--     id          现在的方案：双拼插件 id（zrm flypy mspy sogou 和市场插件）、"quanpin"、"table"；
--                 插件读不到、什么都没设时退回 "zrm"（和以前 active_layout 一样）。
--     kind        "shuangpin" | "quanpin" | "table"
--     transcoded  打的键要不要由 nova_quanpin 换成自然码（全拼、别家双拼）。自然码、形码、读不到的插件为假
--                 （和以前 layout_of 返回非 nil 一样）。
--     native      引擎里的输入就是用户打的字母（kind 是 shuangpin 且没转码）。
--   }
-- 判定顺序和以前完全一样：形码（nova_layout_type）、全拼开关、自然码开关、nova_layout 属性（插件 id，
-- nova_layout_dir 是校验过的插件文件夹）、旧的单选开关 flypy mspy sogou，最后是自然码。
--
-- 双拼方案表（所有会话共用，nova_plugins_gen 或文件夹变了就重读）：
--   layout.store.sp[方案][两个键] = 音节，sp_key[方案][音节] = 两个键，
--   sp_first[方案][键] = 以这个键开头的最常用音节的自然码首键（没打完的音节用），
--   sp_semicolon[方案] = 用不用 ; 键，
--   sp_initial[方案][键] = 这个键单打当简拼时的自然码声母键（以它开头的音节全是同一个声母；零声母不算），
--   sp_initial_key[方案][自然码声母键] = 这个方案里的声母键。
-- 读不到的方案记成 false。音节的自然码编码和词频来自 nova_quanpin 的拼音表。

local M = {}

local PLUGIN_DIR = "plugins/"
-- 旧版的单选开关（Windows 版、用户的 nova.custom.yaml 可能还在用），对到同名的插件。
local LEGACY = { "flypy", "mspy", "sogou" }
-- 能单独当简拼的声母，对应的自然码声母键。
local INITIAL_KEY = { zh = "v", ch = "i", sh = "u" }
for letter in ("bpmfdtnlgkhjqxrzcsyw"):gmatch(".") do INITIAL_KEY[letter] = letter end

local S = { sp = {}, sp_key = {}, sp_first = {}, sp_semicolon = {}, sp_gen = {}, sp_initial = {}, sp_initial_key = {} }
M.store = S

local function find_file(name)
    for _, dir in ipairs({ rime_api.get_user_data_dir(), rime_api.get_shared_data_dir() }) do
        local file = io.open(dir .. "/" .. name, "r")
        if file then file:close() return dir .. "/" .. name end
    end
end
M.find_file = find_file

-- 用户目录的 plugins/ 优先，其次是 app 自带的（共享目录）。
local function plugin_dir(id)
    if not id:match("^[a-z0-9_-]+$") then return nil end
    local path = find_file(PLUGIN_DIR .. id .. "/keys.tsv")
    return path and path:sub(1, -#"keys.tsv" - 1)
end

-- 读方案 id 的表。hint 是 app 设的 nova_layout_dir：有它就只读那里（用户目录里同 id 的插件坏了时，
-- app 用的是内置的，这里也要读内置的）。返回读到没有。
function M.load(id, gen, hint)
    local stamp = (gen or "") .. "|" .. (hint or "")
    if S.sp[id] ~= nil and S.sp_gen[id] == stamp then return S.sp[id] ~= false end
    S.sp_gen[id] = stamp
    local P = require("nova_quanpin")._load()
    local dir = hint and hint ~= "" and hint or nil
    local keys_file = dir and io.open(dir .. "keys.tsv", "r")
    if not keys_file then
        -- 没有提示，或提示的文件夹没了：按 id 找。
        dir = plugin_dir(id)
        keys_file = dir and io.open(dir .. "keys.tsv", "r")
    end
    if not keys_file then
        log.error("nova_quanpin: plugin " .. id .. " not found")
        S.sp[id] = false
        return false
    end
    local sp, sp_key, sp_first, best = {}, {}, {}, {}
    -- 声母键：以这个键开头的音节全是同一个声母（zh、b、y…，零声母不算）时，记下这个声母的自然码键。
    -- 小鹤 v 是 zh，智能ABC 的 a 是 zh；小鹤的 a 开头是零声母，不算。
    local initial_of = {}
    for line in keys_file:lines() do
        local keys, syllable = line:match("^([%l;][%l;])\t(%l+)$")
        local code = keys and P.code[syllable]
        if code then
            sp[keys] = syllable
            sp_key[syllable] = sp_key[syllable] or keys
            local k = keys:sub(1, 1)
            if not best[k] or P.uni[syllable] > P.uni[best[k]] then
                best[k] = syllable
                sp_first[k] = code:sub(1, 1)
            end
            local two = syllable:sub(1, 2)
            local initial = (two == "zh" or two == "ch" or two == "sh") and two or syllable:sub(1, 1)
            local ikey = INITIAL_KEY[initial] or ""
            if initial_of[k] == nil then initial_of[k] = ikey
            elseif initial_of[k] ~= ikey then initial_of[k] = "" end
        end
    end
    local sp_initial, sp_initial_key = {}, {}
    for k, ikey in pairs(initial_of) do
        if ikey ~= "" then
            sp_initial[k] = ikey
            if not sp_initial_key[ikey] or k == ikey then sp_initial_key[ikey] = k end
        end
    end
    keys_file:close()
    local semicolon = false
    local manifest = io.open(dir .. "manifest.yaml", "r")
    if manifest then
        for line in manifest:lines() do
            if line:match("^semicolon:%s*true%s*$") or line:match("^semicolon:%s*true%s+#") then semicolon = true end
        end
        manifest:close()
    end
    S.sp[id], S.sp_key[id], S.sp_first[id], S.sp_semicolon[id] = sp, sp_key, sp_first, semicolon
    S.sp_initial[id], S.sp_initial_key[id] = sp_initial, sp_initial_key
    return true
end

local function result(id, kind, transcoded)
    return { id = id, kind = kind, transcoded = transcoded, native = kind == "shuangpin" and not transcoded }
end

function M.resolve(ctx)
    if not ctx then return result("zrm", "shuangpin", false) end
    if ctx:get_property("nova_layout_type") == "table" then return result("table", "table", false) end
    if ctx:get_option("quanpin") then return result("quanpin", "quanpin", true) end
    local gen = ctx:get_property("nova_plugins_gen") or ""
    if ctx:get_option("zrm") then
        M.load("zrm", gen)
        return result("zrm", "shuangpin", false)
    end
    -- 以前 layout_of 在第一个对得上的插件（nova_layout 或旧开关）读不到时就不转码了，active_layout 接着往下找：
    -- 这时 id 照旧往下找，但不再转码。
    local stopped = false
    local id = ctx:get_property("nova_layout") or ""
    if id ~= "" and id ~= "zrm" and id ~= "quanpin" then
        if M.load(id, gen, ctx:get_property("nova_layout_dir")) then return result(id, "shuangpin", true) end
        stopped = true
    end
    for _, name in ipairs(LEGACY) do
        if ctx:get_option(name) then
            if M.load(name, gen) then return result(name, "shuangpin", not stopped) end
            stopped = true
        end
    end
    M.load("zrm", gen)
    return result("zrm", "shuangpin", false)
end

return M
