# Dell S3225QC over DDC/CI

Read-only probe on 2026-12-04: MacBook Pro M5 (macOS 27) on USB-C (DP Alt Mode), PS5 Pro on HDMI,
monitor on the USB-C input, OSD in the Standard preset. Tool: `tools/ddc-probe` (sends only Get VCP
Feature and Capabilities Request, never Set VCP Feature).

```sh
swiftc -O -import-objc-header tools/ddc-probe/bridge.h tools/ddc-probe/probe.swift -o /tmp/ddc-probe
/tmp/ddc-probe caps        # capabilities string
/tmp/ddc-probe get 60 d6   # read single codes
/tmp/ddc-probe scan        # read 0x00–0xFF except write-only codes
```

## Capabilities string

```
(prot(monitor)type(LCD)model(S3225QC)cmds(01 02 03 07 0C E3 F3)vcp(02 04 05 08 10 12 14(01 05 08 0B 0C)
16 18 1A 52 60(1B 11 ) 62(FF FE) 63(FF FE F1 F2 ) 69(20 22 23 24 21 2F) 87 94(03 04) AC AE B2 B6 C6(01)
C8 C9 CA CC(02 0A 03 04 0E 09 0D 06 ) D6(01 04 05) DC(00 03 05 ) DF E0(03) E2(00 02 22 20 21 0E 12 0B 1A
1B 3D 14 27 23 24 30 3A 31 40 3E 3F ) E3 E5 E8 E9(00 01 02 21 22 24 29 2A 2D 2E ) EA(FE FC F800 F801 F6 )
F0(09 0A A1 0F 10 11 31 32 34 36 39 3A 3D 3E 3F ) F1 F2 FD)mswhql(1)asset_eep(40)mccs_ver(2.1))
```

The monitor answers a Get for every code, including ones it does not have: those come back as
`cur=0 max=0xFFFF` with result "no error". Only the capabilities string tells which codes are real.

## Standard MCCS codes (decoded)

| Code | Meaning | Values seen / allowed |
|------|---------|-----------------------|
| 10 | Brightness | 73 / 100 |
| 12 | Contrast | 75 / 100 |
| 14 | Color preset | 05 = 6500K now; 01 sRGB, 05 6500K, 08 9300K, 0B User 1, 0C User 2 |
| 16 18 1A | Red / green / blue gain | 100 / 100 each |
| 52 | Active control (last changed code) | 0x10 |
| 60 | Input source | 0x1B = USB-C (now), 0x11 = HDMI |
| 62 | Speaker volume | 30 / 100 |
| 87 | Sharpness | 50 / 100 |
| 8D | Audio mute | 1 (MCCS: 1 = muted, 2 = unmuted) |
| AA | Screen orientation | 1 (0°) |
| AC | Horizontal frequency | 0x04_1EB0 = 270 kHz |
| AE | Vertical frequency | 11990 = 119.90 Hz |
| B6 | Display technology | 6 = OLED |
| C0 | Display usage time | 11 hours |
| C8 | Display controller | 0x09 = Realtek |
| C9 | Firmware level | 0x4103 |
| CA | OSD | 2 = enabled |
| CC | OSD language | 02 = English |
| D6 | Power mode | 01 = on now; allowed 01 on, 04 standby (DPM off), 05 power off |
| DC | Display mode | 00 now; allowed 00, 03, 05 |
| DF | MCCS version | 2.1 |

## Dell vendor codes (not decoded yet)

| Code | Now | Allowed | Best guess |
|------|-----|---------|------------|
| E2 | 00 | 21 values (00 02 0B 0E 12 14 1A 1B 20–24 27 30 31 3A 3D–40) | Preset mode incl. Creator / Smart HDR (other Dells change E2 with the preset) |
| E8 | 0x11 | — | PIP/PBP second source (HDMI) |
| E9 | 00 | 00 01 02 21 22 24 29 2A 2D 2E | PIP/PBP layout, 00 = off |
| FD | 99 | — | unknown |
| F1 | 0x609A | — | unknown |
| 69 | 0x20 | 20 21 22 23 24 2F | unknown (audio?) |
| 94 | 03 | 03 04 | unknown |
| E0 E3 E5 EA F0 F2 | — | see string | unknown |

Dell does not publish these codes. To decode one, change a single OSD setting by hand and re-read
the codes (`scan`) before and after.

## Write tests (2026-12-04, `tools/ddc-probe/ddc-test.swift`)

Both tests were run twice and confirmed on the screen. The test tool can write only
`60 = 0x11 / 0x1B` and `D6 = 04 / 01`; MonitorControl was quit during the runs.

- **Input switch works both ways from the Mac.** `60 = 0x11` → the read value became `0x1B11`
  (low byte = active input, HDMI) and stayed there; `60 = 0x1B` sent while HDMI was shown brought
  it back to `0x1B1B`. macOS kept seeing the Dell the whole time (2 online displays, DDC service
  present), so windows do not move.
- **Standby and wake work.** `D6 = 04` → read `0x0004` for 8 s with the Mac still sending video;
  `D6 = 01` → back to `0x0001`. macOS still saw the display during standby, so it does not know the
  screen is dark (the cursor can move onto it).
- The first read right after a write sometimes gets no reply; retry after ~1 s.
- `D6 = 05` (power off) was not tried: it is likely the same as the power button.

## Dell quirks found while building the menu switch (2026-12-04)

- `D6 = 04` sent while the monitor shows HDMI (no signal) is not held: D6 reads 4 for ~2 s, then 1, and
  the standby can come back later, after switching back to USB-C. On HDMI without signal the monitor
  also goes to standby by itself ~30 s after the switch. So "Off" from another input first selects the
  Mac's input (high byte of the `60` reply, 0x1B here) and sends standby 4 s later.
- An input change sent right after `D6 = 01` is ignored; the menu waits 3 s after the wake-up.
- A plain HDMI → USB-C round trip without standby leaves the power state alone.

## Hidden from macOS while away (2026-12-08)

HDMI and Off in the menu also hide the display from macOS with the private
`CGSConfigureDisplayEnabled(config, id, false)` (the call BetterDisplay uses for "Disconnect"), so windows move to
the MacBook; USB-C shows it again and macOS puts the windows back where they were. Found while testing:

- DDC keeps working while the display is hidden: the `DCPAVServiceProxy` stays, reads and writes go through.
- When the Mac stops sending video on USB-C, the Dell switches to HDMI by itself and stays there after the
  display is shown again, so USB-C is selected explicitly ~2 s after showing it.
- `D6 = 04` sent before hiding holds (read 4 after 26 s); Off from HDMI while hidden (USB-C first, standby 4 s
  later) holds too.
- `.forAppOnly` does not undo the hiding when the process exits, so the app shows hidden displays again on quit
  and on launch (IDs in `forkHiddenDisplays`, for a crash).
- The display keeps its ID (3) and its place in the arrangement after being shown again.

### On HDMI with the PS5 (2026-12-08)

- With the PS5 on HDMI (`AE` = 5990, 59.90 Hz) the Dell was in another preset (`E2` = 0x27, USB-C: 00):
  `10` reads 0 and ignores writes (sent twice, read back 0), the brightness lock of an HDR preset; the real
  value is not available over DDC. So a hidden display gets a brightness slider only when the monitor reports a
  brightness above 0 on menu open, and every write is read back a second later (the slider goes back to what
  the monitor kept).
- `62` (volume) takes writes on HDMI (1 → 2 → 1 read back).
- The sliders of a hidden display use the monitor's live values and write DDC only; the values saved for
  the Mac's input (combined brightness scale with software dimming) are left alone.
- A display shown to macOS while it shows another input (after a relaunch, or switched with its own buttons)
  is hidden by the app: 4 s after launch, on menu open and in the 5-minute input check. Otherwise its normal
  sliders show and change the values saved for the Mac's input while the monitor shows the console.

## Settings keyed by the serial number (2026-12-10)

After a Mac restart the Dell came back as display ID 2 instead of 3. Upstream MonitorControl keys every
setting by `(<name><vendor><model>@<display ID>)`, so the fork lost the brightness cap (73), the OLED use
counter and the rest. Now a display with a unique EDID serial number is keyed by
`(<name><vendor><model>#<serial>)` (the Dell: `#809059667`). On first launch `Display.carryOverPrefs`
copies the values saved under every old ID: the current ID wins, older ones fill the gaps, the OLED use
counter is summed, the last-lit time is the latest. Old keys are left in place; the
`forkPrefsBySerial…` flag stops a second carry-over. Two identical monitors with the same serial keep the
old ID-based key.

## Hidden for good after choosing USB-C with the PS5 on (2026-12-11)

USB-C chosen in the menu while the Dell was hidden on HDMI and the PS5 was on: the Dell came back,
macOS set up the link (two reconfigurations about 10 and 17 s later), the Dell lost the Mac's signal for a
moment, went looking and stayed on the PS5's HDMI. 19 s after the click the rebuilt menu read input 11
and hid the Dell again. In the same pass `hiddenDisplays()` checked DisplayManager's list, which still held
the Dell until the next reconfiguration, and dropped it from the hidden list: the app forgot it, quitting
did not show it again, and macOS had no Dell until `CGSConfigureDisplayEnabled(…, true)` by hand.

Fixes: `hiddenDisplays()` asks `CGGetOnlineDisplayList` and keeps a display that was hidden in the last
seconds; after this Mac's input is chosen for a hidden display the app reads the input every 5 s for 50 s,
asks for USB-C again whenever the Dell is elsewhere, and does not hide it meanwhile.
