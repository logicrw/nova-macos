-- Run from nova-macos root: lua scripts/test-algebra.lua (Lua 5.3+).
package.path = "nova-schema/lua/?.lua;" .. package.path
rime_api = {
    get_user_data_dir = function() return "nova-schema" end,
    get_shared_data_dir = function() return "nova-schema" end,
}
log = { error = error }
local q = require("nova_quanpin")
local T = q._load()

local context = {
    options = { quanpin = true },
    properties = {},
}
function context:get_option(k) return self.options[k] or false end
function context:get_property(k) return self.properties[k] end
function context:set_property(k, v) self.properties[k] = v end

local function has_code(alts, target_code, expected_cost)
    for _, a in ipairs(alts) do
        if a.code == target_code then
            if expected_cost then
                assert(math.abs(a.cost - expected_cost) < 1e-6,
                    string.format("expected cost %.2f for %s, got %.2f", expected_cost, target_code, a.cost))
            end
            return true
        end
    end
    return false
end

local tmp = os.tmpname()
os.remove(tmp)
assert(os.execute("mkdir -p " .. tmp))

local function write_rules(content)
    local f = assert(io.open(tmp .. "/rules.tsv", "w"))
    f:write(content)
    f:close()
end

-- 1. Initially disabled: no algebra fuzzy variants.
local groups0, sig0 = q._groups(context)
assert(not groups0.algebra, "algebra should be off initially")
assert(sig0 == "", "signature should be empty initially")
local alts0 = q._alternates({ raw = "zhan", code = T.code["zhan"], kind = "s" }, groups0)
assert(not has_code(alts0, T.code["zan"]), "zan should not appear without algebra or fuzzy_zcs")

-- 2. Enable algebra plugin with initial (zh/z, n/l), final (an/ang), and syllable (shui/sui).
write_rules([[
# Test algebra rules

initial	zh	z
initial	n	l	1.5
final	an	ang	2
syllable	shui	sui
]])
context.properties.nova_plugins_gen = "1"
context.properties.nova_algebra_dirs = tmp .. "/\n"

local groups1, sig1 = q._groups(context)
assert(groups1.algebra, "algebra group should be enabled")
assert(sig1:find("algebra:", 1, true), "signature should include algebra")

-- initial zh <-> z (cost 1 -> 2.5) and final an <-> ang (cost 2 -> 5.0)
local alts_zhan = q._alternates({ raw = "zhan", code = T.code["zhan"], kind = "s" }, groups1)
assert(has_code(alts_zhan, T.code["zan"], 2.5), "zhan should alternate to zan")
assert(has_code(alts_zhan, T.code["zhang"], 5.0), "zhan should alternate to zhang")
assert(has_code(alts_zhan, T.code["zang"], 7.5), "zhan should alternate to zang")

-- initial n <-> l (cost 1.5 -> 3.75)
local alts_ni = q._alternates({ raw = "ni", code = T.code["ni"], kind = "s" }, groups1)
assert(has_code(alts_ni, T.code["li"], 3.75), "ni should alternate to li")

-- pending initial n -> l
local alts_pend_n = q._alternates({ raw = "n", code = "n", kind = "p" }, groups1)
assert(has_code(alts_pend_n, "l", 3.75), "pending n should alternate to l")

-- syllable shui <-> sui
local alts_shui = q._alternates({ raw = "shui", code = T.code["shui"], kind = "s" }, groups1)
assert(has_code(alts_shui, T.code["sui"], 2.5), "shui should alternate to sui")

-- invalid fuzzy spelling "zuang" -> "zhuang" via zh<->z
local units_zuang = q._tokenize("zuang", "", false, "quanpin", groups1)
assert(#units_zuang == 1 and units_zuang[1].syl == "zhuang", "zuang should segment as zhuang")

-- canonical ü->u aliases: nue -> nve (nt), lue -> lve (lt), never split into nu+e / lu+e
local units_nue = q._tokenize("nue", "", false, "quanpin", groups0)
assert(#units_nue == 1 and units_nue[1].raw == "nue" and units_nue[1].code == T.code["nve"] and units_nue[1].syl == "nve",
    "nue should segment as single syllable nve")
local units_lue = q._tokenize("lue", "", false, "quanpin", groups0)
assert(#units_lue == 1 and units_lue[1].raw == "lue" and units_lue[1].code == T.code["lve"] and units_lue[1].syl == "lve",
    "lue should segment as single syllable lve")
assert(q.pinyin_to_zrm("nue dai") == T.code["nve"] .. T.code["dai"], "pinyin_to_zrm should support nue alias")
assert(q.pinyin_to_zrm("lue guo") == T.code["lve"] .. T.code["guo"], "pinyin_to_zrm should support lue alias")

-- ü typed as v after j/q/x/y: jv -> ju, xve -> xue, qvan -> quan, yvn -> yun (nova-windows#32).
-- Same single unit as the canonical spelling; never corrected to nv (女) as an adjacent-key typo.
for _, case in ipairs({ { "jv", "ju" }, { "qv", "qu" }, { "xv", "xu" }, { "yv", "yu" }, { "jve", "jue" },
                        { "xve", "xue" }, { "qvan", "quan" }, { "xvan", "xuan" }, { "yvan", "yuan" }, { "jvn", "jun" },
                        { "qvn", "qun" }, { "yvn", "yun" } }) do
    local units = q._tokenize(case[1], "", false, "quanpin", groups0)
    assert(#units == 1 and units[1].raw == case[1] and units[1].code == T.code[case[2]] and units[1].syl == case[2],
        case[1] .. " should segment as single syllable " .. case[2])
end
local units_xvexiao = q._tokenize("xvexiao", "", false, "quanpin", groups0)
assert(#units_xvexiao == 2 and units_xvexiao[1].syl == "xue" and units_xvexiao[2].raw == "xiao",
    "xvexiao should segment as xue + xiao")
assert(q.pinyin_to_zrm("qv nian") == T.code["qu"] .. T.code["nian"], "pinyin_to_zrm should support qv alias")

-- 3. Hot-reload with updated rules.tsv and bumped nova_plugins_gen.
write_rules("initial\tf\th\n")
context.properties.nova_plugins_gen = "2"
local groups2, sig2 = q._groups(context)
assert(groups2.algebra and sig2 ~= sig1, "signature should change on reload")
local alts_fa = q._alternates({ raw = "fa", code = T.code["fa"], kind = "s" }, groups2)
assert(has_code(alts_fa, T.code["ha"], 2.5), "fa should alternate to ha after reload")
local alts_ni2 = q._alternates({ raw = "ni", code = T.code["ni"], kind = "s" }, groups2)
assert(not has_code(alts_ni2, T.code["li"]), "ni->li should be gone after reload")

-- 4. Shuangpin decoupled token-level fuzzy_alts_for_tokens (without quanpin mode).
write_rules([[
initial	zh	z
initial	sh	s
final	en	eng
]])
context.options.quanpin = false
context.properties.nova_plugins_gen = "3"
context.properties.nova_algebra_dirs = tmp .. "/\n"
local alt_sp, sig_sp = q.fuzzy_alts_for_tokens(context, { "wo", "si", "yi", "ge", "siAX", "mg" })
assert(sig_sp:find("algebra:", 1, true), "shuangpin fuzzy signature should include algebra")
assert(alt_sp:find("si:" .. T.code["shi"] .. ",", 1, true), "si should expand to shi (ui) in shuangpin")
assert(alt_sp:find("mg:" .. T.code["men"] .. ",", 1, true), "mg (meng) should expand to men (mf) in shuangpin")
assert(not alt_sp:find("siAX:", 1, true), "aux-code token siAX must NOT be fuzzy-expanded")

-- 5. algebra mode: replace clears rules from earlier algebra plugins
local tmp2 = os.tmpname()
os.remove(tmp2)
os.execute("mkdir -p " .. tmp2)
local mf2 = assert(io.open(tmp2 .. "/manifest.yaml", "w"))
mf2:write("id: alg2\ntype: algebra\nmode: replace\n")
mf2:close()
local rf2 = assert(io.open(tmp2 .. "/rules.tsv", "w"))
rf2:write("initial\tf\th\n")
rf2:close()
context.options.quanpin = true
context.properties.nova_plugins_gen = "4"
context.properties.nova_algebra_dirs = tmp .. "/\n" .. tmp2 .. "/\n"
local groups_rep = q._groups(context)
assert(has_code(q._alternates({ raw = "fa", code = T.code["fa"], kind = "s" }, groups_rep), T.code["ha"], 2.5), "replace plugin rule f<->h active")
assert(not has_code(q._alternates({ raw = "zhan", code = T.code["zhan"], kind = "s" }, groups_rep), T.code["zan"]), "replace mode cleared earlier zh<->z rule")
os.execute("rm -rf " .. tmp2)
assert((context.properties.nova_qp_raw or "") == "", "zrm/shuangpin fuzzy must NOT touch nova_qp_raw")

-- 5. Disable algebra plugins.
context.options.quanpin = true
context.properties.nova_plugins_gen = "4"
context.properties.nova_algebra_dirs = ""
local groups3, sig3 = q._groups(context)
assert(not groups3.algebra and sig3 == "", "algebra should be disabled when dirs empty")
local alts_fa3 = q._alternates({ raw = "fa", code = T.code["fa"], kind = "s" }, groups3)
assert(not has_code(alts_fa3, T.code["ha"]), "fa->ha should be gone when disabled")
local alt_sp_off, sig_sp_off = q.fuzzy_alts_for_tokens(context, { "wo", "si" })
assert(alt_sp_off == "" and sig_sp_off == "", "fuzzy_alts_for_tokens should be empty when disabled")

-- 6. Quanpin alternate-split candidates (xian -> xi+an, qie -> qi+e, fangan -> fan+gan).
local sp_xian = q.alt_splits("xian", T.code["xian"])
assert(sp_xian and sp_xian[1] == T.code["xi"] .. T.code["an"], "xian should alt-split to xi+an")
local sp_qie = q.alt_splits("qie", T.code["qie"])
assert(sp_qie and sp_qie[1] == T.code["qi"] .. T.code["e"], "qie should alt-split to qi+e")
local sp_fangan = q.alt_splits("fangan", T.code["fang"] .. T.code["an"])
assert(sp_fangan and sp_fangan[1] == T.code["fan"] .. T.code["gan"], "fangan should alt-split to fan+gan")
assert(q.alt_splits("xi'an", T.code["xi"] .. T.code["an"]) == nil, "explicit apostrophe should not alt-split")

-- 7. Real fuzzy-south & fuzzy-chuan plugins include ian/iang and uan/uang rules.
for i, pid in ipairs({ "fuzzy-south", "fuzzy-chuan" }) do
    local pdir = "../nova-plugins/plugins/" .. pid .. "/"
    local f = io.open(pdir .. "rules.tsv", "r")
    if f then
        f:close()
        context.options.quanpin = true
        context.properties.nova_plugins_gen = "real_" .. tostring(i)
        context.properties.nova_algebra_dirs = pdir .. "\n"
        local grp = q._groups(context)
        assert(has_code(q._alternates({ raw = "xian", code = T.code["xian"], kind = "s" }, grp), T.code["xiang"]),
            pid .. ": xian should alternate to xiang")
        assert(has_code(q._alternates({ raw = "guan", code = T.code["guan"], kind = "s" }, grp), T.code["guang"]),
            pid .. ": guan should alternate to guang")
    end
end

os.execute("rm -rf " .. tmp)
print("PASS algebra hot-reload and fuzzy matching tests")
