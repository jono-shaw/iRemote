# Changelog

All notable changes to iRemote will be documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [1.0.1] — 2026-11-30

### Security

- **The capture helper could be used to get root without a password.** The helper that runs PacketLogger as root (installed with a NOPASSWD sudoers entry) checked its folder argument only by prefix, so a path such as `/tmp/iremote-window-x/../../usr/local/bin` passed, and `stop` then ran `chown -R` on it as root. It also ran whichever PacketLogger iRemote found, including one in `~/Downloads` that the user's account can overwrite. Any program running as the user could use either to run code as root. Helper version 2:
  - accepts only `/tmp/iremote-<kind>-<id>` folders, one level deep, letters, digits and hyphens only;
  - takes ownership of the folder while PacketLogger writes to it, never runs `chown -R`, and hands back only the two files it wrote;
  - trusts the pid file only inside a folder it owns, and only signals a process that is PacketLogger;
  - runs a root-owned copy of PacketLogger in `/Library/PrivilegedHelperTools/iremote-packetlogger/`, made at install time and checked against Apple's signature;
  - lives at `/Library/PrivilegedHelperTools/iremote-capture-helper` (the old `/usr/local/bin` copy is removed), checks the new sudoers entry before putting it in place, and leaves the capture readable only by your account.
  Existing installs are replaced the next time iRemote starts capturing, which asks for your admin password once.

### Documentation

- Setup now says to run `brew install whisper-cpp opus`. iRemote compiles its Opus decoder against libopus on first use, and `whisper-cpp` doesn't depend on it, so on a Mac without it dictation produced no text.
- Gatekeeper: on macOS 15 and later, right-click → Open no longer opens an app that isn't notarized. The README now describes System Settings → Privacy & Security → Open Anyway.
- The README describes the admin-password prompt and what the helper installs; PRIVACY.md lists the new paths and the uninstall commands.
- Apple's Bluetooth Logging Profile removes itself 3 days after it is installed (its consent text and `DurationUntilRemoval` say so). The README now says this and how to reinstall it, and PRIVACY.md quotes what Apple says the profile does and doesn't log, replacing an earlier line that said keyboard traffic is captured.

### Changed

- **MENU works without the Bluetooth Logging Profile.** iRemote now also reads MENU from macOS's HID stack, where the 1st-gen remote reports it as Generic Desktop `0x86` in its consumer report. The menu still opens after Apple's profile expires, so you can reinstall the profile from it. With the profile installed, the HID and Bluetooth copies of a press toggle the menu once. HID button reports are now also handled while the menu is open.

### Fixed

- **Voice never starting on the Siri Remote A1513** ([#1](https://github.com/jono-shaw/iRemote/issues/1)). The A1513 (2015, PID `0x0266`) only arms its microphone when Siri is held; it streams once the host writes feature report `0x98 = 1`, which an Apple TV sends and macOS does not. iRemote now sends it on every Siri press. The A1962 (PID `0x026D`) streams without it and is unaffected.
- **A1513 audio is Speex, not Opus.** Its 82-byte voice notifications are now parsed and decoded with libspeex (`brew install speex`). `extract-remote-opus` reports them and can write them with `--speex-out`.
- **Remote HID interfaces were never matched over Bluetooth.** macOS reports the remote with vendor ID `0x004C`, but iRemote only matched `0x05AC`. Matching is now limited to the two remote product IDs, which also stops it opening the Magic Keyboard (`0x0267`) and Magic Trackpad 2 (`0x0265`), previously listed as remotes by mistake.
- The Siri key's Voice Command usage (`0x00CF`) now counts as a Siri press.
- The log banner shows the app's real version instead of "v0.6".

## [1.0.0] — 2026-05-18

First public release.

### Features

- **Touchpad navigation** — slide your finger across the Siri Remote's touchpad to drive an on-screen focus indicator across macOS UI; click the touchpad to activate the highlighted control.
- **Touchpad click stabilization** — focus point freezes briefly when finger motion settles, so the press lands on the targeted element instead of drifting off during the pre-click micro-motion.
- **Multi-click support** — single, double, and triple click are all delivered with proper `kCGMouseEventClickState`, so Finder opens files on double-click, text editors select words / paragraphs correctly, etc.
- **MENU button** — toggles the iRemote menu-bar menu.
- **Siri/microphone button → local dictation** — audio is extracted from the BLE packet stream, decoded to WAV, and transcribed by [whisper.cpp](https://github.com/ggerganov/whisper.cpp) entirely on-device. Transcript is auto-pasted into the focused text field.
- **Whisper model manager** — built-in window for downloading any of 10 catalogued Whisper models from Hugging Face, switching the active model, and deleting unused ones.
- **Mandarin + mixed-language transcription quality** — an initial Whisper prompt primes the decoder for Mandarin punctuation; an automatic post-pass normalizes punctuation between halfwidth and fullwidth based on adjacent characters' scripts.
- **Live Bluetooth-access status** — the menu surfaces whether the Apple Bluetooth Logging Profile is active. When it's missing, hovering the row morphs it into a clickable "Install Bluetooth Profile…" affordance that opens Apple's official profile-distribution page.
- **Touchpad calibration** — built-in flow that learns the orientation of your remote so the axes match your screen.
- **System-cursor sync** — the macOS cursor follows the focus indicator, so click events land where the focus appears regardless of any external mouse / trackpad activity.

[1.0.1]: https://github.com/jono-shaw/iRemote/releases/tag/v1.0.1
[1.0.0]: https://github.com/jono-shaw/iRemote/releases/tag/v1.0.0
