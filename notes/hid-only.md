# Can iRemote read the Siri Remote through IOHIDManager alone?

Tested 2026-11-30 on a Siri Remote A1962 (PID `0x026D`) paired to macOS 26 as "iRemote", with the HID probe build from this branch (bundle ID ending in `.hidprobe`, which never starts PacketLogger). The normal iRemote build was running at the same time with PacketLogger and Apple's Bluetooth logging profile, so both apps saw the same presses: wake, MENU twice, a touchpad slide, and Siri held for 3.6 s while saying "testing one two three".

## Answer

| | Over HID alone? | How |
|---|---|---|
| Buttons | **Yes** | Consumer interface `0x000C/0x0001`, input report ID `0xFA`, 1 byte |
| Touchpad position | **No** | Only the click bit arrives, no X, Y or pressure |
| Voice | **No** | One 1-byte report per voice frame, the Opus payload is dropped |
| Input Monitoring | **Not needed** | All 8 interfaces opened with Input Monitoring denied |

So the Bluetooth logging profile, PacketLogger, the root capture helper and the sudoers entry are still required for dictation and the touchpad. Buttons don't need any of them.

## What macOS exposes

The remote shows up as 8 HID interfaces. macOS appends a 208-byte feature report `0xFF` to every one of them (that is the path iRemote's `0x98` stream request already writes through).

| Interface | Input reports declared | Reports during the test |
|---|---|---|
| `0x000C/0x0001` Consumer Control | `0xFA`, 1 byte | all of them |
| `0x000C/0x0109` | `0x01`, 1 byte | none |
| `0x000C/0x0004` | `0xFF`, 208 bytes | none |
| `0x000D/0x0001` Digitizer | `0xFF`, 208 bytes | none |
| `0xFF00/0x000B` vendor | `0xFF`, 208 bytes | none |
| `0xFF00/0x0010` vendor | `0x01` 24 bytes, `0x02` 48 bytes | none |
| `0x0020/0x0042` Sensor | `0xFF`, 208 bytes | none |
| `0x0020/0x00E0` Sensor | `0xFF`, 208 bytes | none |

Report `0xFA` is a bitmap in this order (low bit first): Consumer `0x60`, Volume +, Volume −, Play/Pause, Consumer `0x04` (Siri), Generic Desktop `0x86` (MENU), Consumer `0x30`, Consumer `0x80` (touchpad click). The values match the button byte PacketLogger sees on ATT handle `0x0023`: `0x20` MENU, `0x10` Siri, `0x80` click. The report buffer starts with the report ID, so a MENU press reads `fa 20`.

## Why voice and touchpad are missing

macOS does receive every handle `0x0023` notification, but it hands IOHIDManager only byte 1 of each one, as report `0xFA`:

- While the finger was on the touchpad, `0xFA` arrived up to 61 times a second with value `0x00`. That is the touchpad notification rate, with only the flags byte left.
- During the Siri hold (13:44:49.52 to 13:44:53.09) it arrived 176 times with `0x10`, then 52 more times with `0x00` in the second after release. That is 228 reports. The PacketLogger app counted 226 Opus frames for the same utterance and transcribed it as "Testing, one, two, three."

One report per voice frame, each one byte long. No interface produced a report longer than 2 bytes, so there is nothing for `RemotePklgVoiceMonitor.voiceFrame(fromNotification:)` to decode. The probe's feed into the decoder (`RemoteDictationService.ingestVoiceFrame`) never fired.

## Small change that is possible now

MENU already arrives over HID as Generic Desktop `0x86`, but `ButtonReportParser` returns nil for page `0x01`, so iRemote drops it and relies on the PacketLogger path for MENU. Mapping `0x86` to "Menu" and toggling the menu on its release, with a 0.5 s dedupe against the BLE `0x20` release (the same pattern `requestVoiceStream` uses), would keep MENU working after the profile lapses on day 3. The menu could then still show "Install Bluetooth Profile…". Siri and touchpad click already come through HID (`Cons 0x0004`, `Cons 0x0080`).

## Not tried

- Reading the 208-byte feature report `0xFF`, or writing to it to enable the `0xFF00/0x0010` reports (24 and 48 bytes, which look like a touch or motion report).
- Setting a report interval on the two sensor interfaces.

Even if one of these opens up the touchpad, the voice evidence points the other way: macOS consumes each voice notification and forwards only its button byte.

## Probe build

`AppDelegate.hidProbe` is true when the bundle ID ends in `.hidprobe`. In that mode the app skips PacketLogger and the profile monitor, logs every interface (report IDs, sizes, descriptor, `IOHIDDeviceOpen` result) and every raw input report to `$TMPDIR/iRemote-hid-probe.log`, and tries the handle `0x0023` layouts on each report. Build it with:

```
xcodebuild -project iRemote.xcodeproj -scheme iRemote -configuration Release \
  -derivedDataPath <dir> PRODUCT_BUNDLE_IDENTIFIER=io.github.jono-shaw.iRemote.hidprobe build
```

A normal build behaves as before. The PacketLogger path now shares `RemotePklgVoiceMonitor.decode(notification:)` with the probe; that refactor compiles but hasn't been run against a live capture on this branch.
