# flickturn.koplugin

Flick your Kobo to turn the page.

## How it works

The plugin polls the raw accelerometer at 20 Hz. On the Libra Colour that's a
Kionix KX122, and the vendor driver exposes an on-demand readout as a sysfs
`xyz` attribute under `/sys/class/input/inputN` (found by matching the input
device name against `accel`, so it survives the input number moving around
across kernel builds). No new kernel module, no polling library — just
reading a text file.

Each sample is converted to roll and pitch in the 2D plane that matters for
reading: roll is how far the left/right edge is tipped, pitch is how far the
top/bottom edge is tipped, both computed in whatever frame the current screen
rotation implies so the same physical gesture works in portrait or
landscape. A small state machine watches that plane for an *excursion*: the
orientation has to leave the resting posture fast (a real flick velocity, not
a slow tilt), swing past a trigger angle, and then come back — all inside a
short window. The deviation vector at the peak decides direction during normal
reading. When the resting posture is flat, the direction is latched when the
gesture first crosses the trigger angle; captured reclined gestures can arc
across the direction boundary later even though their initial intent is clear.
The detector continues tracking the peak for magnitude and safety checks.

The important design choice is **fire-on-return**, not fire-on-threshold.
Screen auto-rotations and posture changes (propping the reader up, rolling
over in bed) cross the same angles a flick would, but they don't snap back to
rest afterward, so the excursion just times out and gets abandoned instead of
firing. This is what makes the plugin usable at all — without it, every
deliberate rotation into landscape would also try to turn a page.

There's a second failure mode that pure angle-and-velocity can't catch:
sliding the device across a table or your lap produces the same rotation-like
signal as a flick if the device is resting flat, because linear acceleration
and gravity are indistinguishable to an accelerometer (the same reason a
plane's accelerometer can't tell you it's banking versus decelerating — the
equivalence principle, and also this plugin's fundamental limitation, since
it has no gyroscope to break the tie). To reject that, when the resting
posture is flat the plugin low-pass filters the gravity vector and requires
the *filtered* vector to show real sustained rotation before it'll fire — a
push-pull shove averages out, an actual tilt doesn't.

While enabled, the plugin calls `UIManager:preventStandby()` so the poll loop
doesn't get frozen by autostandby a few seconds after the last touch. This is
a real battery cost and the tradeoff for the feature — unless you turn on
**Battery saver**, which lets the device standby normally: the KX122's
hardware tilt interrupt is armed as a wakeup source, so a firm flick wakes
the device from standby and a post-wake grace window in the detector catches
the gesture that woke it. The cost of battery saver is that gentle flicks
performed while the device is already in standby are missed. The plugin also swallows
KOReader's own gyro-rotation events for a short window right after a page
turn fires, so an enthusiastic flick can't simultaneously flip the screen
orientation.

## Install

1. Copy `flickturn.koplugin/` into `.adds/koreader/plugins/` on the device.
2. Restart KOReader.
3. Open a book, go to the navigation/gesture menu, and enable "Flick to turn
   pages".

## Settings

- **Snap angle** — how far (in degrees) the flick has to swing before it
  counts. Lower is more sensitive, but more prone to firing on ordinary
  handling.
- **Cooldown** — minimum time between two flick-triggered page turns, so a
  single vigorous flick and its return swing can't double-fire.
- **Battery saver** — allow deep standby between page turns (stock power
  behavior). Saves battery; while the device is in standby only a firm flick
  will wake it and turn the page.
- **Invert flick direction** — swaps which way forward/back map to, for
  left-handed holds or personal preference.

## Supported devices

Built and tuned entirely on a **Kobo Libra Colour**. The detection logic
should work on any device whose accelerometer input device exposes a sysfs
`xyz` attribute in the same format, but the thresholds (trigger angle,
flick velocity, flat-rejection angle, etc.) were calibrated from motion
captures on that specific hardware and may need retuning elsewhere. If no
matching accelerometer is found, the plugin disables itself gracefully — the
menu entry stays visible but shows a "no supported accelerometer" note
instead of crashing or silently doing nothing.
