# Changelog

All notable changes to Blue Bloom are documented in this file. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/). Versions before 1.0, and versions with a suffix such as 1.2.0-alpha.1, are pre-releases.

## [1.2.0-alpha.4] - 2026-12-17

The fourth 1.2.0 pre-release, collecting what came after `1.2.0-alpha.3`: LHDC V5 adaptive bitrate improvements (#12), a fix for ACL priority warmup on passive and power-cycle reconnects (#18), and headset plugin documentation updates (#14). Like earlier alphas, Blue Bloom's update check won't offer it to anyone. To go back, install 1.1.2 from Releases over this version.

### Changed

- LHDC V5 adaptive bitrate and tiers (#12, thanks to Ryan83602 for the idea of intermediate LHDC V5 bitrates and duration-normalized congestion checks):
  - New 525, 550, 600, 700, 750, 800, 825 and 850 kbps tiers remove the single jump from 480/500 to 900 kbps that made the packet rate spike and fall back again and again. A new 1000 kbps tier can always be picked as a fixed bitrate; at 96 kHz adaptive bitrate can reach it too when the headphones don't limit the bitrate and the MTU allows it, while below 96 kHz adaptive bitrate still stops at 900 kbps, following Savitech's rules.
  - Adaptive bitrate measures congestion in 10 ms units of audio, whatever the packet duration, and confirms it over a 60/125 ms window: a shallow or unconfirmed backlog holds off the next step up without causing a step down. LHDC V5 now tries a step up after 4 seconds (8 seconds when recovering slowly), and quality changes take effect in place, mid-stream.
  - The encoder checks the exact frame size against the MTU. The 16 AOSP Rust reference digests still match byte for byte, and an independent LHDC V5 decoder confirmed every fixed tier from 525 to 1000 kbps and adaptive switches mid-stream.
- Codec discovery and UI: one A2DP endpoint (SEID) can now match several codecs, preferring endpoints with usable sample rates. The menu and Settings only offer codecs with usable sample rates, and the dropout hint for high fixed bitrates and the Adaptive explanation in Settings show only where they help.

### Fixed

- ACL priority warmup on passive and power-cycle reconnects (#18): with *Inherit the link priority from macOS* on (Settings › Advanced › Experiments), turning the headphones off and on or letting them reconnect on their own no longer skips the native silence warmup because Blue Bloom raced macOS with `openChannel` (PSM 25) every 40 ms. Blue Bloom now waits for macOS to set up the link and takes over in place after the native silence warmup. It returns to Standby if the link drops unexpectedly, falls back after 8 seconds without audio, and skips the passive takeover once after it fails, so a failure can't turn into a disconnect loop.
- Docs (#14): updated `huawei-freebuds-sound-quality.bbplugin` and its documentation to note that it was tested on HUAWEI FreeBuds Pro 5 (firmware 7.0.0.350).

### How to help

- **LHDC V5 (#12)**: the 525–850 and 1000 kbps tiers still need testing with more real LHDC V5 headphones and firmware. Please check whether Adaptive plays smoothly and whether it still jumps back and forth between 500 and 900 kbps. If your headphones' firmware doesn't accept the intermediate bitrates, switch back to a standard fixed tier (320, 500 or 900 kbps) and share your Diagnostics zip in #12.
- **BLE coexistence and reconnects (#18)**: with *Inherit the link priority from macOS* on, please check whether turning the headphones off and on, or letting them reconnect on their own, still keeps Bluetooth LE peripherals smooth, and report in #18.

### Known issues

- The intermediate LHDC V5 bitrates and 1000 kbps haven't been tested with headphones from several brands yet (#12).
- Otherwise the same as 1.2.0-alpha.3 and 1.2.0-alpha.2.

## [1.2.0-alpha.3] - 2026-12-15

The third 1.2.0 pre-release, combining the experimental LHDC V5 track (`1.2.0-alpha.2`) with the latest `main` fixes (#15, #18) and the new headset plugin system (#14). Like earlier alphas, Blue Bloom's update check won't offer it to anyone. To go back, install 1.1.2 from Releases over this version.

### Added

- Headset plugin system (format 3, #14): declarative `.bbplugin` files supporting RFCOMM SPP and vendor services, reusable frame templates and checksums (`xor8`, `crc16-xmodem`), native menu bar controls (`toggle`, `choice`, `slider`, `stepper`, `action`), linked control refresh (`refreshControls`), `beforeCodecSelection` hooks (`when`, `then`, `success`, `importance`, `retry`, `backoff`), a per-device serial control channel, health monitoring, and multi-language labels across 8 languages.
- Plugin Studio and Settings › Plugins: resizable 3-column editor for creating and inspecting format 3 plugins visually or as JSON, with a live 348 pt menu bar preview, offline Dry Run and Mock RX testing, legacy command migration, execution diagnostics, and full 8-language localization.
- Bundled 8-language example plugins in `docs/plugins/`: `focal-bathys.bbplugin` (ANC/Transparency, ANC Strength, Logo Backlight, Custom EQ, 5-band EQ sliders and flat reset — tested on Focal Bathys) and `huawei-freebuds-sound-quality.bbplugin` (sound-quality priority hook for LDAC — tested on HUAWEI FreeBuds Pro 5).
- Bluetooth LE HID coexistence improvements and experimental switches in Settings › Advanced › Experiments (#18): eased Bluetooth LE mouse and keyboard coexistence, added opt-in switches for native A2DP silence warmup (ACL high-priority inheritance) and 2-DH3 packet cap, and included coexistence status in Diagnostics.

### Changed

- Fewer wakeups while streaming from the virtual audio device (thanks to emanueldan, #15), and reset the virtual device fetch interval whenever a stream starts or resumes.

### Fixed

- Gracefully close active RFCOMM command channels before disconnecting the Bluetooth baseband link or entering macOS sleep, preventing Qualcomm ADK 6.4 headphones (observed on Focal Bathys) from leaking their single GAIA SPP slot and rejecting later RFCOMM opens (`reason 927`).
- Silence per-control errors when automatic startup queries hit a closed or unreachable channel, circuit-break remaining queued automatic queries, and show a single compact retry notice with diagnostics.

### How to help

- **Headset plugins (#14)**: try installing an example plugin or building one in Settings › Plugins › Plugin Studio, and report results (especially HUAWEI FreeBuds LDAC switching and other brands' RFCOMM behavior) with Diagnostics.
- **BLE mouse/keyboard coexistence (#18)**: if you experience stuttering with Bluetooth LE peripherals (including with AAC), try the switches in Settings › Advanced › Experiments (Option-click the version in Settings › About to reveal Experiments) and share your Diagnostics zip in #18.

### Known issues

- Same as 1.2.0-alpha.2.

## [1.2.0-alpha.2] - 2026-12-10

The second pre-release for trying LHDC V5 (#12). Like the first, Blue Bloom's update check won't offer it to anyone. To go back, install 1.1.2 from Releases over this version.

### Changed

- Adaptive bitrate (SBC, AAC and LHDC V5) tries higher bitrates more carefully:
  - A step up that drops back at any point of its 30-second trial (60 seconds with Wi-Fi on 2.4 GHz) counts as failed, not only one that drops back within 3 seconds. Each bitrate keeps its own record.
  - A bitrate that keeps failing is tried less and less often. For a big step, such as LHDC V5 from 480 to 900 kbps, that now goes up to every 30 minutes instead of every 5.
  - Bitrates that failed are tried again soon when your Mac's Wi-Fi leaves 2.4 GHz or turns off, when you change a bitrate setting, and when the headphones connect again after 10 minutes or more.

### Fixed

- The headphones list could show the same headphones twice, both checked (#12).

### How to help

If you have LHDC V5 headphones, please tell us how they do in #12 or with the **Headphones report** form, with the zip from Settings › Advanced › Export Diagnostics…. If playback isn't smooth, it helps a lot to compare a few minutes of each, using the menu next to the codec badge: Codec › AAC, then LHDC V5 at a fixed 900 kbps and at 320 kbps. Which ones play smoothly tells us whether the link or adaptive bitrate is the limit.

### Known issues

- LHDC V5 has been tried with one pair of headphones so far (#12): it works, but adaptive bitrate kept falling back from 900 kbps on that Mac, and playback wasn't as smooth as with macOS's own AAC, especially with Wi-Fi on 2.4 GHz. We're looking into it.
- Otherwise the same as 1.2.0-alpha.1.

## [1.2.0-alpha.1] - 2026-12-09

A pre-release for trying LHDC V5 (#12). Blue Bloom's update check only looks at stable versions: it won't offer this one to anyone, and once 1.2.0 is out it will offer that to you. To go back, install 1.1.2 from Releases over this version.

### Added

- LHDC V5, experimental (#12): 44.1, 48 and 96 kHz at 24-bit (16-bit when the headphones only take that), with Adaptive (256–900 kbps, 240–900 at 44.1 kHz) or a fixed 900, 500 or 320 kbps (480 and 320 at 44.1 kHz), always within the range the headphones declare. Automatic mode takes over headphones that support it. The encoder is a C port of the one in Android and produces byte-identical output, checked by a new conformance test (`bazel run //tools/codectest:lhdcv5_conformance`); it has not been tested with real headphones yet, so Settings › Codecs labels it Experimental. Earlier LHDC versions (3.0, 4.0) and LHDC low latency mode are not supported.

### Changed

- Settings › Codecs › Priority no longer shows the company behind each codec.

### How to help

If you have LHDC V5 headphones, please tell us how they do in #12 or with the **Headphones report** form, whether LHDC V5 works or not: the model, whether it connects and plays, which quality you picked, and the zip from Settings › Advanced › Export Diagnostics…. If LHDC V5 doesn't work, turn it off in Settings › Codecs › Priority and Blue Bloom uses the next codec your headphones support.

### Known issues

- LHDC V5 has not been tested with real headphones yet.
- Otherwise the same as 1.1.2.

## [1.1.2] - 2026-12-04

This version updates the Blue Bloom audio device (driver version 10) and, if you use "Pause AirDrop and AirPlay while streaming", the optional AWDL helper (version 2). Blue Bloom prompts to update them in the menu bar panel after you open the new version, which needs an administrator password.

### Fixed

- Repeated popping, dropouts and spurious LDAC adaptive bitrate step-downs when Core Audio delivers audio in large 50–85 ms IO buffers (2400–4800 frames). Blue Bloom now tracks the arrival chunk size dynamically (including resampled chunks), paces live capture sends smoothly with a token bucket (`1.05x` nominal, `1.15x` gentle catch-up) instead of flushing whole bursts at once, and trims overflow to 100 ms so stale audio does not overfill headphone jitter buffers (#11).
- Periodic 100–150 ms dropouts on Macs with shared Wi-Fi and Bluetooth radios caused by Wi-Fi Aware (`nan0`) activating on 2.4 GHz channel 6 even when AirDrop and Handoff are turned off. The optional AWDL helper (version 2) now suppresses `nan0` alongside `awdl0` while streaming and restores `nan0` only if it was up beforehand. Upgrading users with helper version 1 keep `awdl0` suppressed until they update, and the menu bar setup card now shows a one-click Update prompt when AWDL suppression is enabled and the helper is outdated.
- Adaptive bitrate freezing while the media channel is blocked: LDAC, SBC and AAC now advance adaptive bitrate on wall-clock time during stalls, so congestion step-downs, step-up backoff timers and scan braces stay accurate.
- LDAC adaptive bitrate failing to recover back to higher tiers under normal 1–2 packet pacing jitter: queue depths up to 2 packets are now treated as a deadband so brief residue does not reset the step-up window while all immediate step-down thresholds (`>= 3` packets) stay unchanged.
- Float-to-24-bit PCM conversion now scales by `2^23` (8388608) with `NaN` mapped to silence so all 16-bit and 24-bit integer code values round-trip bit-exact through Core Audio float32.
- Hardened media socket writes to verify `SO_SNDBUF`/`SO_SNDLOWAT` and queue only the unwritten tail on a partial write instead of re-sending already-written prefix bytes.
- Tightened AVDTP ACP handling to validate SEID and state on `START`, `SUSPEND`, `CLOSE`, `ABORT` and `OPEN`, and to echo Delay Reporting in `GET_ALL_CAPABILITIES` and in `GET_CONFIGURATION` when configured.
- The Blue Bloom virtual audio device (driver version 10) now clears the entire ring buffer after a timeline jump longer than one ring so stale audio from a previous cycle cannot be read.

### Changed

- Media streaming now runs on a dedicated real-time `pthread` (`THREAD_TIME_CONSTRAINT_POLICY`, falling back to user-interactive QoS if refused by the kernel) rather than a shared GCD queue timer, reducing scheduling jitter under load.

### Known issues

- While a player holds the Blue Bloom device exclusively, macOS moves the Mac's sound output to another device (the built-in speakers, say): other apps and alerts play there, and the volume keys act on that device. Change the headphones' volume with the player's volume or the headphones' buttons.
- When Blue Bloom converts the sample rate, the player still reports its own output as lossless at the track's rate, and Settings › Audio shows the device's rate; neither shows the conversion.
- Exclusive mode was tested with Roon; other players may behave differently.
- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- Connecting was tested on macOS 27 with Focal Bathys and Sony WH-1000XM4 headphones; other headphones may behave differently (#2).
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.
- On Macs with shared Wi-Fi and Bluetooth radios, macOS AWDL/Wi-Fi Aware discovery (AirDrop/AirPlay) and Bluetooth scans can still cause dropouts unless "Pause AirDrop and AirPlay while streaming" is enabled in Settings › Advanced, and System Settings › Bluetooth still runs Classic inquiry while open (#4, #9).
- With LDAC, Adaptive can switch back and forth between two bitrates on some headphones (#8).

## [1.1.1] - 2026-11-30

This version updates the Blue Bloom audio device. Blue Bloom asks to update it after you open the new version, which needs an administrator password.

### Fixed

- Players in exclusive mode no longer make the headphones disconnect. A player that holds the Blue Bloom device exclusively (hog mode, for example Roon with Exclusive Mode on) sets the device to the track's sample rate, and macOS lets nobody else change it meanwhile. When that rate was one the headphones' codec doesn't take, such as a 96 kHz album into headphones whose best codec stops at 48 kHz, Blue Bloom found no usable codec and handed the headphones back to macOS as the track started. It now keeps streaming and converts the sample rate itself, at the highest quality setting of the macOS converter.
- The volume is no longer far too low when the headphones connect while a player holds the device exclusively. Blue Bloom could not switch the device to the headphones' amplifier volume then, so the volume was applied twice (about 20 dB too quiet at a typical setting) and stayed that way after the player let go. Needs the updated audio device (driver version 9); with the previous one Blue Bloom corrects the volume as soon as the player lets go.

### Changed

- When another program changes the sample rate of the Blue Bloom device and the headphones would get the same codec and rate anyway, Blue Bloom leaves the device at that rate and converts, instead of closing the stream, setting the rate back and opening the stream again. Changing albums in a player that follows the track's rate no longer interrupts the sound, and a player in exclusive mode keeps the rate it asked for.
- The Blue Bloom virtual audio device (driver version 9) takes the volume mode and the volume on its plug-in object from Blue Bloom itself, which macOS still allows while another program holds the device exclusively.

### Known issues

- While a player holds the Blue Bloom device exclusively, macOS moves the Mac's sound output to another device (the built-in speakers, say): other apps and alerts play there, and the volume keys act on that device. Change the headphones' volume with the player's volume or the headphones' buttons.
- When Blue Bloom converts the sample rate, the player still reports its own output as lossless at the track's rate, and Settings › Audio shows the device's rate; neither shows the conversion.
- Exclusive mode was tested with Roon; other players may behave differently.
- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- Connecting was tested on macOS 27 with Focal Bathys and Sony WH-1000XM4 headphones; other headphones may behave differently (#2).
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.
- On Macs with shared Wi-Fi and Bluetooth radios, macOS AWDL discovery (AirDrop/AirPlay) and Bluetooth scans can still cause dropouts unless "Pause AirDrop and AirPlay while streaming" is enabled in Settings › Advanced, and System Settings › Bluetooth still runs Classic inquiry while open (#4, #9).
- With LDAC, Adaptive can switch back and forth between two bitrates on some headphones (#8).

## [1.1.0] - 2026-11-20

This version updates the Blue Bloom audio device. Blue Bloom asks to update it after you open the new version, which needs an administrator password.

### Added

- Settings › Advanced › Wi-Fi Interference: optional "Pause AirDrop and AirPlay while streaming" toggle (off by default). On first enable, Blue Bloom installs a small privileged helper (verified against its build-time signature) that listens to kernel interface events and keeps the Wi-Fi peer-to-peer interface (`awdl0`) down only while audio is actively streaming. This prevents 1–2.5 second dropouts caused by 2.4 GHz AWDL discovery bursts on Macs with shared Wi-Fi and Bluetooth radios. AWDL is restored automatically when playback pauses, disconnects, quits, or if Blue Bloom exits unexpectedly; the helper can also be removed from Settings › Advanced or with the uninstaller.
- 2.4 GHz Wi-Fi coexistence: Blue Bloom detects when Wi-Fi is on 2.4 GHz, limits effective media packets to fit 2-DH5 frames, automatically uses slower adaptive bitrate recovery with backoff, and shows a notice in the menu recommending 5 GHz or 6 GHz Wi-Fi.
- Larger capture queue (0.40 s) to absorb short Wi-Fi and Bluetooth scan bursts without dropping audio.
- Update checks against GitHub Releases: checks once a day automatically (can be turned off in Settings › General) or on demand from Settings › About, showing a non-intrusive download banner in the menu when a new version is available (with an option to skip a version).
- Settings › About adds a "Star on GitHub" button, and Blue Bloom shows a gentle one-time Star prompt in the menu after steady listening use.

### Changed

- The Blue Bloom virtual audio device (driver version 8) now requires processes reading its custom audio data property to be an active Blue Bloom client process.
- Faster idle suspend after silence (4 seconds instead of 10 seconds), so Blue Bloom switches to Idle and restores AWDL / releases the link much sooner when you pause playback.
- Adaptive bitrate waits 8 seconds of clean playback before stepping back up on 5 GHz (was 4 seconds; 15 seconds automatically on 2.4 GHz), reducing unnecessary step-up/step-down bouncing during short Bluetooth scans.
- Link-state logging on resume is now always on; the slow adaptive recovery experiment switch now forces slow recovery on 5 GHz (2.4 GHz uses it automatically).
- Moved "Copy Diagnostics" and "Export Diagnostics…" into Settings › Advanced › Troubleshooting, and diagnostics now report the AWDL helper status and 2-DH5 packet cap state.

### Fixed

- When `bluetoothd` restarts or drops its XPC connection, Blue Bloom now detects the disconnect immediately, tears down cleanly and reconnects automatically instead of hanging. Device lookups also have a 2-second timeout so an unresponsive `bluetoothd` can't freeze the menu bar app.
- When headphones suspend the stream themselves (`SUSPEND`), Blue Bloom now updates its status to Idle and resumes automatically when playback starts again (or when the headphones send `START`).
- Removed the unused `kCBL2CAPChannelPriority` option from Classic L2CAP channel open requests.

### Known issues

- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- Connecting was tested on macOS 27 with Focal Bathys and Sony WH-1000XM4 headphones; other headphones may behave differently (#2).
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.
- On Macs with shared Wi-Fi and Bluetooth radios, macOS AWDL discovery (AirDrop/AirPlay) and Bluetooth scans can still cause dropouts unless "Pause AirDrop and AirPlay while streaming" is enabled in Settings › Advanced, and System Settings › Bluetooth still runs Classic inquiry while open (#4, #9).
- With LDAC, Adaptive can switch back and forth between two bitrates on some headphones (#8).

## [1.0.1] - 2026-11-13

### Added

- With Adaptive, the bitrate now goes one step lower for 16 seconds when you come back to the Mac after 25 seconds or more without touching the keyboard or mouse. That is when macOS scans for nearby devices on the same Bluetooth radio, for about 15 seconds. Before, Adaptive only stepped down after the first gap in the sound. This works with every codec that has Adaptive, LDAC included.
- Command-line tool: with `--system`, the Mac's volume keys and mute now control the headphones, and a volume change made on the headphones moves the Mac's volume. Thanks to fedossayenko for the change (#10).
- Settings › Advanced can show an Experiments section, with switches for investigating dropouts. It is hidden until you Option-click the version in Settings › About. Every switch is off by default, and none of them has been shown to prevent dropouts. Diagnostics list the ones that are on.

### Fixed

- Volume changes made on the headphones stopped reaching the Mac once the Mac's volume had been changed about 15 times since the last change on the headphones.
- After Core Audio restarted or the Blue Bloom audio device was reinstalled, the volume could be turned down twice, by Blue Bloom and by the headphones, so the sound was quieter than the volume shown.
- With keyboard navigation on, the General tab in Settings kept a focus ring whichever tab was selected.
- At a fixed bitrate, the log no longer says the bitrate is held lower when you come back to the Mac.
- Command-line tool: when playing a file, Adaptive now steps down on a link that can't keep up. Before, it stayed at a bitrate the link couldn't carry and the file took longer than its length to play. Thanks to fedossayenko for the change (#10).

### Known issues

- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- Connecting was tested on macOS 27 with Focal Bathys and Sony WH-1000XM4 headphones; other headphones may behave differently (#2).
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.
- At a fixed bitrate, the sound can drop out while macOS scans for nearby devices on the same Bluetooth radio, for example when you come back to the Mac after a pause or open the Sound menu or Control Center. Use Adaptive to avoid that; Blue Bloom can't stop these scans (#4).
- With LDAC, Adaptive can switch back and forth between two bitrates on some headphones (#8).
- The sound can stop while System Settings › Bluetooth is open, because that page searches for devices the whole time (#9). This was reported with LDAC at a fixed bitrate and didn't happen in a test with Focal Bathys.

## [1.0.0] - 2026-11-04

First stable release. It is the same as 0.1.5; the sections below describe how Blue Bloom got here.

### Known issues

- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- Connecting was tested on macOS 27 with Focal Bathys and Sony WH-1000XM4 headphones; other headphones may behave differently (#2).
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.
- At a fixed bitrate, the sound can drop out while macOS scans for nearby devices on the same Bluetooth radio, for example when you come back to the Mac after a pause or open the Sound menu or Control Center. Use Adaptive to avoid that; Blue Bloom can't stop these scans (#4).
- With LDAC, Adaptive can switch back and forth between two bitrates on some headphones (#8).

## [0.1.5] - 2026-11-04

### Added

- When the sound drops out at a fixed bitrate because the Bluetooth link was busy, the menu says so and offers to switch to Adaptive. This happens when macOS scans for nearby devices on the same radio as the stream: for about 15 seconds when you come back to the Mac after a pause, and when the Sound menu or Control Center opens. At a fixed bitrate there is no room left for the scan, most of all at the highest one; Adaptive steps down while it lasts and back up afterwards (#4).
- Exported diagnostics include the Bluetooth scans macOS started in the last two hours (`radio-activity.log`), to tell whether they caused a dropout. They contain no device names or addresses.

### Removed

- The "Pause AirDrop and AirPlay discovery while streaming" setting (#5). It only worked with a separate helper that was never published, and in tests AirDrop and AirPlay discovery over Wi-Fi peer-to-peer (AWDL) didn't affect the stream: the dropouts came from the Bluetooth scans above. A flag file that 0.1.2 could leave behind is removed.
- Diagnostics no longer report the AWDL interface.

### Known issues

- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- The connection changes in 0.1.3 were tested on macOS 27 with Focal Bathys and Sony WH-1000XM4 headphones only.
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.
- At a fixed bitrate, the sound can drop out while macOS scans for nearby devices (see above). Blue Bloom can't stop these scans.

## [0.1.4] - 2026-11-04

### Fixed

- When sound starts after a pause (Blue Bloom suspends the stream after 10 seconds of silence), the stream now starts from the newest sound. Before, the sound from just before the stream started was sent at once, and some headphones then skipped about 0.2 seconds half a second in (Focal Bathys, five times out of six); with LDAC, adaptive bitrate could also drop two tiers right at the start. Thanks to SugarMGP for finding this (#6).
- Turning "Pause AirDrop and AirPlay discovery while streaming" on or off now takes effect at once, also while streaming. Before, AirDrop could stay unavailable after turning it off. The setting is only shown when the separate AWDL guard helper is installed.

### Changed

- Diagnostics now say whether Wi-Fi is on and connected, its band and channel width, and whether the AWDL interface (AirDrop, AirPlay) is up. They contain no network names or addresses.

### Known issues

- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- The connection changes in 0.1.3 were tested on macOS 27 with Focal Bathys headphones only.
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.

## [0.1.3] - 2026-11-04

This version updates the Blue Bloom audio device. Blue Bloom asks to update it after you open the new version, which needs an administrator password.

### Changed

- Connect no longer has Blue Bloom reach the headphones on its own. When they aren't connected, Blue Bloom asks macOS to connect them and then takes over that connection. When macOS is already using them, Blue Bloom takes them over on the same connection instead of disconnecting them first.
- The Blue Bloom audio device is only there while Blue Bloom or its command-line tool runs.
- When Blue Bloom disconnects, is turned off or quits while it is the sound output, it pauses the app that is playing before the output goes back to the previous device, so the music doesn't suddenly play from the speakers. Only the app shown in Now Playing is paused, as when Bluetooth headphones disconnect from macOS.
- Choosing the highest fixed quality for LDAC shows a note that it can drop out on a busy link, and that Adaptive uses the same bitrate whenever the link allows (#4).

### Fixed

- Connecting could take two attempts: right after the connection came up, some headphones (Focal Bathys) didn't answer Blue Bloom's request, and the attempt failed after a few seconds, reported as a page timeout. The new connection flow avoids that request. It also replaces the path that failed with KZ AN01 headphones (#2), which hasn't been tested with them yet.
- After Blue Bloom quit, its audio device stayed and could remain the sound output, playing into nothing (#3). If Blue Bloom quits unexpectedly, the device is removed once nothing has played into it for a few seconds.
- The "Pause AirDrop and AirPlay discovery while streaming" setting is hidden unless the separate AWDL guard helper is installed; before, it showed and did nothing (#5).

### Known issues

- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- The connection changes in this version were tested on macOS 27 with Focal Bathys headphones only.
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.

## [0.1.2] - 2026-10-19

### Changed

- Blue Bloom no longer connects to headphones or retries on its own. Choose the headphones in the menu or click Connect to take them over; after a failed attempt, click Retry Now. When Blue Bloom opens or is turned on, it waits.
- Blue Bloom takes over the headphones when they connect to the Mac by themselves, for example when you turn them on. If it doesn't get them at that moment, they stay with macOS.
- When macOS is using the headphones, Connect disconnects them first and takes over the new connection.
- A connection attempt asks the headphones once and gives up after 20 seconds if they don't answer, instead of trying again every 30 seconds for two minutes.

### Fixed

- Headphones connected to macOS, with a player open, could fail to connect: Blue Bloom left connection requests pending that some headphones (KZ AN01) never answer, and setting up the stream then timed out (#2).
- Blue Bloom sends one connection request at a time, with the audio stream's request first, so macOS takes the headphones' audio less often while Blue Bloom connects.
- After the headphones are turned off while streaming, Blue Bloom releases the connection they leave open, so turning them on again connects to Blue Bloom instead of macOS.
- Blue Bloom no longer disconnects headphones that ended the stream themselves.
- The log is created again if a cleanup app deletes it while Blue Bloom runs.

### Known issues

- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- The connection changes in this version were tested on macOS 27 with Focal Bathys headphones only.
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.

## [0.1.1] - 2026-10-17

### Added

- Intel Macs: the app and its audio device are now universal (Apple silicon and Intel). Tested briefly on macOS 26 on an Intel machine.

### Changed

- macOS 26 counts as tested: Blue Bloom no longer asks before it takes over headphones there.
- Builds from source say so: the About pane shows "Local build" with the source commit, and the log and diagnostics mark them as local builds.
- `tools/install-app.sh` (build from source) builds for the Mac's architecture and installs into `/Applications`, replacing a downloaded copy.

### Fixed

- The note on "Headphone volume isn't synced with the Mac" said macOS was holding the remote control channel; it now says the headphones refused it and suggests reconnecting them.

### Known issues

- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- Tested on macOS 27 with Apple silicon, with Focal Bathys and Sony WH-1000XM4 headphones, and on macOS 26 on an Intel machine with a JBL Go 3 speaker.
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.

## [0.1.0] - 2026-10-15

First public pre-release.

### Added

- Menu bar app that streams the Mac's audio to Bluetooth headphones over A2DP with LDAC (up to 96 kHz / 24-bit at 330, 660 or 990 kbps), aptX HD, aptX, AAC (up to 320 kbps) and SBC, including SBC XQ.
- Adaptive bitrate for LDAC, SBC and AAC when the Bluetooth link gets congested.
- Sample rate follows the Apple Music track while it plays, otherwise the output device.
- AVRCP absolute volume, so the Mac volume drives the headphones' amplifier; the headphones' play, pause and skip buttons control the Mac.
- Headphone battery level in the menu.
- Automatic mode: Blue Bloom takes over only headphones that support a better codec than macOS (LDAC or aptX); other headphones stay with macOS.
- Blue Bloom virtual audio device, installed on first launch with an administrator password.
- Uninstaller in Settings › Advanced that removes the audio device, the login item, settings and log.
- Settings › About › Export Diagnostics… saves a zip with Blue Bloom's logs, the Bluetooth part of System Information and the last two hours of the macOS Bluetooth log, with Bluetooth addresses masked; Copy Diagnostics copies a summary without names or addresses. Issue forms for bug reports and headphone reports ask for both.
- The log records the version, build number and source commit at launch, and each pair of headphones' Device ID (vendor, product, version); the previous log is kept when the log is rotated.
- Command-line tool `bluebloom` (build from source) for probing headphones and testing codecs.
- User interface in English, Simplified Chinese, Traditional Chinese, Japanese, Korean, German, French and Spanish.

### Known issues

- The app is not signed with an Apple Developer ID or notarized. macOS blocks it the first time; allow it in System Settings › Privacy & Security. After each update macOS asks for Bluetooth access again.
- Tested only on macOS 27 on Apple silicon, with Focal Bathys and Sony WH-1000XM4 headphones.
- While Blue Bloom is connected, other apps can't use the headphones' microphone.
- After Blue Bloom disconnects them, some headphones (observed with Focal Bathys) can't be reached for 20 to 35 seconds.

[0.1.2]: https://github.com/jonathanlu98/bluebloom/releases/tag/v0.1.2
[0.1.1]: https://github.com/jonathanlu98/bluebloom/releases/tag/v0.1.1
[0.1.0]: https://github.com/jonathanlu98/bluebloom/releases/tag/v0.1.0
