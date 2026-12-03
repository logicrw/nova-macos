-- shuangpin-pro -- 双拼简拼、邻键/顺序纠错、缩写记忆与停顿刷新插件（Plugin API v2）。

local NEIGHBOR = {
    q = "wa", w = "qeas", e = "wrsd", r = "etdf", t = "ryfg", y = "tugh", u = "yihj", i = "uojk",
    o = "ipkl", p = "ol", a = "qwsz", s = "awedzx", d = "serfxc", f = "drtgcv", g = "ftyhvb",
    h = "gyujbn", j = "huiknm", k = "jiolm", l = "kop", z = "asx", x = "zsdc", c = "xdfv",
    v = "cfgb", b = "vghn", n = "bhjm", m = "njk",
}

local abbrevs = nil
local last_typed_raw = ""

local function ensure_abbrevs()
    if abbrevs then return end
    abbrevs = {}
    local content = nova.read_file("abbrevs.tsv") or ""
    for line in content:gsub("\r", ""):gmatch("[^\n]+") do
        if line ~= "" and line:sub(1, 1) ~= "#" then
            local k, vals = line:match("^([a-z]+)\t(.+)$")
            if k and vals then
                local list = {}
                for item in vals:gmatch("[^,]+") do
                    if item ~= "" then list[#list + 1] = item end
                end
                if #list > 0 then abbrevs[k] = list end
            end
        end
    end
end

-- 根据「自动显示新增备选」「停顿时间」和当前是否有焦点词块，决定本次是否计算新增备选。
local function should_provide_extra(ctx, info)
    if info.focused then
        return true
    end
    if not nova.get_setting("auto_show", true) then
        return false
    end
    local delay = tonumber(nova.get_setting("idle_delay", 2.0)) or 0
    if delay <= 0 then
        return true
    end
    if nova.is_idle(ctx) then
        return true
    end
    nova.request_idle(ctx, math.floor(delay * 1000 + 0.5))
    return false
end

local function collect_abbrev_alts(raw_key, out, seen)
    if not nova.get_setting("mixed_en", true) then return end
    ensure_abbrevs()
    local k = raw_key:lower()
    local mem = nova.storage.get("abbr:" .. k)
    if mem and mem ~= "" and not seen[mem] then
        seen[mem] = true
        out[#out + 1] = { text = mem }
    end
    local preset = abbrevs[k]
    if preset then
        for _, w in ipairs(preset) do
            if not seen[w] then
                seen[w] = true
                out[#out + 1] = { text = w }
            end
        end
    end
end

-- 生成含单声母简拼的双拼切分（最多 6 条，长度 2..6），例如 nh -> nVhV，nih -> nihV，vgr -> vVgVrV。
local function collect_sp_abbrev_codes(raw, layout_id, allow_mid, allow_tail)
    local n = #raw
    if n < 1 or n > 6 then return {} end
    if n == 1 then
        if not allow_tail then return {} end
        local z = nova.sp_initial(raw, layout_id)
        return z and { z } or {}
    end

    local results = {}
    local function dfs(pos, acc, used_mid, used_tail)
        if #results >= 6 then return end
        if pos > n then
            if used_mid or used_tail then
                results[#results + 1] = table.concat(acc)
            end
            return
        end
        -- 优先尝试完整双拼两键音节
        if pos + 1 <= n then
            local z2 = nova.sp_to_zrm(raw:sub(pos, pos + 1), layout_id)
            if z2 then
                acc[#acc + 1] = z2
                dfs(pos + 2, acc, used_mid, used_tail)
                acc[#acc] = nil
            end
        end
        -- 尝试单声母简拼（句末受 allow_tail 控制，句中受 allow_mid 控制）
        local is_tail = (pos == n)
        if (is_tail and allow_tail) or (not is_tail and allow_mid) then
            local z1 = nova.sp_initial(raw:sub(pos, pos), layout_id)
            if z1 then
                acc[#acc + 1] = z1
                dfs(pos + 1, acc, used_mid or (not is_tail), used_tail or is_tail)
                acc[#acc] = nil
            end
        end
    end

    dfs(1, {}, false, false)
    return results
end

-- 相邻字母颠倒（sp_transpose）与邻键误按（sp_neighbor）备选。
local function collect_typo_alts(span_raw, prefix_zrm, suffix_zrm, layout_id, b_from, b_to, out, seen)
    local n = #span_raw
    if n < 2 or n > 6 or n % 2 ~= 0 then return end
    local do_trans = nova.get_setting("sp_transpose", true)
    local do_nb = nova.get_setting("sp_neighbor", true)
    if not do_trans and not do_nb then return end

    local tried_codes = {}
    local orig_zrm = nova.sp_to_zrm(span_raw, layout_id)
    if orig_zrm then tried_codes[orig_zrm] = true end
    local budget = 14

    local function try_variant(mutated_raw)
        if budget <= 0 then return end
        local zrm = nova.sp_to_zrm(mutated_raw, layout_id)
        if not zrm or tried_codes[zrm] then return end
        tried_codes[zrm] = true
        budget = budget - 1
        local words = nova.lookup(zrm, 2)
        if #words > 0 then
            local full_code = prefix_zrm .. zrm .. suffix_zrm
            for _, w in ipairs(words) do
                if not seen[w.text] then
                    seen[w.text] = true
                    out[#out + 1] = {
                        text = w.text,
                        from = b_from,
                        to = b_to,
                        code = full_code,
                    }
                    break
                end
            end
        end
    end

    if do_trans then
        for i = 1, n - 1 do
            local a, b = span_raw:sub(i, i), span_raw:sub(i + 1, i + 1)
            if a ~= b then
                try_variant(span_raw:sub(1, i - 1) .. b .. a .. span_raw:sub(i + 2))
            end
        end
    end

    if do_nb then
        -- 从末尾音节往前优先尝试邻键替换
        for i = n, 1, -1 do
            local ch = span_raw:sub(i, i)
            local nbs = NEIGHBOR[ch] or ""
            for k = 1, #nbs do
                if budget <= 0 then break end
                local nb = nbs:sub(k, k)
                try_variant(span_raw:sub(1, i - 1) .. nb .. span_raw:sub(i + 1))
            end
            if budget <= 0 then break end
        end
    end
end

return {
    on_key = function(_, ctx)
        if ctx and ctx.input and ctx.input ~= "" then
            local info = nova.layout(ctx)
            if info.is_shuangpin and info.raw:match("^[a-z;]+$") then
                last_typed_raw = info.raw
            end
        end
        return nil
    end,

    on_translate = function(input, seg, ctx)
        local info = nova.layout(ctx)
        if not info.is_shuangpin then return nil end
        local raw = info.raw
        if #raw == 0 or #raw > 6 or not raw:match("^[a-z;]+$") then return nil end
        if not should_provide_extra(ctx, info) then return nil end

        local out, seen = {}, {}
        collect_abbrev_alts(raw, out, seen)

        if #raw == 1 and nova.get_setting("tail_abbrev", true) then
            local z = nova.sp_initial(raw, info.id)
            if z then
                for _, w in ipairs(nova.lookup(z, 4)) do
                    if not seen[w.text] then
                        seen[w.text] = true
                        out[#out + 1] = { text = w.text, quality = w.quality }
                    end
                end
            end
        end

        return #out > 0 and out or nil
    end,

    on_filter = function(cands, ctx)
        local info = nova.layout(ctx)
        if not info.is_shuangpin then return nil end
        local raw = info.raw
        if #raw == 0 or not raw:match("^[a-z;]+$") then return nil end
        last_typed_raw = raw

        if not should_provide_extra(ctx, info) then
            return nil
        end

        local blocks = nova.tree.blocks(ctx)
        local allow_mid = nova.get_setting("sp_abbrev", true)
        local allow_tail = nova.get_setting("tail_abbrev", true)

        -- 单字母句末声母（此时 nova_tree 为 "\n"，候选走普通列表）
        if #blocks == 0 then
            if #raw == 1 and allow_tail then
                local z = nova.sp_initial(raw, info.id)
                if z then
                    local words = nova.lookup(z, 5)
                    if #words > 0 then
                        local merged, seen = {}, {}
                        for _, w in ipairs(words) do
                            seen[w.text] = true
                            merged[#merged + 1] = { text = w.text, start = 0, _end = #info.input }
                        end
                        for _, c in ipairs(cands) do
                            if c.text and c.text ~= raw and not seen[c.text] then
                                merged[#merged + 1] = c
                            end
                        end
                        if ctx.set_property then ctx:set_property("nova_tree", "") end
                        return merged
                    end
                end
            end
            return nil
        end

        -- 定位目标词块：有焦点时取焦点块，否则取最后一块
        local target = blocks[#blocks]
        for _, b in ipairs(blocks) do
            if b.focused then target = b; break end
        end
        if not target or target.pinned then return nil end

        local alts, seen = {}, { [target.text] = true }
        for _, a in ipairs(target.alts or {}) do
            if a.text and a.text ~= "" then seen[a.text] = true end
        end

        -- 1. 缩写及缩写记忆（覆盖整串或目标词块）
        if #blocks == 1 and #raw <= 8 then
            local abbr_list = {}
            collect_abbrev_alts(raw, abbr_list, seen)
            for _, item in ipairs(abbr_list) do
                alts[#alts + 1] = { text = item.text, from = 0, to = #info.input }
            end
        end

        -- 2. 双拼句中简拼 & 句末单声母简拼（覆盖整串 0..#input）
        if not info.focused and (allow_mid or allow_tail) and #raw >= 2 and #raw <= 6 then
            local codes = collect_sp_abbrev_codes(raw, info.id, allow_mid, allow_tail)
            for _, code in ipairs(codes) do
                for _, w in ipairs(nova.lookup(code, 2)) do
                    if not seen[w.text] then
                        seen[w.text] = true
                        alts[#alts + 1] = { text = w.text, from = 0, to = #info.input }
                    end
                end
            end
        end

        -- 3. 目标词块的邻键纠错与顺序纠错（仅当原始双拼与内部码等长对位时映射）
        if #raw == #info.input and target.to > target.from then
            local span_raw = raw:sub(target.from + 1, target.to)
            local prefix_zrm = info.input:sub(1, target.from)
            local suffix_zrm = info.input:sub(target.to + 1)
            collect_typo_alts(span_raw, prefix_zrm, suffix_zrm, info.id,
                              target.from, target.to, alts, seen)
        end

        if #alts > 0 then
            nova.tree.add_alts(ctx, target.index, alts, { max_alts = 8, open_overview = true })
        end
        return nil
    end,

    on_commit = function(text)
        if not nova.get_setting("mixed_en", true) then return end
        local k = last_typed_raw:lower()
        last_typed_raw = ""
        if #k >= 2 and #k <= 8 and k:match("^[a-z]+$")
            and type(text) == "string" and #text >= 1 and #text <= 32
            and text:find("[A-Za-z]") and text ~= k then
            nova.storage.set("abbr:" .. k, text)
        end
    end,
}
