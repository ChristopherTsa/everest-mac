# How the Everest Max is driven

Technical notes behind the app. Everything here comes from disassembling and
decompiling Base Camp 1.9.10 (`SDKDLL.dll`, `BaseCamp.UI.dll`,
`BaseCamp.Service.exe`) for interoperability, cross-checked against the
community [BaseCamp-Linux](https://github.com/ramisotti13-eng/BaseCamp-Linux)
protocol notes and verified on a real Everest Max (UK-ISO, firmware 57).

> **Warning.** The commands that send pictures use the same mechanism as the
> firmware update. Do not experiment with their arguments: a wrong sector or
> target can ruin a keyboard. The flows below are the ones Base Camp itself
> uses. For the same reason the app only opens a keyboard that reports
> firmware 57 (`11 00` reply, byte 4 = `0x57`) — see `Keyboard.init`.

## Transport

- Vendor HID interface (usage page `0xFF00`, USB interface 3), 64-byte packets.
- Commands and events travel as unnumbered output/input reports on the
  interrupt pair: first byte `0x11` for queries and display settings,
  `0x12`/`0x13`/`0x14`/`0x17` for flash, picture-reset, RGB and action writes,
  `0x01` for key and display-key events.
- Pictures travel as HID **feature reports** (`aa 55 …`), one 64-byte report
  per step, each answered by a `GET_REPORT`.
- Useful queries: `11 00` (firmware info: byte 4 = version, byte 10 = active
  profile, byte 11 = active lighting slot), `11 12` (byte 4 = layout code),
  `11 14` (state: display mode, what is attached).
- Composite firmware versions (`keyboard.dock.numpad`, e.g. `57.24.20`, as shown
  by Base Camp `HomeController` via `GetDevAppVer` + `GetSubDeviceInfo(0/1)`):
  each module answers feature report `aa 55 80 00` with
  `aa 55 80 fa <vid LE> <pid LE> <fw LE> <boot LE>` (BCD-like hex: `0x57` =
  `57`). Select a sub-device first with `aa 55 21 <target>` (`1` = Media Dock
  `060b:7a1f`, `2` = Numpad `060b:7a20`) and deselect with `aa 55 21 00`
  afterwards (never run while a picture upload is active).
- D1–D4 presses: byte 42 of a `01` report (`0x02`, `0x04`, `0x08`, `0x10`).
- The keyboard sends every answer to **every program that has the HID device
  open** (the daemon's keep-alives included), so the next packet received is
  not necessarily the answer to your query: match it on `11 <command>`.
- It has a single command buffer: queries sent back to back are answered only
  for the last one. Send one, wait for its answer, then the next.

## Lighting

### Built-in effects

Static, Wave, Tornado, Breathing, Reactive, Matrix, Yeti and Off run in the
keyboard's firmware. `BaseCamp.UI.dll` builds an `EffData` / `BlockData`
struct and `SDKDLL.dll` normalises it and sends `14 2C` + the struct.

- Each effect has its own slot in the active profile, so applying one is
  `SwitchProfile(profile, slot)` (`14 00 00 00 <profile> <slot>`) → effect
  packet → `SaveFlash(slot)` (`13 55 00 00 <slot>`).
  Slots: Static 0, Wave 1, Tornado 2, Breathing 3, Reactive 4, Matrix 5,
  Custom 6, Yeti 7, Off 8. Effect ids: 0x00, 0x04, 0x07, 0x01, 0x03, 0x09, 0x0A,
  0x06, 0x0C.
- Speed is one of five hardware steps per effect (UI thresholds ≤12, ≤37, ≤62,
  ≤87, above): wave/tornado 10→6, breathing/reactive 5→0, matrix 20→0, yeti
  10→0 (smaller = faster).
- A dual-colour wave is sent as four gradient stops (c1 c2 c1 c2 at
  25/50/75/100 %); the firmware also accepts four arbitrary stops.
- Tornado direction: 9 clockwise, 10 anticlockwise. Wave direction: 0 right,
  2 down, 4 left, 6 up.

### Custom ("Mac-rendered") mode

`SwitchProfile(profile, 6)` then `14 2C 0A …` enables the custom slot. Colours
go as 8 packets of 19 keys (`14 2C 00 01 <ix> …`, 126 used of 152 slots) and 3
packets of side-strip LEDs (`14 2D 0A …`, 45 LEDs), then every key is bound to
the static slot (`14 A0 <0–2> 01`). The app streams only the packets that
changed, ~21 fps. `13 55 00 00 06` saves the current picture into the custom
slot.

### LED map

Key LED index = `column × 9 + row`. The side strips are matrix ids 126–170 in
Base Camp (side index = id − 126): main board top 13 14 15 7 6 5 4 3 2 1 0,
bottom 20…30 12, left 16–19, right 9 8 10 11; numpad top 44 43 42, bottom
35 36 37, left 31–34, right 41 40 39 38.

## Layouts

The firmware reports the layout in the reply to `11 12` (byte 4, SDKDLL's
`GetFWLayout`). Base Camp maps 4 → UK, 5 → French, 3 → German, 8 → Italian,
11 → Nordic, 15 → Spanish, 12 → Portuguese, 13 → Hebrew, 22 → Korean, 17 or
anything else → US.

Two physical shapes: ANSI (US, Hebrew, Korean) and ISO (the rest). LED indices
do not change with the language, only the shape: ANSI has `\` (LED 119) at the
end of the QWERTY row and a wide Enter (120); ISO has the tall Enter (120), `#`
(111) and the extra key beside Z (13). Keycap text comes from Base Camp's
`GetEverestKeys_*` tables (`Sources/everest/LayoutLegends.swift`). Those tables
index three keys on the F1/F11/F12 LEDs in the German, Italian, Nordic and
Spanish cases; they are moved to the LEDs of the keys they print (1, 100, 109).

Only the UK layout has been verified on hardware.

## Profiles

Base Camp's Everest profiles map 1:1 onto the five hardware profiles
(`Profile.Id` = `FWInfo.currentlyProfileIndex`). Lighting, key remaps and the
D1–D4 pictures are stored per profile in the keyboard; Base Camp can link a
profile to a program (`LaunchPadExe`). The app adds, per profile: D1–D4
actions, a dial mode, and linked apps (switching when the front app changes).
Pictures are addressed `… 02 <profile> <key 0–3>`; reset is `13 42 00 00`
followed by one key bitmap per profile.

Checked on an Everest Max, firmware 57 (2026-11-29), against Base Camp 1.9.8
decompiled (ILSpy for the C#, Ghidra for `SDKDLL.dll`):

- **The dial's profile list** is FW_EXTEND_INFO `byMMDockShowProfile`
  (`11 14` bytes 15–19): one byte per profile, `0n` listed, `1n` hidden
  (factory `01 12 13 14 15`). A profile the list hides is not kept: the
  keyboard drops back to profile 1. Base Camp compacts the list (listed first)
  and `SetExtendInfo` rejects a zero or two bytes with the same low nibble; the
  app writes it positionally.
- **New profile** (Base Camp `ProfileOperations`): list it, `SwitchProfile(id,
  slot)`, `ResetFlash(false)` = `13 40 00 00 00` (`01` is the factory reset of
  the whole keyboard), then **every lighting slot** — SwitchProfile(id, slot),
  the effect, `SaveFlash(slot)` for slots 0–8, Custom (6) included. A slot left
  unwritten is refused later and the keyboard falls back to profile 1. Never
  run it from two processes at once: that wiped every profile.
- **D-key actions** are SDKDLL `SetLaunchContent`: `17 <key id> <len> 00
  <type> <data>`, key ids D1 `0xAA`, D2 `0xAB`, D3 `0xAC`, D4 `0xAD` (Base
  Camp DLLKeyId 170–173). A key keeps its factory function — and shows that
  function's built-in icon instead of an uploaded picture — until it gets
  launch content of its own. `12 08 00 01 <b>` is `SetSyncAcrossProfiles`, not
  a slot select.

## Display keys (D1–D4) and the dial: pictures

Pictures are RGB565 little-endian: 72×72 for a key (10,368 bytes), 240×204 for
the dial (97,920 bytes). The sequence is SDKDLL's `StartPicUpdate`, checked in
the disassembly:

1. `aa 55 21 04` (select the display keys; `03` = dial), answered `aa 55 21 fa`;
2. `aa 55 22 00`, answered `aa 55 22 fa <target>`;
3. compute the 16-bit wrapping byte sum (`checksum`). If `checksum == 0`
   (e.g. a solid-black image), increment a byte by 1 (`image[0] += 1`,
   `checksum = 1`), as SDKDLL (`FUN_1000cfc0`) does — the firmware treats a
   zero checksum as "no custom image" and keeps showing the factory icon;
4. the descriptor
   `aa 55 10 <size:3 LE> <checksum:2 LE> 00 00 02 <profile> <key 0–3>`,
   **re-sent on every `aa 55 10 fb` ("busy") answer** (~230 ms cycle) until the
   keyboard answers `aa 55 10 fa` — it erases the old picture itself meanwhile
   (`fe` means the request was rejected);
5. 64-byte chunks (1 ms before `GET_REPORT`, 2 ms after, or 0 ms on fast-ACK
   `fc`), each answered `aa 55 10 fa <bytes received so far:3 LE>`. On `fb` the
   same chunk is re-sent with backoff. On the **last chunk**, wait for the
   flash commit (~610 ms for a key, ~1.2 s for the dial): the final answer
   echoes `<checksum:2 LE>` at offsets 7–8 and `fa` at offset 9 (`fe` is an
   error). If the chunk transfer fails, SDKDLL sends `1d 00` (`FUN_1000a1c0`)
   and retries once.

On firmware 57 a key picture takes only a few seconds (mostly the firmware's
flash erase/commit). There is **no host-side erase**:
`aa 55 21 xx` only selects a target. (An earlier version of this tool issued
`21 01…08` "erase sessions" copied from an old capture; they were slow, and
the keyboard rejected targets 5 and above.) Firmware older than 57 writes one
chunk per ~10 s, which makes a picture take half an hour — update the firmware
first (Mountain's `Mountain_Everest_57.24.20` package).

The keyboard also stores a Windows-style shortcut per D key in flash (`Win+1…`
becomes ⌘1… on a Mac). A picture reset brings the factory ones back, so the app
overwrites them with a no-op action (`17 <key id> 02 00 04 :`, key ids
`0xAA`–`0xAD`, see Profiles), which also arms the key events.

## If the flash gets wedged

An interrupted picture transfer leaves the keyboard expecting more data: every
later feature report is eaten as a chunk and the normal channel answers
`ff aa`. `everest recover` (SDK device reset `aa 55 7f` + picture resets)
clears most cases. Otherwise unplug and replug the keyboard — nothing is lost,
the previous pictures and settings stay in flash.

The upload commands run a transfer they started to the end, or fail before
the first chunk is accepted, which leaves the keyboard untouched.

## Dial display

`11 14` with the write flag switches the dial menu (it must echo the device's
own bytes 7–9 of the state report): image 0x01, clock 0x11, volume 0x71, CPU
0x91, GPU 0xA1, disk 0xB1, network 0xC1, RAM 0xD1, APM 0xE1. Metrics are
`11 81 <index> 00 <value>` (0 CPU, 1 GPU, 2 disk, 3 network MB/s, 4 RAM) and
`11 83 00 00 <level>` for the volume. The clock is `11 80 00 00 01`,
`11 84 00 00`, then `11 84 00 01 00 00 MM DD HH MM SS style`. The dial's *Custom*
menu entry (bit 7 of the menu mask) makes the media-dock buttons run functions
assigned in Base Camp instead of the media keys; this app does not use it.

Byte 6 (`byMMDockMenuIndex`) is the menu the dial is on (volume 0x41,
brightness 0x51, CPU 0x61, GPU 0x62, disk 0x63, network 0x64, RAM 0x65, APM
0x71). Base Camp sends the volume only while the index is 0x41 and each metric
only while its own index is shown. Mode writes change the display nibble only
and keep byte 6 as read.

The dial's Volume menu counts its readout in steps of 2 and sends a plain
consumer volume key per notch; macOS moves 1/16 per key. While the index is
0x41 the daemon takes the volume keys (event tap, `DialVolume.swift`) and
moves the Mac's volume by 2 %: it sets the volume one 1/64 step short and
posts a Shift-Option volume key so that macOS takes the last fine step and
shows its own volume HUD (a Core Audio write alone shows none).

The Brightness menu (`0x51`) steps the active effect's `byLightness` in 25 %
increments (`0`, `25`, `50`, `75`, `100`). Base Camp Windows (`MessageHandler`
on dial key `107` while `byMMDockMenuIndex == 0x51`, and on `Fn + ↑/↓` keys
`177`/`178`) calls `ChangeEverestBrightness`, which queries `11 00`,
`GetProfileEffectTable` (`11 01 00 00 02`: two replies with byte 6 = `1`, `0`
carrying six 9-byte effect-id tables then six active slots for profiles 1–5)
and `GetEffectContent` (`11 01 00 01 <profile> <slot>`, `EffData` from byte 6,
`byLightness` at byte 9), then updates its database and UI slider
(`EverestBrightnessChanged` / `IsRefreshEverestEffect`) without masking bit 7.

On the full **`57.24.20`** firmware (keyboard `57`, Media Dock `24`, Numpad
`20`), the Brightness menu displays and steps cleanly with no host required.
On a mismatched **`57.22.18`** setup (keyboard updated to `57` while the Media
Dock stayed on `22`), the dock's Brightness menu writes `0x80 | percent`
(`80 99 b2 cb e4`) into `byLightness`, which causes 8-bit LED colour overflow
(shifting keys toward cyan/green), stalls dial turns at `0x80`, and makes the
dial's Brightness bar alternate between the level and `100` even with no host
attached; updating all attached modules to `57.24.20` with Mountain's Windows
updater resolves all three issues.

## Display brightness (dial and D1–D4)

The `11 14` reply / write (SDKDLL `GetExtendInfo` / `SetExtendInfo`) carries,
at bytes 23–32, five (dial, numpad) display brightness pairs, one per lighting
slot: `00` = follow the lighting brightness, `80 | v` = fixed v % (rounded to
0/25/50/75/100). Base Camp writes `80 80` when a profile's lighting is Off.
Other fields of the block, from Base Camp's struct: byte 5 (`byMMDockShowMenu`)
is the visible-menu bitmask (bit 0 Clock, 1 Profile, 2 Lighting, 3 Volume, 4
Brightness, 5 PC Info, 6 APM, 7 Custom; zero is rejected by SDKDLL), bytes 7–9
are the dial menu accent colour (`MMDockColor`, RGB), byte 10 is the display /
screensaver nibble (high nibble) plus "turn off" (bit 1) and "screensaver" (bit 0)
enables (`modeWrite` preserves both low bits via `p[10] & 0x0F`), bytes 11–12
and 13–14 are the screensaver and auto turn-off delays in seconds (LE, 1–1800),
and byte 22 (`byMMDockDBClick`) is the double-click speed (`0–200`).

Night mode writes the dial mode switch above (on the mode the keyboard
reports) with `80` in those ten bytes, reads the block back until it shows
them, and puts `00` back in the morning. Bytes 4 (`byMMDockPlug`) and 20
(`byNumpadPlug`) are attached-side bitmasks (`0x01` right, `0x02` left) and
must be echoed verbatim as reported by the keyboard — forcing them to another
value causes the firmware to ignore brightness changes on that module
(verified on hardware). Any mode switch also writes `00` there, so it puts
the screens back on. The
keyboard takes up to a few seconds to apply a settings write and drops a
command sent meanwhile; it also re-applies the key lighting, so at night the
screens are dimmed first and the lighting switched to its Off slot (8) last,
checked by reading the active slot back (`11 00`, byte 11).

## Hardware settings (12 06–12 09)

Persistent keyboard settings use command `0x12`: reads send `12 <sub> 00 00`
(reply byte 4 = value), and writes send `12 <sub> 00 01 <value>`.

- `12 06` (`GetGameMode` / `SetGameMode`): bitmask of key combinations disabled
  while Game Mode is active (`0x01` Shift+Tab, `0x02` Alt+F4, `0x04` Win/Cmd,
  `0x08` Alt+Tab).
- `12 07` (`GetIndicatorLed` / `SetIndicatorLed`): `0`/`1`, toggles the
  under-switch indicator LEDs for Caps Lock, Num Lock, and Scroll Lock.
- `12 08` (`GetSyncAcrossProfiles` / `SetSyncAcrossProfiles`): `0`/`1`, applies
  subsequent lighting and hardware setting writes across all five profiles
  (the app resets it to `0` immediately after each synced write).
- `12 09` (`GetGameModeStatus` / `SetGameModeStatus`): `0`/`1`, active state of
  Game Mode (mirrors `Fn + Pause` and the HUD `G` indicator).
