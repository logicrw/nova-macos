-- 小键盘：正在输入时按小键盘的键，换成主键盘上同一个键再处理。
-- Mac 和 Windows 都把小键盘报成 KP_* 键（KP_Decimal、KP_1 等），后面的处理器大多不认，
-- 键就漏给了应用：打 www 再按小键盘 . 时，点直接插到光标处，组字框里还留着 www。
-- 小键盘数字原来由 selector 当成选第几个候选，和主键盘数字（改词块）不一样，也一并换掉。
-- 没在输入时不拦，小键盘照旧直接打出数字和符号。

local MAP = {
    [0xffb0] = "0", [0xffb1] = "1", [0xffb2] = "2", [0xffb3] = "3", [0xffb4] = "4",
    [0xffb5] = "5", [0xffb6] = "6", [0xffb7] = "7", [0xffb8] = "8", [0xffb9] = "9",
    [0xffae] = "period",    -- KP_Decimal
    [0xffaf] = "slash",     -- KP_Divide
    [0xffaa] = "asterisk",  -- KP_Multiply
    [0xffab] = "plus",      -- KP_Add
    [0xffad] = "minus",     -- KP_Subtract
    [0xffbd] = "equal",     -- KP_Equal
    [0xff8d] = "Return",    -- KP_Enter
}

local function func(key, env)
    if key:release() or key:alt() or key:super() or key:ctrl() then return 2 end
    local name = MAP[key.keycode]
    if not name then return 2 end
    local ctx = env.engine.context
    if ctx.input == "" or ctx:get_option("ascii_mode") then return 2 end
    env.engine:process_key(KeyEvent(name))
    return 1
end

return { func = func }
