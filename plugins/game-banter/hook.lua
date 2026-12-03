-- game-banter -- 游戏快捷对线与团战信号插件（Plugin API v2）。

local HOTKEY_CODE = {
    f7 = 0xffc4,
    f8 = 0xffc5,
    f9 = 0xffc6,
}

local TRIGGER_MODES = {
    odx = nil,         -- 跟随插件设置的默认语录风格
    omr = "witty",     -- 指定高情商对线回怼
    otz = "team",      -- 指定团战战术信号
    okk = "encourage", -- 指定夸夸队友心态局
}

local pools = nil
local all_set = nil
local last_idx = {}

local function ensure_pools()
    if pools then return end
    pools = { witty = {}, team = {}, encourage = {} }
    all_set = {}
    local raw = nova.read_file("lines.tsv") or ""
    for line in raw:gsub("\r", ""):gmatch("[^\n]+") do
        if line ~= "" and line:sub(1, 1) ~= "#" then
            local cat, text = line:match("^([^\t]+)\t(.+)$")
            if cat and text and text ~= "" then
                if not pools[cat] then pools[cat] = {} end
                local bucket = pools[cat]
                bucket[#bucket + 1] = text
                all_set[text] = true
            end
        end
    end
end

local function pick_random(cat)
    ensure_pools()
    local list = pools[cat] or pools.witty or {}
    local n = #list
    if n == 0 then return nil end
    if n == 1 then return list[1] end
    local idx = nova.random(1, n)
    if idx == last_idx[cat] then
        idx = (idx % n) + 1
    end
    last_idx[cat] = idx
    return list[idx]
end

local function build_candidates(cat, limit)
    ensure_pools()
    local list = pools[cat] or pools.witty or {}
    local n = #list
    if n == 0 then return nil end

    local scored = {}
    local use_fav = nova.get_setting("remember_fav", true)
    for i = 1, n do
        local text = list[i]
        local cnt = use_fav and tonumber(nova.storage.get("c:" .. text) or "0") or 0
        scored[i] = { text = text, cnt = cnt, rnd = nova.random(1, 10000) }
    end
    table.sort(scored, function(a, b)
        if a.cnt ~= b.cnt then return a.cnt > b.cnt end
        return a.rnd < b.rnd
    end)

    local out = {}
    local max_n = math.min(limit or 6, #scored)
    for i = 1, max_n do
        local item = scored[i]
        out[i] = {
            text = item.text,
            comment = item.cnt > 0 and ("常用×" .. item.cnt) or "",
            type = "nova_phrase",
            quality = 1000 - i,
        }
    end
    return out
end

return {
    on_key = function(key, ctx)
        local hk = nova.get_setting("hotkey", "f8")
        local target = HOTKEY_CODE[hk]
        if not target or key.keycode ~= target then return nil end
        if (key.release and key:release()) or (key.ctrl and key:ctrl())
            or (key.alt and key:alt()) or (key.shift and key:shift()) then
            return nil
        end
        local mode = nova.get_setting("mode", "witty")
        local text = pick_random(mode)
        if not text then return nil end
        if ctx and ctx.input and ctx.input ~= "" and ctx.clear then
            ctx:clear()
        end
        if nova.commit_text(text) then
            if nova.get_setting("remember_fav", true) then
                local cur = tonumber(nova.storage.get("c:" .. text) or "0") or 0
                nova.storage.set("c:" .. text, tostring(cur + 1))
            end
            return true
        end
        return nil
    end,

    on_translate = function(input)
        local forced = TRIGGER_MODES[input]
        if forced == nil and input ~= "odx" then return nil end
        local mode = forced or nova.get_setting("mode", "witty")
        return build_candidates(mode, 6)
    end,

    on_commit = function(text)
        if not nova.get_setting("remember_fav", true) then return end
        ensure_pools()
        if all_set and all_set[text] then
            local cur = tonumber(nova.storage.get("c:" .. text) or "0") or 0
            nova.storage.set("c:" .. text, tostring(cur + 1))
        end
    end,
}
