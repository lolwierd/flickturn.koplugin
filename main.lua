--[[--
Tilt/flick to turn pages.

Polls the raw accelerometer (Kionix KX122 on the Kobo Libra Colour, exposed by
the vendor driver as a sysfs "xyz" attribute) and turns a page on a quick
snap-and-return of the device, detected in the 2D roll/pitch plane.

A gesture is an *excursion*: the orientation leaves the resting posture fast
(flick velocity), exceeds the trigger angle, and comes back — all within a
short window. The direction of the deviation vector at its peak picks the
page: snaps toward the lower-left half-plane go forward, snaps toward the
right go back (Invert swaps them). Motions that don't return (screen
rotations, posture changes) never fire.

The resting posture re-snaps whenever the device is briefly steady, so any
reading position works and slow drift can never fire.

Shove rejection: when the rest posture is flat (device lying on a surface),
firing additionally requires the low-passed gravity vector to show real
rotation — sliding the device fakes tilt via acceleration but can't fake a
sustained orientation change.

While enabled the plugin prevents autostandby (the battery tradeoff of the
feature); screen auto-rotation stays functional because rotation events are
only swallowed right after an actual page turn.
--]]

local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local time = require("ui/time")
local _ = require("gettext")
local T = require("ffi/util").template

-- The vendor kx122 driver exposes an on-demand accelerometer readout as a
-- sysfs attribute; find it by input device name so we don't depend on the
-- input number staying stable across kernels.
local function findAccelSysfs()
    for i = 0, 15 do
        local base = "/sys/class/input/input" .. i
        local f = io.open(base .. "/name", "r")
        if f then
            local name = f:read("*l")
            f:close()
            if name and name:find("accel") then
                local xyz = base .. "/xyz"
                f = io.open(xyz, "r")
                if f then
                    f:close()
                    return xyz
                end
            end
        end
    end
end

local function vecAngle(ax, ay, az, bx, by, bz)
    local dot = ax * bx + ay * by + az * bz
    local na = math.sqrt(ax * ax + ay * ay + az * az)
    local nb = math.sqrt(bx * bx + by * by + bz * bz)
    if na == 0 or nb == 0 then return 0 end
    local c = dot / (na * nb)
    if c > 1 then c = 1 elseif c < -1 then c = -1 end
    return math.deg(math.acos(c))
end

local FlickTurn = WidgetContainer:extend{
    name = "flickturn",
    is_doc_only = true,

    poll_interval = 0.05,  -- s; 20 Hz
    flick_dps = 70,        -- °/s of orientation change that qualifies as a snap
    stable_dps = 30,       -- below this a sample counts as "steady"
    stable_samples = 6,    -- consecutive steady samples (~0.3 s) re-snap rest
    vel_window = 4,        -- snap gate looks at the last N velocity samples
    return_window_s = 1.5, -- the snap must come back within this long
    guard_roll_deg = 65,   -- |roll| beyond this is a screen rotation, not a snap
    guard_total_deg = 100, -- total deviation beyond this is never a snap
    refractory_s = 0.4,    -- ignore the return swing right after a fire
    filter_tau = 0.3,      -- s; low-pass on the gravity vector (shove rejection)
    flat_thresh_deg = 15,  -- rest within this of pure z = lying on a surface
    flat_min_rot_deg = 17, -- when flat, require this much real rotation
}

-- One-time migration from the "tiltturn" plugin this one replaces: carry
-- over live settings on devices that had it enabled under the old name.
local function migrateSetting(new_key, old_key)
    if not G_reader_settings:has(new_key) and G_reader_settings:has(old_key) then
        G_reader_settings:saveSetting(new_key, G_reader_settings:readSetting(old_key))
    end
end

function FlickTurn:init()
    self.accel_path = findAccelSysfs()

    migrateSetting("flickturn_enabled", "tiltturn_enabled")
    migrateSetting("flickturn_trigger_deg", "tiltturn_trigger_deg")
    migrateSetting("flickturn_cooldown_s", "tiltturn_cooldown_s")
    migrateSetting("flickturn_invert_direction", "tiltturn_invert_direction")
    migrateSetting("flickturn_cooldown_migrated", "tiltturn_cooldown_migrated")

    self.enabled = G_reader_settings:isTrue("flickturn_enabled")
    self.trigger_deg = G_reader_settings:readSetting("flickturn_trigger_deg", 22)
    self.cooldown_s = G_reader_settings:readSetting("flickturn_cooldown_s", 0.6)
    -- One-time migration: 1.0 was an old default that fought rapid flicking.
    if self.cooldown_s == 1.0 and not G_reader_settings:isTrue("flickturn_cooldown_migrated") then
        self.cooldown_s = 0.6
        G_reader_settings:saveSetting("flickturn_cooldown_s", 0.6)
    end
    G_reader_settings:makeTrue("flickturn_cooldown_migrated")
    self.invert = G_reader_settings:isTrue("flickturn_invert_direction")
    self.battery_saver = G_reader_settings:isTrue("flickturn_battery_saver")

    self.poll_task = function()
        self:_poll()
    end

    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    self:_start()
end

function FlickTurn:_supported()
    return self.accel_path ~= nil
end

-- Swallow gyro rotation events briefly after an actual page turn, so an
-- enthusiastic snap can't rotate the screen; deliberate sustained rotation
-- (going landscape for manga) never fires a turn, so it passes untouched.
function FlickTurn:_wrapGyro()
    if not Device:hasGSensor() or self.orig_gyro_handler then return end
    local input = Device.input
    self.orig_gyro_handler = input.handleGyroEv
    local plugin = self
    input.handleGyroEv = function(input_self, ev)
        if UIManager:getElapsedTimeSinceBoot() - plugin.last_turn_time < time.s(1.5) then
            logger.dbg("FlickTurn: swallowing gyro event near a page turn")
            return
        end
        return plugin.orig_gyro_handler(input_self, ev)
    end
end

function FlickTurn:_unwrapGyro()
    if self.orig_gyro_handler then
        Device.input.handleGyroEv = self.orig_gyro_handler
        self.orig_gyro_handler = nil
    end
end

function FlickTurn:_start()
    if not (self.enabled and self:_supported()) then return end
    self:_resetState()
    self:_wrapGyro()
    if not self.battery_saver and not self.standby_prevented then
        -- Keep the poll loop alive between page turns; autostandby would
        -- otherwise freeze it within seconds of the last touch.
        -- In battery saver mode we skip this: the device standbys normally,
        -- the accelerometer's hardware tilt interrupt is a wakeup source, so
        -- a firm flick wakes it and _poll catches the gesture via the
        -- standby-gap grace window.
        UIManager:preventStandby()
        self.standby_prevented = true
    end
    UIManager:scheduleIn(self.poll_interval, self.poll_task)
    self.scheduled = true
    logger.dbg("FlickTurn: polling", self.accel_path)
end

function FlickTurn:_stop()
    if self.scheduled then
        UIManager:unschedule(self.poll_task)
        self.scheduled = false
    end
    if self.standby_prevented then
        UIManager:allowStandby()
        self.standby_prevented = false
    end
    self:_unwrapGyro()
end

function FlickTurn:_resetState()
    self.rest_roll = nil
    self.rest_pitch = nil
    self.rest_vec = nil
    self.filt_vec = nil
    self.prev_roll = nil
    self.prev_pitch = nil
    self.vel_ring = {}
    self.stable_count = 0
    self.excursion = nil
    self.last_turn_time = 0
    self.last_poll_time = nil
    self.grace_until = nil
    self.last_rotation = Device.screen:getRotationMode()
end

-- Orientation in the *reading* frame, whatever the current screen rotation:
-- roll = left/right edge tipped, pitch = top/bottom edge tipped.
function FlickTurn:_readOrientation()
    local f = io.open(self.accel_path, "r")
    if not f then return end
    local line = f:read("*a")
    f:close()
    local x, y, z = line:match("x:%s*(-?%d+)%s*,%s*y:%s*(-?%d+)%s*,%s*z:%s*(-?%d+)")
    if not x then return end
    x, y, z = tonumber(x), tonumber(y), tonumber(z)

    local rot = Device.screen:getRotationMode()
    local lat, vert
    if rot == 0 then     -- upright portrait
        lat, vert = x, y
    elseif rot == 1 then -- rotated clockwise
        lat, vert = y, -x
    elseif rot == 2 then -- upside down
        lat, vert = -x, -y
    else                 -- rotated counter-clockwise
        lat, vert = -y, x
    end
    local roll = math.deg(math.atan2(lat, math.sqrt(vert * vert + z * z)))
    local pitch = math.deg(math.atan2(vert, math.sqrt(lat * lat + z * z)))
    return roll, pitch, rot, x, y, z
end

function FlickTurn:_poll()
    -- Keep the loop alive no matter what a single sample does.
    UIManager:scheduleIn(self.poll_interval, self.poll_task)
    self.scheduled = true

    local roll, pitch, rot, ax, ay, az = self:_readOrientation()
    if not roll then return end

    local now = UIManager:getElapsedTimeSinceBoot()
    -- A big gap between polls means we just came back from standby (battery
    -- saver mode): the firm flick that woke the device is still in flight.
    -- Rebuild velocity state and open a grace window that waives the flick
    -- velocity gate, so that gesture can still fire on its return.
    if self.last_poll_time and time.to_number(now - self.last_poll_time) > 1 then
        logger.dbg("FlickTurn: standby gap, opening grace window")
        self.prev_roll = nil
        self.vel_ring = {}
        self.stable_count = 0
        self.excursion = nil
        self.grace_until = now + time.s(0.8)
    end
    self.last_poll_time = now

    -- Screen rotated: the reading frame changed, start over.
    if rot ~= self.last_rotation then
        self:_resetState()
        self.last_rotation = rot
        return
    end

    -- Low-passed gravity vector: real orientation changes survive the
    -- smoothing, the push-pull of sliding on a surface does not.
    if not self.filt_vec then
        self.filt_vec = { ax, ay, az }
    else
        local a = self.poll_interval / self.filter_tau
        local f = self.filt_vec
        f[1] = f[1] + a * (ax - f[1])
        f[2] = f[2] + a * (ay - f[2])
        f[3] = f[3] + a * (az - f[3])
    end

    if not self.prev_roll then
        self.prev_roll, self.prev_pitch = roll, pitch
        return
    end

    -- Orientation velocity as a vector rate in the roll/pitch plane, °/s.
    local dvr = roll - self.prev_roll
    local dvp = pitch - self.prev_pitch
    local vel = math.sqrt(dvr * dvr + dvp * dvp) / self.poll_interval
    self.prev_roll, self.prev_pitch = roll, pitch

    table.insert(self.vel_ring, vel)
    if #self.vel_ring > self.vel_window then
        table.remove(self.vel_ring, 1)
    end

    -- A steady stretch re-snaps the rest posture (only between gestures).
    if vel < self.stable_dps then
        self.stable_count = self.stable_count + 1
        if self.stable_count >= self.stable_samples and not self.excursion then
            self.rest_roll, self.rest_pitch = roll, pitch
            self.rest_vec = { self.filt_vec[1], self.filt_vec[2], self.filt_vec[3] }
        end
    else
        self.stable_count = 0
    end

    if not self.rest_roll then return end

    local dr = roll - self.rest_roll
    local dp = pitch - self.rest_pitch
    local mag = math.sqrt(dr * dr + dp * dp)

    if self.excursion then
        local exc = self.excursion
        if mag > exc.peak then
            exc.peak, exc.peak_dr, exc.peak_dp = mag, dr, dp
        end
        if self.rest_vec then
            local fa = vecAngle(self.filt_vec[1], self.filt_vec[2], self.filt_vec[3],
                self.rest_vec[1], self.rest_vec[2], self.rest_vec[3])
            if fa > exc.filt_rot then exc.filt_rot = fa end
        end
        if math.abs(dr) > self.guard_roll_deg
            or exc.peak >= self.guard_total_deg
            or time.to_number(now - exc.start) > self.return_window_s then
            -- Too far or too long out: a rotation or posture change.
            logger.dbg(string.format("FlickTurn: ABANDON peak=%.0f dr=%.0f dp=%.0f elapsed=%.2f",
                exc.peak, exc.peak_dr, exc.peak_dp, time.to_number(now - exc.start)))
            self.excursion = nil
        elseif mag <= exc.peak * 0.5 and mag <= self.trigger_deg * 0.7 then
            -- Came back: completed snap.
            self.excursion = nil
            if exc.flat and exc.filt_rot < self.flat_min_rot_deg then
                logger.dbg(string.format("FlickTurn: SHOVE-VETO filt_rot=%.0f", exc.filt_rot))
                return
            end
            -- Direction from the deviation vector at peak: the demonstrated
            -- forward snap dives lower-left, the back snap swings right.
            local ang = math.deg(math.atan2(exc.peak_dp, exc.peak_dr))
            local direction = (ang > -70 and ang < 110) and -1 or 1
            if self.invert then direction = -direction end
            local since_last = time.to_number(now - self.last_turn_time)
            if since_last >= self.cooldown_s then
                logger.dbg(string.format("FlickTurn: FIRE dir=%d peak=%.0f ang=%.0f dur=%.2f filt_rot=%.0f flat=%s",
                    direction, exc.peak, ang, time.to_number(now - exc.start),
                    exc.filt_rot, tostring(exc.flat)))
                self:_turn(direction)
                self.last_turn_time = now
            else
                logger.dbg(string.format("FlickTurn: COOLDOWN-BLOCK since=%.2f need=%.2f",
                    since_last, self.cooldown_s))
            end
        end
        return
    end

    if mag < self.trigger_deg then return end

    -- The return swing of a just-fired snap overshoots briefly; ignore it.
    if time.to_number(now - self.last_turn_time) < self.refractory_s then return end

    -- Only a *fast* motion opens an excursion — except right after a standby
    -- wake, when the motion that woke us predates our velocity history.
    local in_grace = self.grace_until and now < self.grace_until
    local peak_vel = 0
    for _, v in ipairs(self.vel_ring) do
        if v > peak_vel then peak_vel = v end
    end
    if peak_vel < self.flick_dps and not in_grace then return end

    local flat = false
    if self.rest_vec then
        local za = vecAngle(self.rest_vec[1], self.rest_vec[2], self.rest_vec[3], 0, 0, 1)
        flat = za < self.flat_thresh_deg or za > 180 - self.flat_thresh_deg
    end
    logger.dbg(string.format("FlickTurn: OPEN dr=%.0f dp=%.0f vel=%.0f", dr, dp, peak_vel))
    self.excursion = {
        start = now,
        peak = mag,
        peak_dr = dr,
        peak_dp = dp,
        filt_rot = 0,
        flat = flat,
    }
end

function FlickTurn:_turn(direction)
    local top_wg = UIManager:getTopmostVisibleWidget() or {}
    if top_wg.name ~= "ReaderUI" then return end
    self.ui:handleEvent(Event:new("GotoViewRel", direction))
    -- Count as activity for the autosuspend timer, so a long flick-only
    -- reading session doesn't get put to sleep mid-book.
    UIManager.event_hook:execute("InputEvent")
end

function FlickTurn:_toggle()
    self.enabled = not self.enabled
    G_reader_settings:saveSetting("flickturn_enabled", self.enabled)
    if self.enabled then
        self:_start()
    else
        self:_stop()
    end
    Notification:notify(self.enabled and _("Flick page turn is on")
        or _("Flick page turn is off"))
end

function FlickTurn:onCloseWidget()
    self:_stop()
end

function FlickTurn:onCloseDocument()
    self:_stop()
end

function FlickTurn:onSuspend()
    self:_stop()
end

function FlickTurn:onResume()
    self:_start()
end

function FlickTurn:onFlickTurnToggle()
    self:_toggle()
    return true
end

function FlickTurn:onDispatcherRegisterActions()
    Dispatcher:registerAction("flickturn_toggle", {
        category = "none",
        event = "FlickTurnToggle",
        title = _("Toggle flick page turn"),
        reader = true,
    })
end

function FlickTurn:addToMainMenu(menu_items)
    menu_items.flickturn = {
        sorting_hint = "navi",
        text = _("Flick to turn pages"),
        sub_item_table = {
            {
                text = _("Turn pages with a flick"),
                checked_func = function() return self.enabled end,
                enabled_func = function() return self:_supported() end,
                callback = function() self:_toggle() end,
            },
            {
                text_func = function()
                    return T(_("Snap angle: %1°"), self.trigger_deg)
                end,
                enabled_func = function() return self:_supported() end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local SpinWidget = require("ui/widget/spinwidget")
                    UIManager:show(SpinWidget:new{
                        title_text = _("Snap angle"),
                        info_text = _("How far the snap must swing, in degrees, before a page turns. Lower is more sensitive."),
                        value = self.trigger_deg,
                        value_min = 10,
                        value_max = 45,
                        value_step = 1,
                        value_hold_step = 5,
                        default_value = 22,
                        callback = function(spin)
                            self.trigger_deg = spin.value
                            G_reader_settings:saveSetting("flickturn_trigger_deg", spin.value)
                            touchmenu_instance:updateItems()
                        end,
                    })
                end,
            },
            {
                text_func = function()
                    return T(_("Cooldown: %1 s"), self.cooldown_s)
                end,
                enabled_func = function() return self:_supported() end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local SpinWidget = require("ui/widget/spinwidget")
                    UIManager:show(SpinWidget:new{
                        title_text = _("Cooldown"),
                        info_text = _("Minimum time between tilt page turns, in seconds."),
                        value = self.cooldown_s,
                        value_min = 0.3,
                        value_max = 5,
                        value_step = 0.1,
                        value_hold_step = 1,
                        precision = "%.1f",
                        default_value = 0.6,
                        callback = function(spin)
                            self.cooldown_s = spin.value
                            G_reader_settings:saveSetting("flickturn_cooldown_s", spin.value)
                            touchmenu_instance:updateItems()
                        end,
                    })
                end,
            },
            {
                text = _("Battery saver"),
                help_text = _("Let the device enter deep standby between page turns, like it does without this plugin. Saves battery, but while the device is in standby only a firm flick will wake it and turn the page — gentle flicks may be missed until you touch the screen or flick harder."),
                checked_func = function() return self.battery_saver end,
                enabled_func = function() return self:_supported() end,
                callback = function()
                    self.battery_saver = not self.battery_saver
                    G_reader_settings:saveSetting("flickturn_battery_saver", self.battery_saver)
                    -- Apply the standby policy live.
                    if self.battery_saver then
                        if self.standby_prevented then
                            UIManager:allowStandby()
                            self.standby_prevented = false
                        end
                    elseif self.enabled and not self.standby_prevented then
                        UIManager:preventStandby()
                        self.standby_prevented = true
                    end
                end,
            },
            {
                text = _("Invert flick direction"),
                checked_func = function() return self.invert end,
                enabled_func = function() return self:_supported() end,
                callback = function()
                    self.invert = not self.invert
                    G_reader_settings:saveSetting("flickturn_invert_direction", self.invert)
                end,
            },
        },
    }
    if not self:_supported() then
        menu_items.flickturn.help_text = _("No supported accelerometer was found on this device.")
    end
end

return FlickTurn
