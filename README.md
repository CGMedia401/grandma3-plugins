# GrandMA3 Plugins

Custom GrandMA3 onPC/console plugins for CG Media & Lites. Each folder
holds only the most recent version of that plugin.

## PluginTemplate
Starting point for any new plugin. Has the self-installing CG logo
pipeline and the CG-branded window chrome (titlebar + logo + close
button + a proven Stretch-content/Fixed-button DialogFrame layout)
already wired up, with clear TODO markers for the actual content.
Copy this folder, rename it, find/replace "PluginTemplate" throughout,
and build from there instead of starting from scratch. See the header
comment inside PluginTemplate.lua for the full instructions.

## GroupCleanupV4
Clears unused color-group layout items (Layout 2 "Color" and Layout 5
"Position Phaser") for groups you're not running that night. Custom UI
window with a CG-branded green (#00FF00) titlebar/logo and color-coded checkboxes
per group, both self-installing on first run via embedded base64
textures - copy the .lua anywhere and it deploys its own images, no
manual file copying per machine.

## SaveShowAs4
Prompts to rename the show before saving (pre-filled with the current
show name), then appends an HHMM timestamp and saves - to the current
drive (console/onPC) and, on top of that, to every USB stick plugged
in at save time. Same CG-branded green (#00FF00) window chrome and self-installing
logo pipeline as GroupCleanupV4.

## PixelGroupStoreV2
Selects a Strike M, JDC, or Pixel Line IP fixture's RGB and White
pixels, arranges each into a clean Selection Grid block, and stores
each into a named group - supports a single fixture or a `Thru` range
across multiple trusses, with per-fixture-type pixel addressing
profiles, an RGB/White orientation confirm step (with independent
invert X/Y), and green (#00FF00) CG-branded window chrome throughout, including a
custom swatch-colored group-picker popup.

## PixelGroupStoreV3
Copy of PixelGroupStoreV2 with: Rayzor Blade L support (188 CH mode -
RGB = `.1.1.1-6` + `.1.2.1-6` in one row, White = `.3.33-34` top row +
`.3.1-32` bottom row; 140/76/28 CH not set up yet), AIR then FLOOR
fixture prompts built into one Selection Grid (AIR on top, FLOOR below)
and stored into one group, and green (#00FF00) window chrome. Strike M,
JDC and Pixel Line IP behave exactly as in V2. V2 stays in the repo
until V3 has been proven on the console.

## DeleteHardValues
Scans every sequence/cue/cue-part for attribute values that are plain
hard values (not linked to a preset or recipe) and writes a plain-text
report. Scan/report only - does not delete anything yet.

## LumiNodeMonitor
Discovers Luminex LumiNode nodes on the show network, shows every DMX
port and its live source, and lets you change a port's label, protocol
and universe from grandMA3 (via the LumiNode web API). Light on the
node: one request at a time, port list re-read every 15 s, live signal
status only when you press "Check Signal". Window layout, discovery and
non-blocking HTTP adapted from Ian Peterson's Netron Monitor (CG copy).

---

House box colour is #00FF00 (RGBA `00FF00FF`) - it replaced the old
pink (`E628A0`). The colour entries are still named "Pink" inside the
older plugins; only the colour value changed.

All plugins use the two-file `.xml` (descriptor) + `.lua` (source) format -
import the `.xml` via Plugin Pool -> Import in GrandMA3.
