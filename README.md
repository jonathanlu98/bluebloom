<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Blue Bloom icon">
</p>

<h1 align="center">Blue Bloom</h1>

<p align="center">High-quality Bluetooth audio for your Mac</p>

<p align="center"><b>English</b> · <a href="README.zh-Hans.md">简体中文</a></p>

Blue Bloom is a menu bar app that streams your Mac's audio to Bluetooth headphones with the best codec they support: **LDAC, LHDC V5, SSC, aptX HD, aptX, AAC or SBC**. On its own, macOS only uses AAC or SBC.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/panel-dark.png">
    <img src="docs/images/panel-light.png" width="348" alt="The Blue Bloom menu bar panel streaming LDAC at 96 kHz / 24-bit">
  </picture>
</p>

## Features

- **Better codecs**: LDAC up to 96 kHz / 24-bit (330, 660 or 990 kbps), LHDC V5 up to 96 kHz / 24-bit (256 to 1000 kbps, experimental), SSC for Samsung Galaxy Buds up to 96 kHz / 24-bit (152, 291 or 584 kbps, experimental), aptX HD (24-bit), aptX, AAC up to 320 kbps, and SBC including SBC XQ (dual channel, about 500 kbps).
- **Adaptive bitrate**: when the Bluetooth link gets congested, LDAC, LHDC V5, SSC, SBC and AAC step down and come back up once it clears.
- **Wi-Fi coexistence**: detects 2.4 GHz Wi-Fi and adapts packet size and bitrate recovery automatically, plus an optional **Pause AirDrop and AirPlay while streaming** toggle in **Settings › Advanced › Wi-Fi Interference** to prevent AWDL and Wi-Fi Aware (`nan0`) dropouts on Macs with shared Wi-Fi and Bluetooth radios.
- **Bluetooth link priority & BLE mouse coexistence**: **Settings › Advanced › Bluetooth Link › Inherit the link priority from macOS** (on by default) helps keep high ACL link priority when taking over headphones; while a Bluetooth LE mouse or trackpad shares the radio, SBC and aptX automatically use 2-DH3 short packets and slower adaptive bitrate recovery.
- **Headset plugins & Plugin Studio**: supports format 3 `.bbplugin` plugins that send vendor commands on connect (such as unlocking LDAC on HUAWEI FreeBuds Pro 5) or add controls like ANC, EQ and LED settings directly to the menu bar, with a built-in visual **Plugin Studio** for live preview and offline dry runs. See [`docs/plugins.md`](docs/plugins.md) and the example plugins in [`docs/plugins/`](docs/plugins).
- **Sample rate that follows your music**: while Apple Music plays, Blue Bloom aims for the track's sample rate (within what the codec supports); otherwise it follows the output device. When a player sets the device to a rate the codec doesn't take (Roon in exclusive mode playing a 96 kHz album into aptX headphones, say), Blue Bloom converts it to the nearest rate the codec does take. SSC always streams in the best mode the headphones have (96 kHz on Galaxy Buds4 Pro), because its bitrate at 44.1 and 48 kHz is less than half as high; a fixed or maximum sample rate in Settings overrides that.
- **Volume and buttons**: the Mac volume drives the headphones' own amplifier (AVRCP absolute volume), and the headphones' play, pause and skip buttons control the Mac. For players that ignore AVRCP buttons, **Headphone buttons as media keys** in **Settings › Audio › Playback** (off by default; requires Accessibility permission, and a press wakes a sleeping display) sends system media keys instead.
- **Use the headphones for calls**: optional toggle in **Settings › Audio › Playback** (off by default). When an app uses a microphone, Blue Bloom pauses music and hands the headphones back to macOS, then takes them back and resumes playback about 5 seconds after the call ends.
- **Battery level** of the headphones in the menu.
- **Automatic mode**: Blue Bloom takes over only when the headphones support a better codec than macOS (LDAC, LHDC, SSC or aptX). Otherwise macOS keeps them.
- **Update checks**: optionally checks GitHub Releases once a day (can be turned off in **Settings › General**, or triggered manually from **Settings › About**).
- Available in English, Simplified Chinese, Traditional Chinese, Japanese, Korean, German, French and Spanish.

## Requirements

- A Mac with Apple silicon or an Intel processor, running macOS 14.2 or later.
- Tested on macOS 27 with Apple silicon, and briefly on macOS 26 on an Intel machine. On other versions Blue Bloom asks before it takes over your headphones.

## How it works

- Blue Bloom talks to the macOS Bluetooth daemon directly and opens the A2DP channels to your headphones itself, so it can choose the codec and bitrate. It also holds the hands-free and remote control channels, so macOS doesn't switch the headphones to call mode and the volume and buttons go through Blue Bloom.
- It adds a virtual audio device named **Blue Bloom**, which is there while Blue Bloom runs. Audio that apps play to it is encoded and streamed to the headphones.
- When you quit Blue Bloom or turn it off, the headphones go back to macOS. If the music was playing through Blue Bloom, it is paused first and the sound output goes back to the previous device.

## Limitations

- By default, Blue Bloom keeps the headphones in playback mode and does not switch them to their microphone. If you enable **Use the headphones for calls** (**Settings › Audio › Playback**), Blue Bloom hands the headphones back to macOS when an app uses a microphone (switching takes a few seconds) and takes them back about 5 seconds after it finishes.
- macOS uses the same Bluetooth radio to scan for nearby devices (for about 15 seconds when you come back to the Mac after a pause, and when the Sound menu or Control Center opens), and Macs with shared Wi-Fi and Bluetooth radios can also pause Bluetooth briefly during AWDL (AirDrop/AirPlay) or Wi-Fi Aware (`nan0`) discovery. At a fixed bitrate, especially the highest one, the sound can drop out then; Adaptive steps down while a scan lasts, and enabling **Settings › Advanced › Wi-Fi Interference › Pause AirDrop and AirPlay while streaming** prevents AWDL and Wi-Fi Aware (`nan0`) bursts while audio is playing.
- LHDC V5 is experimental. Its encoder produces exactly the same output as the one in Android, an independent LHDC V5 decoder accepts its streams, and it plays on the real headphones tried so far, but firmware differs between brands and models (especially with the bitrates between the standard tiers); if it doesn't work, turn it off in **Settings › Codecs**. A **Headphones report** from anyone with LHDC V5 headphones helps a lot, whether it works or not. Earlier LHDC versions (3.0, 4.0) aren't supported.
- Blue Bloom relies on private macOS interfaces, so a macOS update can break it. If that happens, turn Blue Bloom off or quit it.

## Install

### Download

1. Download `BlueBloom-<version>.dmg` from [Releases](https://github.com/bluebloom-app/bluebloom/releases), open it and drag Blue Bloom to Applications.
2. Open Blue Bloom. It isn't signed with an Apple Developer ID yet, so macOS blocks it the first time: go to **System Settings › Privacy & Security** and click **Open Anyway**.
3. Allow Bluetooth access, read the first-run notice, and install the Blue Bloom audio device when asked. This needs an administrator password once.

After each update macOS asks for Bluetooth access again, because the app isn't signed with a Developer ID yet. If **Headphone buttons as media keys** is enabled, you may also need to re-grant **Accessibility** permission after updating.

### Build from source

You need Xcode 26 or later and [Bazelisk](https://github.com/bazelbuild/bazelisk) (`brew install bazelisk`).

```sh
git clone https://github.com/bluebloom-app/bluebloom.git
cd bluebloom
tools/install-app.sh
```

`install-app.sh` builds the app, installs it to `/Applications` (replacing any copy there) and opens it.

## Usage

- Click the Blue Bloom icon in the menu bar to turn it on or off, pick headphones, and change the codec or quality from the streaming card.
- Blue Bloom connects when you pick the headphones or click **Connect**, and when the headphones connect to the Mac by themselves, for example when you turn them on. It doesn't connect or retry on its own.
- **Settings** has General, Codecs, Audio, Devices, Plugins, Advanced and About.
- To remove everything, use **Settings › Advanced › Uninstall Blue Bloom…**. It removes the audio device, the AWDL helper (if installed), the login item, settings and log, then moves the app to the Trash.

## Reporting problems

The developer doesn't have most headphones, so logs are what make a problem fixable.

1. Right after the problem happens, open **Settings › Advanced › Export Diagnostics…**. It saves `BlueBloom-Diagnostics-<date>.zip` to your Desktop with Blue Bloom's logs and the last two hours of the macOS Bluetooth log. Bluetooth addresses are masked; device names are included.
2. [Open an issue](https://github.com/bluebloom-app/bluebloom/issues/new/choose) with the **Bug report** form and attach the zip. The form also asks for the summary from **Copy Diagnostics**.

Headphones that haven't been tested yet are very welcome: the **Headphones report** form collects how Blue Bloom works with yours, good or bad. You can write in English or Chinese.

Blue Bloom is maintained in spare time on a best-effort basis; issue replies and PR reviews may take weeks.

## Development

```sh
bazel build //App:BlueBloom //CLI:bluebloom
bazel run //tools/codectest:sbc_roundtrip    # also aac_roundtrip, ldac_roundtrip, lhdcv5_conformance
```

To build a smaller release bundle with stripped symbols and Swift `-Osize` (`tools/install-app.sh` uses `--config=release` by default):

```sh
bazel build --define=private_codecs=0 --config=release //App:BlueBloom
```

The command-line tool `bluebloom` is mainly for development:

```sh
bazel-bin/CLI/bluebloom list                 # paired devices
bazel-bin/CLI/bluebloom probe "<name>"       # codecs the headphones declare
bazel-bin/CLI/bluebloom codectest            # encode a test tone with every codec, no headphones needed
```

UI text is localized with String Catalogs. After changing it, run `zsh tools/i18n/update-strings.sh`, add translations to `tools/i18n/translations/<language>.json`, then run `python3 tools/i18n/apply-translations.py`.

## License

Blue Bloom is released under the [MIT License](LICENSE). It includes third-party code under its own licenses (Apache 2.0, BSD 3-Clause and LGPL 2.1); see [`third_party/README.md`](third_party/README.md). The app shows the full notices in **Settings › About**.

LDAC is a trademark of Sony Corporation. LHDC is a trademark of Savitech Corporation. aptX is a trademark of Qualcomm Technologies, Inc. Samsung and Galaxy Buds are trademarks of Samsung Electronics Co., Ltd. Bluetooth is a registered trademark of Bluetooth SIG, Inc. Other names are trademarks of their respective owners. Blue Bloom is not affiliated with, endorsed by or certified by any of them, and is provided as is, without warranty.
