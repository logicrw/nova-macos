-- Run from the repo root: lua scripts/test-last-alts.lua (Lua 5.3+).
-- 开关 last_alts（nova_last_alts.lua）：最后一块的备选怎么放进树、什么时候不动。
package.path = "nova-schema/lua/?.lua;" .. package.path
log = { error = error }
local m = require("nova_last_alts")

local function tree(...) return table.concat({ ... }, "\n") end
local function alt(text, to, from) return text .. "\31\31" .. to .. (from and ("\31" .. from) or "") end
local function prop(input, ...) return table.concat({ input, ... }, "\n") end

local input = "vsgojwrf"
local list = "4:8\t" .. table.concat({ alt("佳人", 8), alt("家人", 8), alt("嫁人", 8), alt("加", 6) }, "\t")

-- 1. 只有最后一块带备选（o），编号从 1 起；橙块原来的备选去掉，标记 o 去掉、u 留着；最后一块的字不进备选。
local before = tree("0ua0\t0\t4\tvsgo\t中过\31\t" .. alt("中国", 4), "0a0\t4\t8\tjwrf\t家人\31")
local after = m._apply(before, prop(input, "0:8\t" .. alt("错", 8), list), input)
assert(after == tree("0ua0\t0\t4\tvsgo\t中过\31", "0oa0\t4\t8\tjwrf\t家人\31\t" ..
    table.concat({ alt("佳人", 8), alt("嫁人", 8), alt("加", 6) }, "\t")), after)

-- 2. 最后一块原有的备选（GPT-2 给的）排在前面，去重；最多 6 个。
local many = "4:8\t" .. table.concat({ alt("a", 8), alt("b", 8), alt("c", 8), alt("d", 8), alt("e", 8), alt("f", 8), alt("g", 8) }, "\t")
after = m._apply(tree("0uoa0\t4\t8\tjwrf\t家人\31\t" .. alt("c", 8)), prop(input, many), input)
assert(after == tree("0uoa0\t4\t8\tjwrf\t家人\31\t" ..
    table.concat({ alt("c", 8), alt("a", 8), alt("b", 8), alt("d", 8), alt("e", 8), alt("f", 8) }, "\t")), after)

-- 3. 别的块上覆盖到末尾的备选（单字组词的整段词）挪到最后一块。
after = m._apply(tree("0oa0\t0\t2\txy\t星\31\t" .. alt("星语", 4, 0), "0a0\t2\t4\tyu\t雨\31"),
                 prop("xyyu", "2:4\t" .. alt("语", 4)), "xyyu")
assert(after == tree("0a0\t0\t2\txy\t星\31", "0oa0\t2\t4\tyu\t雨\31\t" .. alt("星语", 4, 0) .. "\t" .. alt("语", 4)), after)

-- 4. 不动：有焦点、辅助码筛字、打错键的原样字母、最后一块用户选过、输入对不上、范围对不上。
local base = tree("0a0\t0\t4\tvsgo\t中国\31", "0a0\t4\t8\tjwrf\t家人\31")
local p = prop(input, list)
assert(m._apply(base, p, input) ~= nil)
assert(m._apply(tree("0fa0\t0\t4\tvsgo\t中国\31", "0a0\t4\t8\tjwrf\t家人\31"), p, input) == nil)
assert(m._apply(tree("0xoa0\t0\t4\tvsgo\t中国\31\t" .. alt("钟", 2), "0a0\t4\t8\tjwrf\t家人\31"), p, input) == nil)
assert(m._apply(tree("0a0\t0\t4\tvsgo\t中国\31", "0toua0\t4\t8\tjwrf\tjwrf\31\t" .. alt("x", 8)), p, input) == nil)
assert(m._apply(tree("0a0\t0\t4\tvsgo\t中国\31", "1a0\t4\t8\tjwrf\t家人\31"), p, input) == nil)
assert(m._apply(base, prop("vsgojw", list), input) == nil)
assert(m._apply(tree("0a0\t0\t2\tvs\t中\31", "0a0\t2\t8\tgojwrf\t国家人\31"), p, input) == nil)
assert(m._apply(base, "", input) == nil)

-- 5. GPT-2 重选最后一块且未标橙时，解码器原首选仍留在 nova_last_alts 首位，不会被上下游两次排除而消失；
--    未重选时被 nova_last_alts 去重，原有备选数不缩水。
local sentences = require("nova_sentences")
local fake_dict = {
    xp = { { "写", 2, 100 }, { "些", 2, 80 }, { "谢", 2, 70 }, { "协", 2, 60 }, { "鞋", 2, 50 }, { "械", 2, 40 } },
    uvpy = {
        { "水平", 4, 100 }, { "水瓶", 4, 80 }, { "水萍", 4, 60 }, { "水坪", 4, 50 }, { "水屏", 4, 40 }, { "谁平", 4, 30 },
        { "谁", 2, 90 },
    },
    py = { { "平", 2, 100 }, { "瓶", 2, 80 } },
}
Segment = function(s, e) return { _start = s, _end = e } end
Set = function(t) return t end
local function make_env(inp)
    return {
        engine = { context = { input = inp } },
        translator = {
            query = function(_, key)
                local rows = fake_dict[key] or {}
                local i = 0
                return {
                    iter = function()
                        return function()
                            i = i + 1
                            local r = rows[i]
                            if not r then return nil end
                            return { text = r[1], _end = r[2], quality = r[3], type = "phrase" }
                        end, nil
                    end
                }
            end
        },
        cache = {}, cache_size = 0, weights = {}, decoded = {}, raw = {}, raw_size = 0,
    }
end

local function alt_texts(line)
    local out, idx = {}, 0
    for field in (line .. "\t"):gmatch("(.-)\t") do
        idx = idx + 1
        if idx >= 6 then out[#out + 1] = field:match("^[^\31]*") end
    end
    return table.concat(out, ",")
end

-- 5a. 单音节 xp：原首选「写」被 GPT-2 重选为「谢」（未标橙），「写」排进第一备选；未重选时仍为 5 项且不含「写」。
local prop_xp = sentences._last_alts(make_env("xp"), { "xp" }, { 0 }, { { first = 1, last = 1, text = "写", share = 25 } })
local after_repick = m._apply(tree("0a0\t0\t2\txp\t谢\31"), prop_xp, "xp")
assert(after_repick and alt_texts(after_repick) == "写,些,协,鞋,械", after_repick)
local after_same = m._apply(tree("0a0\t0\t2\txp\t写\31"), prop_xp, "xp")
assert(after_same and alt_texts(after_same) == "些,谢,协,鞋,械", after_same)

-- 5b. 双音节 uvpy：未重选时仍保持满额 6 项不缩水；GPT-2 重选为「水瓶」（未标橙）时「水平」排第 1 备选，且标橙时不重复。
local prop_uvpy = sentences._last_alts(make_env("uvpy"), { "uv", "py" }, { 0, 2 }, { { first = 1, last = 2, text = "水平", share = 28 } })
local uvpy_same = m._apply(tree("0a0\t0\t4\tuvpy\t水平\31"), prop_uvpy, "uvpy")
assert(uvpy_same and alt_texts(uvpy_same) == "水瓶,水萍,水坪,水屏,谁,谁平", uvpy_same)
local uvpy_repick = m._apply(tree("0a0\t0\t4\tuvpy\t水瓶\31"), prop_uvpy, "uvpy")
assert(uvpy_repick and alt_texts(uvpy_repick) == "水平,水萍,水坪,水屏,谁,谁平", uvpy_repick)
local uvpy_orange = m._apply(tree("0ua0\t0\t4\tuvpy\t水瓶\31\t" .. alt("水平", 4)), prop_uvpy, "uvpy")
assert(uvpy_orange and alt_texts(uvpy_orange) == "水平,水萍,水坪,水屏,谁,谁平", uvpy_orange)

print("test-last-alts: ok")
