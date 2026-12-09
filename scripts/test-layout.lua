-- nova_layout.resolve 和重构前的两套判定（nova_quanpin 的 layout_of、active_layout，原文照抄在下面）逐个对比：
--   transcoded and id  ==  旧 layout_of(ctx)
--   id                 ==  旧 active_layout(ctx)
-- 覆盖开关 zrm、quanpin、flypy、mspy、sogou 的全部组合 × nova_layout（空、zrm、quanpin、内置、市场、读不到的）
-- × nova_layout_type（空、table），外加什么都没设（keylat、eval-accuracy 的状态）和 ctx 为 nil。
-- 用法：lua scripts/test-layout.lua（在 nova-macos 下）
package.path = "nova-schema/lua/?.lua;" .. package.path
log = { error = function() end, warning = function() end, info = function() end }
rime_api = { get_user_data_dir = function() return "/nonexistent" end, get_shared_data_dir = function() return "/nonexistent" end }

local KNOWN = { zrm = true, flypy = true, mspy = true, sogou = true, pyjj = true }
local loads = {}
local function fake_load(id) loads[#loads + 1] = id return KNOWN[id] == true end

local layout = require("nova_layout")
layout.load = function(id) return fake_load(id) end

-- 重构前的两个函数（nova_quanpin.lua，load_shuangpin 换成同一个桩）。
local LEGACY = { "flypy", "mspy", "sogou" }
local load_shuangpin = function(id) return fake_load(id) end
local function layout_of(ctx)
    if ctx:get_property("nova_layout_type") == "table" then return nil end
    if ctx:get_option("quanpin") then return "quanpin" end
    local gen = ctx:get_property("nova_plugins_gen") or ""
    if ctx:get_option("zrm") then return nil end
    local id = ctx:get_property("nova_layout") or ""
    if id ~= "" and id ~= "zrm" and id ~= "quanpin" then
        return load_shuangpin(id, gen, ctx:get_property("nova_layout_dir")) and id or nil
    end
    for _, name in ipairs(LEGACY) do
        if ctx:get_option(name) then return load_shuangpin(name, gen) and name or nil end
    end
end
local function active_layout(ctx)
    if not ctx then return "zrm" end
    if ctx:get_property("nova_layout_type") == "table" then return "table" end
    if ctx:get_option("quanpin") then return "quanpin" end
    local gen = ctx:get_property("nova_plugins_gen") or ""
    if ctx:get_option("zrm") then
        load_shuangpin("zrm", gen)
        return "zrm"
    end
    local id = ctx:get_property("nova_layout") or ""
    if id ~= "" and id ~= "zrm" and id ~= "quanpin" then
        if load_shuangpin(id, gen, ctx:get_property("nova_layout_dir")) then return id end
    end
    for _, name in ipairs(LEGACY) do
        if ctx:get_option(name) and load_shuangpin(name, gen) then return name end
    end
    load_shuangpin("zrm", gen)
    return "zrm"
end

local function ctx_of(options, props)
    return { get_option = function(_, k) return options[k] == true end,
             get_property = function(_, k) return props[k] end }
end

local OPTS = { "zrm", "quanpin", "flypy", "mspy", "sogou" }
local IDS = { false, "", "zrm", "quanpin", "flypy", "sogou", "pyjj", "missing", "Bad!" }
local TYPES = { false, "", "table" }
local cases, fails = 0, 0
local function check(ctx, label)
    cases = cases + 1
    local r = layout.resolve(ctx)
    local want_of = ctx and layout_of(ctx) or nil
    local want_active = active_layout(ctx)
    local got_of = r.transcoded and r.id or nil
    if got_of ~= want_of or r.id ~= want_active then
        fails = fails + 1
        if fails <= 10 then
            print(string.format("FAIL %s: layout_of %s/%s active %s/%s", label, tostring(got_of), tostring(want_of),
                tostring(r.id), tostring(want_active)))
        end
    end
    local native = r.kind == "shuangpin" and not r.transcoded
    if r.native ~= native then fails = fails + 1 print("FAIL native " .. label) end
end

check(nil, "ctx=nil")
for mask = 0, (1 << #OPTS) - 1 do
    local options = {}
    for i, name in ipairs(OPTS) do if mask & (1 << (i - 1)) ~= 0 then options[name] = true end end
    for _, id in ipairs(IDS) do
        for _, kind in ipairs(TYPES) do
            local props = { nova_plugins_gen = "1" }
            if id then props.nova_layout = id end
            if kind then props.nova_layout_type = kind end
            check(ctx_of(options, props), string.format("opts=%d id=%s type=%s", mask, tostring(id), tostring(kind)))
        end
    end
end
check(ctx_of({}, {}), "nothing set")

if fails > 0 then
    print(string.format("FAILED %d of %d layout resolution checks", fails, cases))
    os.exit(1)
end
print(string.format("ALL %d layout resolution checks PASSED", cases))
