-- Exercises the plugin's frontlight sync hooks against mocked KOReader modules.
-- Run from the repo root with LuaJIT (KOReader's own works: ./luajit tests/plugin_mock_test.lua <path to main.lua>).

local main_path = arg[1] or "koplugin/alscurve.koplugin/main.lua"

local props = { flAuto = 1, flIntensity = 5, alsNightlightEn = 0 }
local writes = {}
local lipc_handle = {
    get_int_property = function(_, _, prop) return props[prop] end,
    set_int_property = function(_, _, prop, value)
        props[prop] = value
        table.insert(writes, prop .. "=" .. value)
    end,
}

local calls = {}
local powerd = {
    fl_min = 0,
    fl_intensity = 10,
    is_fl_on = true,
    lipc_handle = lipc_handle,
}
function powerd:frontlightIntensityHW() return self.lipc_handle:get_int_property("com.lab126.powerd", "flIntensity") end
function powerd:isFrontlightOn() return self.is_fl_on end
function powerd:isFrontlightOff() return not self:isFrontlightOn() end
function powerd:frontlightIntensity()
    if self:isFrontlightOff() then return 0 end
    return self.fl_intensity
end
function powerd:invalidateCapacityCache() table.insert(calls, "invalidateCapacityCache") end
-- Mirrors KindlePowerD:afterResume: re-asserts the cached state through lipc.
function powerd:afterResume()
    table.insert(calls, "orig_afterResume")
    if self:isFrontlightOn() then
        self.lipc_handle:set_int_property("com.lab126.powerd", "flIntensity", self.fl_intensity)
    else
        self.lipc_handle:set_int_property("com.lab126.powerd", "flIntensity", 0)
    end
end

local device = {
    isKindle = function() return true end,
    hasFrontlight = function() return true end,
    getPowerDevice = function() return powerd end,
    _afterResume = function() table.insert(calls, "_afterResume") end,
}
powerd.device = device

local function widget()
    local w = {}
    w.__index = w
    function w:new(o) return setmetatable(o or {}, self) end
    function w:extend(o)
        o = o or {}
        o.__index = o
        return setmetatable(o, self)
    end
    return w
end

local shown = {}
package.preload["device"] = function() return device end
package.preload["ui/widget/confirmbox"] = widget
package.preload["ui/widget/infomessage"] = widget
package.preload["ui/widget/textviewer"] = widget
package.preload["ui/widget/container/widgetcontainer"] = widget
package.preload["ui/uimanager"] = function()
    return {
        show = function(_, w) table.insert(shown, w) end,
        close = function() end,
        forceRePaint = function() end,
        scheduleIn = function(_, _, fn) fn() end,
    }
end
package.preload["logger"] = function()
    return { info = function() end, warn = function() end, dbg = function() end }
end

-- The hooks throttle their lipc reads to one per second; drive the clock by hand.
local now = 1000
local real_time = os.time
os.time = function() return now end
local function tick() now = now + 2 end

local failures = 0
local function check(name, cond)
    if cond then
        print("ok    " .. name)
    else
        failures = failures + 1
        print("FAIL  " .. name)
    end
end

local AlsCurve = dofile(main_path)
check("plugin module loads", type(AlsCurve) == "table" and AlsCurve.disabled == nil)

-- 1. Stale cache is refreshed from powerd while stock auto-brightness is on.
tick()
check("frontlightIntensity follows powerd (10 cached, 5 live)", powerd:frontlightIntensity() == 5)
check("cached level updated", powerd.fl_intensity == 5)

-- 2. powerd turned the light off (daylight bucket): KOReader sees it as off, then on again.
props.flIntensity = 0
tick()
check("light reported off when powerd is at 0", powerd:isFrontlightOn() == false)
check("frontlightIntensity is 0 when off", powerd:frontlightIntensity() == 0)
check("last on-level kept while off", powerd.fl_intensity == 5)
props.flIntensity = 7
tick()
check("light reported on again", powerd:isFrontlightOn() == true and powerd:frontlightIntensity() == 7)

-- 3. Resume with auto on must not write flIntensity (powerd would learn it), even with a stale "off" state.
powerd.is_fl_on = false
calls, writes = {}, {}
powerd:afterResume()
check("afterResume: original not called with auto on", calls[1] == "invalidateCapacityCache" and calls[2] == "_afterResume" and #calls == 2)
check("afterResume: nothing written to powerd", #writes == 0)

-- 4. With auto off everything behaves as stock KOReader.
props.flAuto = 0
props.flIntensity = 3
powerd.fl_intensity = 12
powerd.is_fl_on = true
tick()
check("auto off: cached level is returned untouched", powerd:frontlightIntensity() == 12)
calls, writes = {}, {}
powerd:afterResume()
check("auto off: original afterResume runs", calls[1] == "orig_afterResume" and writes[1] == "flIntensity=12")

-- 5. A second load (FileManager and Reader both instantiate the plugin) must not stack hooks.
local before = powerd.frontlightIntensity
dofile(main_path)
check("hooks are installed once", powerd.frontlightIntensity == before)

-- 6. Menu wiring.
local menu_items = {}
local registered
local instance = AlsCurve:new{ ui = { menu = { registerToMainMenu = function(_, p) registered = p end } } }
instance:init()
instance:addToMainMenu(menu_items)
local entry = menu_items.alscurve
check("menu entry registered", registered == instance and entry and #entry.sub_item_table == 7)
props.flAuto = 0
check("auto toggle reads state", entry.sub_item_table[1].checked_func() == false)
entry.sub_item_table[1].callback()
check("auto toggle turns flAuto on", props.flAuto == 1 and entry.sub_item_table[1].checked_func() == true)
entry.sub_item_table[2].callback()
check("nightlight toggle", props.alsNightlightEn == 1 and entry.sub_item_table[2].checked_func() == true)

os.time = real_time
print(failures == 0 and "all passed" or (failures .. " failed"))
os.exit(failures == 0 and 0 or 1)
