-- 全拼、别家双拼下按非字母键时，别让 Rime 把内部编码当原文上屏。两种情况：
--
-- 1. 打成邮箱或网址时（abc@、www.、http:），把输入换回打的字母（#4）。
--
-- 全拼的输入在 Rime 里是内部编码（abc 是 aabVcV，见 nova_quanpin.lua）。方案的 recognizer
-- 会把「输入 + 这个键」整段当邮箱、网址原样上屏，不换的话上屏的就是内部编码。
-- 这个处理器排在 recognizer 前面：换成 nova_qp_raw 加上这个键，直接收下这个键。
-- 输入里有了非字母，nova_quanpin 进入 passthrough，后面的键都由 recognizer 接着收。
--
-- 2. 没有候选时按标点（，。！、= 等），Rime 会把输入原样连同标点上屏，小鹤 will 上屏成 widl，
--    （nova-windows#9）。这里先上屏 nova_qp_raw、清空输入，再把这个键交给 punctuator 出标点。
--    回车、空格在 nova_tree_keys 处理；数字、' 没有候选时不上屏，不管。
--
-- 自然码不生效：nova_qp_raw 为空，输入本来就是打的字母。

local quanpin = require("nova_quanpin")

local function typed_link(raw, ch)
    local typed = raw .. ch
    if ch == "@" then return raw:match("^%a[%a']*$") ~= nil end
    return typed:match("^www%.") or typed:match("^https?:") or typed:match("^ftp[.:]")
        or typed:match("^mailto:") or typed:match("^file:")
end

local function func(key, env)
    if key:release() or key:alt() or key:super() or key:ctrl() then return 2 end
    local code = key.keycode
    if code < 0x21 or code > 0x7e then return 2 end
    if (code >= 0x61 and code <= 0x7a) or (code >= 0x41 and code <= 0x5a) then return 2 end
    local ctx = env.engine.context
    if ctx.input == "" or ctx:get_option("ascii_mode") then return 2 end
    -- 光标在输入中间时不管。
    if (ctx:get_property("nova_cursor") or "") ~= "" then return 2 end
    local raw = ctx:get_property("nova_qp_raw") or ""
    if raw == "" or not ctx.input:match("^%a+$") then return 2 end
    local ch = string.char(code)
    if typed_link(raw, ch) then
        ctx.input = raw:gsub("'", "") .. ch
        return 1
    end
    if raw == ctx.input or (code >= 0x30 and code <= 0x39) or ch == "'" then return 2 end
    -- 用 ; 的双拼方案（微软、搜狗的 ing，见插件 manifest 的 semicolon），; 是韵母键，归 nova_quanpin。
    if ch == ";" and quanpin.uses_semicolon(ctx) then return 2 end
    local seg = ctx.composition:back()
    if not seg or seg.menu:prepare(1) > 0 then return 2 end
    env.engine:commit_text(raw)
    ctx:clear()
    return 2
end

return { func = func }
