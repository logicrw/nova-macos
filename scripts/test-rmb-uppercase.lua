-- Run from nova-macos/: lua scripts/test-rmb-uppercase.lua (Lua 5.3+).
package.path = "nova-schema/lua/?.lua;" .. package.path

local errors = {}
log = {
    error = function(msg)
        errors[#errors + 1] = tostring(msg)
    end,
    warning = function(msg)
        errors[#errors + 1] = tostring(msg)
    end,
}

Candidate = function(kind, a, b, text, comment)
    return { type = kind, _start = a, _end = b, text = text, comment = comment or "" }
end

local tmp_root = os.tmpname()
os.remove(tmp_root)
local function mkdir(p)
    assert(os.execute('mkdir -p "' .. p .. '"'))
end
local function write_file(p, content)
    local f = assert(io.open(p, "wb"))
    f:write(content)
    f:close()
end

mkdir(tmp_root .. "/shared/plugins/zrm")
mkdir(tmp_root .. "/user_data/plugin_settings")
assert(os.execute('cp nova-schema/nova_quanpin.txt "' .. tmp_root .. '/shared/nova_quanpin.txt"'))
assert(os.execute('cp -R plugins/zrm/* "' .. tmp_root .. '/shared/plugins/zrm/"'))
assert(os.execute('cp -R ../nova-plugins/plugins/rmb-uppercase "' .. tmp_root .. '/rmb-uppercase"'))

rime_api = {
    get_shared_data_dir = function() return tmp_root .. "/shared" end,
    get_user_data_dir = function() return tmp_root .. "/user_data" end,
}

local hooks = require("nova_hooks")

local ctx = { properties = {} }
function ctx:get_property(k) return self.properties[k] end
function ctx:set_property(k, v) self.properties[k] = v end

local env = { engine = { context = ctx } }
hooks.translator.init(env)

local plugin_dir = tmp_root .. "/rmb-uppercase/"
local gen = 0
local function reload_with_settings(tsv)
    gen = gen + 1
    if tsv then
        write_file(tmp_root .. "/user_data/plugin_settings/rmb-uppercase.tsv", tsv)
    else
        os.remove(tmp_root .. "/user_data/plugin_settings/rmb-uppercase.tsv")
    end
    ctx:set_property("nova_hooks", plugin_dir)
    ctx:set_property("nova_plugins_gen", tostring(gen))
end

local function translate(input)
    local out = {}
    yield = function(c) out[#out + 1] = c end
    hooks.translator.func(input, { _start = 0, _end = #input }, env)
    return out
end

local passed = 0
local function check(cond, msg)
    assert(cond, msg)
    passed = passed + 1
end

local function check_cands(input, expected)
    local out = translate(input)
    check(#out == #expected, string.format("%s: expected %d cands, got %d", input, #expected, #out))
    for i, want in ipairs(expected) do
        check(out[i].text == want, string.format("%s[%d]: got '%s', want '%s'", input, i, tostring(out[i].text), want))
    end
end

-- 1. Default settings: PBOC RMB edge cases & Chinese numeric formats
reload_with_settings(nil)

local rmb_cases = {
    { "R0", "零元整", "零", nil },
    { "R0.00", "零元整", "零点零零", "零点零零" },
    { "R0.5", "伍角整", "零点五", "零点伍" },
    { "R0.50", "伍角整", "零点五零", "零点伍零" },
    { "R0.05", "伍分", "零点零五", "零点零伍" },
    { "R0.56", "伍角陆分", "零点五六", "零点伍陆" },
    { "R0.005", "伍厘", "零点零零五", "零点零零伍" },
    { "R0.506", "伍角零陆厘", "零点五零六", "零点伍零陆" },
    { "R1", "壹元整", "一", "壹" },
    { "R1.00", "壹元整", "一点零零", "壹点零零" },
    { "R1.", "壹元整", "一", "壹" },
    { "R1.5", "壹元伍角整", "一点五", "壹点伍" },
    { "R1.50", "壹元伍角整", "一点五零", "壹点伍零" },
    { "R1.05", "壹元零伍分", "一点零五", "壹点零伍" },
    { "R1.56", "壹元伍角陆分", "一点五六", "壹点伍陆" },
    { "R1.005", "壹元零伍厘", "一点零零五", "壹点零零伍" },
    { "R1.505", "壹元伍角零伍厘", "一点五零五", "壹点伍零伍" },
    { "R10", "壹拾元整", "十", "壹拾" },
    { "R15", "壹拾伍元整", "十五", "壹拾伍" },
    { "R100", "壹佰元整", "一百", "壹佰" },
    { "R101", "壹佰零壹元整", "一百零一", "壹佰零壹" },
    { "R1010", "壹仟零壹拾元整", "一千零一十", "壹仟零壹拾" },
    { "R10000", "壹万元整", "一万", "壹万" },
    { "R10001", "壹万零壹元整", "一万零一", "壹万零壹" },
    { "R10015", "壹万零壹拾伍元整", "一万零一十五", "壹万零壹拾伍" },
    { "R100000", "壹拾万元整", "十万", "壹拾万" },
    { "R107000.53", "壹拾万柒仟元伍角叁分", "十万七千点五三", "壹拾万柒仟点伍叁" },
    { "R16409.02", "壹万陆仟肆佰零玖元零贰分", "一万六千四百零九点零二", "壹万陆仟肆佰零玖点零贰" },
    { "R100000000", "壹亿元整", "一亿", "壹亿" },
    { "R100000001", "壹亿零壹元整", "一亿零一", "壹亿零壹" },
    { "R101000000", "壹亿零壹佰万元整", "一亿零一百万", "壹亿零壹佰万" },
    { "R1000000000000", "壹万亿元整", "一万亿", "壹万亿" },
    { "R1000100000000", "壹万零壹亿元整", "一万零一亿", "壹万零壹亿" },
    { "R1000000010000", "壹万亿零壹万元整", "一万亿零一万", "壹万亿零壹万" },
    { "R1234567890123456.78", "壹仟贰佰叁拾肆万伍仟陆佰柒拾捌亿玖仟零壹拾贰万叁仟肆佰伍拾陆元柒角捌分",
      "一千二百三十四万五千六百七十八亿九千零一十二万三千四百五十六点七八",
      "壹仟贰佰叁拾肆万伍仟陆佰柒拾捌亿玖仟零壹拾贰万叁仟肆佰伍拾陆点柒捌" },
    { "R00123.40", "壹佰贰拾叁元肆角整", "一百二十三点四零", "壹佰贰拾叁点肆零" },
    { "R-123.45", "负壹佰贰拾叁元肆角伍分", "负一百二十三点四五", "负壹佰贰拾叁点肆伍" },
    { "R-0.00", "零元整", "零点零零", "零点零零" },
}

for _, tc in ipairs(rmb_cases) do
    local inp, rmb, lower, upper = tc[1], tc[2], tc[3], tc[4]
    local expected = { rmb, "人民币" .. rmb, lower }
    if upper and upper ~= lower then
        expected[#expected + 1] = upper
    end
    check_cands(inp, expected)
end

-- >4 fractional digits: omit RMB candidates, fall back to plain Chinese numbers
check_cands("R123.45678", { "一百二十三点四五六七八", "壹佰贰拾叁点肆伍陆柒捌" })

-- >16 integer digits: return nothing
check_cands("R12345678901234567", {})

-- 2. Non-matching inputs return nil (0 candidates)
local non_matching = {
    "", "R", "React", "R2D2", "RTX4090", "R-", "R.5", "R1.2.3", "r123", "nihk",
}
for _, inp in ipairs(non_matching) do
    local out = translate(inp)
    check(#out == 0, "non-matching input '" .. inp .. "' must return 0 candidates")
end

-- 3. Settings behavior: prefix=V, yuan_char=yuan_trad, with_rmb=true, jiao_zheng=false, extra_formats=false
reload_with_settings(table.concat({
    "prefix\tV",
    "yuan_char\tyuan_trad",
    "with_rmb\ttrue",
    "jiao_zheng\tfalse",
    "extra_formats\tfalse",
}, "\n") .. "\n")

check_cands("R123.45", {})
check_cands("V12.50", { "人民币壹拾贰圆伍角", "壹拾贰圆伍角" })
check_cands("V0.5", { "人民币伍角", "伍角" })
check_cands("V100", { "人民币壹佰圆整", "壹佰圆整" })
-- >4 decimals still falls back to plain numbers even if extra_formats=false
check_cands("V1.23456", { "一点二三四五六", "壹点贰叁肆伍陆" })

-- 4. Test jiao_zheng=false explicitly while extra_formats=true and with_rmb=false
reload_with_settings(table.concat({
    "jiao_zheng\tfalse",
}, "\n") .. "\n")
check_cands("R12.50", { "壹拾贰元伍角", "人民币壹拾贰元伍角", "十二点五零", "壹拾贰点伍零" })

check(#errors == 0, "unexpected hook errors: " .. table.concat(errors, "; "))

os.execute('rm -rf "' .. tmp_root .. '"')
print("PASS " .. passed .. " rmb-uppercase checks")
