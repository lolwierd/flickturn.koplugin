# flickturn.koplugin — agent notes

## Layout

- `main.lua` — the whole plugin: sysfs accelerometer polling, the
  excursion/state-machine detector, KOReader menu + Dispatcher wiring.
- `_meta.lua` — plugin name/description metadata KOReader reads to list it.
- `README.md` — user-facing explanation and install instructions.
- No build step, no dependencies beyond what KOReader's frontend already
  provides (`device`, `dispatcher`, `ui/event`, `ui/uimanager`,
  `ui/widget/container/widgetcontainer`, `logger`, `ui/time`, `gettext`,
  `ffi/util`).

## The one rule that matters: no logic changes without data

Every threshold in the `FlickTurn` class table at the top of `main.lua`
(`flick_dps`, `stable_dps`, `stable_samples`, `vel_window`,
`return_window_s`, `guard_roll_deg`, `guard_total_deg`, `refractory_s`,
`filter_tau`, `flat_thresh_deg`, `flat_min_rot_deg`) and the shape of the
excursion state machine itself came from labeled motion-capture sessions on
the actual device, not from guessing or from reading similar projects. Do
not change any of these values, the FSM structure, or the fire-on-return /
shove-rejection logic without new labeled capture data to justify it. If
something seems wrong, capture data and check before touching the numbers.
Packaging, menu text, comments, README/docs, settings-key names — all fair
game any time.

## Dev loop

Deploy just `main.lua` (fast iteration, no restart of the whole plugin dir
needed):

```
scp -i ~/.ssh/ed_exc_new -P 2222 -O main.lua root@192.168.29.145:/mnt/onboard/.adds/koreader/plugins/flickturn.koplugin/
```

Then restart KOReader on the device (this plugin can't hot-reload itself
since it wraps `Device.input.handleGyroEv` and holds standby prevention).

Read decision logs (requires KOReader's debug logging enabled in-app, since
the per-sample OPEN/FIRE/COOLDOWN-BLOCK/ABANDON/SHOVE-VETO lines are logged
via `logger.dbg`, not `logger.info`):

```
ssh -i ~/.ssh/ed_exc_new -p 2222 root@192.168.29.145 'grep FlickTurn /mnt/onboard/.adds/koreader/crash.log | tail -50'
```

Syntax-check any edit before deploying:

```
luajit -bl main.lua >/dev/null && luajit -bl _meta.lua >/dev/null
```

## Motion-capture recipe

To gather new labeled data (needed before touching any threshold):

1. On the device, run a shell loop that appends timestamped raw samples to a
   file at roughly the 20 Hz poll rate:

   ```
   while true; do
     echo "$(cut -d' ' -f1 /proc/uptime) $(cat /sys/class/input/input2/xyz)" >> /mnt/onboard/capture.log
     sleep 0.05
   done
   ```

   (Confirm the input number — `input2` here — still points at the `accel`
   device; it's found dynamically in `main.lua` via `findAccelSysfs()`
   precisely because it isn't guaranteed stable across kernel builds.)

2. Have the user perform labeled gestures (deliberate forward flicks, back
   flicks, screen rotations, shoves while flat, normal handling) while the
   loop runs, noting timestamps and labels out loud or in a second file.

3. Analyze offline: convert each `x y z` sample to
   `roll = atan2(x, sqrt(y² + z²))` and `pitch = atan2(y, sqrt(x² + z²))`
   (matching the frame conversion `_readOrientation()` does per rotation
   mode), then look at how roll/pitch/velocity evolve through each labeled
   gesture to see whether a threshold change is actually justified.

**Gotcha:** autostandby freezes SSH and any running shell loop within
seconds once the screen goes to sleep. The plugin itself holds standby off
while *enabled*, so either keep flickturn on during capture (accepting that
its own detector is also running) or otherwise keep the device awake
(e.g. plugged in with a script disabling standby, or just keep touching the
screen) for the duration of the capture.

## Reference

KOReader v2026.03 source (for frontend API shape — `LuaSettings`,
`WidgetContainer`, `Dispatcher`, etc.) is checked out at
`~/Downloads/koreader-kobo-v2026.03/koreader/`.
