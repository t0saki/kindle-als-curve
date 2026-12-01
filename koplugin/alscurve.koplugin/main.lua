--[[--
ALS curve: front end for /mnt/us/alscurve/alscurve.sh, plus the glue that lets KOReader
coexist with the stock Kindle auto-brightness.

The curve itself lives in powerd (see alscurve.sh). While the stock auto-brightness is on,
powerd owns the frontlight and treats every flIntensity write as "the user wants this level
in this light" and stores it in the current lux bucket. KOReader assumes nobody else touches
the light, so without the hooks below it would
  * show and step from a stale cached level, and
  * on resume, write its cached "off" state back, teaching powerd level 0 for that bucket.

@module koplugin.alscurve
--]]--

local Device = require("device")

if not Device:isKindle() or not Device:hasFrontlight() then
    return { disabled = true }
end

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local SCRIPT = "/mnt/us/alscurve/alscurve.sh"
local POWERD = "com.lab126.powerd"

local powerd = Device:getPowerDevice()

local function lipcGet(prop)
    local handle = powerd.lipc_handle
    if not handle then return nil end
    local ok, value = pcall(handle.get_int_property, handle, POWERD, prop)
    if ok and type(value) == "number" then return value end
    return nil
end

local function lipcSet(prop, value)
    local handle = powerd.lipc_handle
    if not handle then return false end
    return (pcall(handle.set_int_property, handle, POWERD, prop, value))
end

local function stockAutoOn()
    return lipcGet("flAuto") == 1
end

-- Refresh KOReader's cached frontlight state from powerd (at most once per second).
local last_sync = 0
local function syncFromPowerd(force)
    local now = os.time()
    if not force and now == last_sync then return end
    last_sync = now
    if not stockAutoOn() then return end
    local ok, hw = pcall(powerd.frontlightIntensityHW, powerd)
    if not ok or type(hw) ~= "number" then return end
    -- Like KOReader itself, keep the last "on" level while the light is off,
    -- so that toggling it back on returns to that level instead of the minimum.
    if hw > powerd.fl_min then
        powerd.fl_intensity = hw
    end
    powerd.is_fl_on = hw > powerd.fl_min
end

local function installHooks()
    if powerd._alscurve_hooked or not powerd.lipc_handle then return end
    powerd._alscurve_hooked = true

    local orig_isFrontlightOn = powerd.isFrontlightOn
    powerd.isFrontlightOn = function(self)
        syncFromPowerd()
        return orig_isFrontlightOn(self)
    end

    local orig_frontlightIntensity = powerd.frontlightIntensity
    powerd.frontlightIntensity = function(self)
        syncFromPowerd()
        return orig_frontlightIntensity(self)
    end

    local orig_afterResume = powerd.afterResume
    powerd.afterResume = function(self)
        if not stockAutoOn() or not (self.invalidateCapacityCache and self.device and self.device._afterResume) then
            return orig_afterResume(self)
        end
        -- Same as KindlePowerD:afterResume minus the part that re-asserts the cached light state:
        -- powerd restores the light for the current ambient level by itself.
        self:invalidateCapacityCache()
        self.device:_afterResume()
    end
    logger.info("alscurve: frontlight sync hooks installed")
end

installHooks()

local function run(command)
    local pipe = io.popen(string.format("sh %s %s 2>&1", SCRIPT, command))
    if not pipe then return "无法运行 " .. SCRIPT end
    local output = pipe:read("*a") or ""
    pipe:close()
    return output
end

local function showOutput(title, text)
    UIManager:show(TextViewer:new{
        title = title,
        text = text,
        text_type = "code",
    })
end

local AlsCurve = WidgetContainer:extend{
    name = "alscurve",
    is_doc_only = false,
}

function AlsCurve:init()
    self.ui.menu:registerToMainMenu(self)
end

-- Runs a command that restarts powerd (takes a few seconds), then shows what the script printed.
function AlsCurve:runSlow(title, command)
    local info = InfoMessage:new{ text = "正在处理，需要几秒钟…" }
    UIManager:show(info)
    UIManager:forceRePaint()
    UIManager:scheduleIn(0.2, function()
        local output = run(command)
        UIManager:close(info)
        syncFromPowerd(true)
        showOutput(title, output)
    end)
end

function AlsCurve:addToMainMenu(menu_items)
    menu_items.alscurve = {
        text = "自动亮度曲线",
        sorting_hint = "screen",
        sub_item_table = {
            {
                text = "原生自动亮度",
                help_text = "开启后由系统根据环境光调节前光。此时手动调亮度，系统会把它记为“这个环境光下想要的亮度”。",
                checked_func = stockAutoOn,
                callback = function()
                    lipcSet("flAuto", stockAutoOn() and 0 or 1)
                    syncFromPowerd(true)
                end,
            },
            {
                text = "暗处缓慢再降低（夜间模式）",
                help_text = "只在最暗一档生效：约 30 分钟内把亮度再降约四分之一，配合眼睛的暗适应。",
                checked_func = function() return lipcGet("alsNightlightEn") == 1 end,
                callback = function()
                    lipcSet("alsNightlightEn", lipcGet("alsNightlightEn") == 1 and 0 or 1)
                end,
                separator = true,
            },
            {
                text = "查看当前曲线与读数",
                keep_menu_open = true,
                callback = function()
                    showOutput("自动亮度曲线", run("status"))
                end,
            },
            {
                text = "把手动调整并入曲线",
                help_text = "自动亮度开着时，在某个环境下手动调过的亮度会被系统记到对应那一档。这一步把这些调整写进 curve.conf，并让相邻的档跟着变一部分（隔一档变一半，隔两档变四分之一），曲线不会留下台阶。",
                keep_menu_open = true,
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = "把各档手动调过的亮度并入曲线，并平滑相邻档？\n前光会闪一下，需要几秒钟。",
                        ok_text = "并入",
                        ok_callback = function() self:runSlow("并入手动调整", "learn") end,
                    })
                end,
            },
            {
                text = "重新应用 curve.conf",
                help_text = "手动编辑 /mnt/us/alscurve/curve.conf 之后用。各档手动调过但没并入的亮度会被丢弃。",
                keep_menu_open = true,
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = "按 /mnt/us/alscurve/curve.conf 重写系统亮度表并开启自动亮度？",
                        ok_text = "应用",
                        ok_callback = function() self:runSlow("应用曲线", "apply") end,
                    })
                end,
            },
            {
                text = "重置为默认曲线",
                keep_menu_open = true,
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = "丢弃所有学习结果，回到默认曲线（暗处 10，日光下 0）？",
                        ok_text = "重置",
                        ok_callback = function() self:runSlow("重置为默认曲线", "reset") end,
                    })
                end,
                separator = true,
            },
            {
                text = "恢复原厂曲线",
                keep_menu_open = true,
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = "恢复首次应用前备份的原厂亮度表（环境越亮，前光越亮）？",
                        ok_text = "恢复",
                        ok_callback = function() self:runSlow("恢复原厂曲线", "restore") end,
                    })
                end,
            },
        },
    }
end

return AlsCurve
