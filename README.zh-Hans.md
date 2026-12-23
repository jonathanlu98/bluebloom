<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Blue Bloom 图标">
</p>

<h1 align="center">Blue Bloom</h1>

<p align="center">为 Mac 带来高品质蓝牙音频</p>

<p align="center"><a href="README.md">English</a> · <b>简体中文</b></p>

Blue Bloom 是一款菜单栏 app，用耳机支持的最好编码把 Mac 的声音推到蓝牙耳机：**LDAC、LHDC V5、SSC、aptX HD、aptX、AAC 或 SBC**。macOS 自己只会用 AAC 或 SBC。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/panel-dark.png">
    <img src="docs/images/panel-light.png" width="348" alt="Blue Bloom 菜单栏面板，正以 96 kHz / 24 位 LDAC 推流">
  </picture>
</p>

截图里的界面是英文；app 会按系统语言显示中文。

## 功能

- **更好的编码**：LDAC 最高 96 kHz / 24 位（330、660 或 990 kbps），LHDC V5 最高 96 kHz / 24 位（256 到 1000 kbps，实验性），用于三星 Galaxy Buds 的 SSC 最高 96 kHz / 24 位（152、291 或 584 kbps，实验性），aptX HD（24 位），aptX，最高 320 kbps 的 AAC，以及包括 SBC XQ（双声道，约 500 kbps）在内的 SBC。
- **自适应码率**：蓝牙链路拥堵时，LDAC、LHDC V5、SSC、SBC、AAC 自动降码率，链路好转后再升回来。
- **Wi-Fi 共存与抗干扰**：自动识别 2.4 GHz Wi-Fi 并调整单包大小与恢复节奏；在**设置 › 高级 › Wi-Fi 干扰**里还提供可选的**推流时暂停隔空投送和隔空播放**开关，用于避免共用 Wi-Fi 与蓝牙射频的 Mac 因 AWDL 及 Wi-Fi Aware（`nan0`）发现突发造成的断音。
- **蓝牙链路优先级与 BLE 鼠标共存**：**设置 › 高级 › 蓝牙链路 › 继承 macOS 的链路优先级**（默认开启）可在接管耳机时尽量保留高链路优先级；当 BLE 鼠标或触控板共用蓝牙射频时，SBC 与 aptX 会自动使用 2-DH3 短包并采用更慢的自适应码率恢复。
- **耳机插件与 Plugin Studio**：支持格式 3 `.bbplugin` 插件，可在连接时自动下发指令（例如在 HUAWEI FreeBuds Pro 5 上解锁 LDAC），或直接在菜单栏控制降噪、均衡器、灯光等功能；内置可视化 **Plugin Studio**，支持实时预览与离线演练。详见 [`docs/plugins.md`](docs/plugins.md) 及 [`docs/plugins/`](docs/plugins) 中的示例插件。
- **采样率跟随音乐**：Apple Music 播放时尽量用曲目的采样率（在编码支持的范围内），其他时候跟随输出设备。播放器把设备设成编码不支持的采样率时（比如 Roon 独占模式向 aptX 耳机播放 96 kHz 专辑），Blue Bloom 会转换到编码支持的最接近的采样率。SSC 始终使用耳机支持的最好模式（Galaxy Buds4 Pro 为 96 kHz），因为它在 44.1 和 48 kHz 下的码率不到一半；在设置里固定采样率或限制最高采样率时以设置为准。
- **音量和按键**：Mac 的音量直接调耳机自己的功放（AVRCP 绝对音量），耳机上的播放、暂停、切歌按键控制 Mac。对于不响应 AVRCP 按键的播放器，可在**设置 › 音频 › 播放**开启**将耳机按键用作媒体键**（默认关闭；需要授予辅助功能权限，按键会唤醒休眠显示器），通过系统媒体键控制播放与切歌。
- **通话时使用耳机**：可在**设置 › 音频 › 播放**开启（默认关闭）。检测到麦克风被应用占用时，Blue Bloom 会自动暂停音乐并将耳机交回 macOS，通话结束约 5 秒后再接回并继续播放。
- 菜单里显示耳机**电量**。
- **自动模式**：只有耳机支持比 macOS 更好的编码（LDAC、LHDC、SSC 或 aptX）时才接管，否则留给 macOS。
- **检查更新**：支持每天自动检查一次 GitHub Releases 新版本（可在**设置 › 通用**关闭，也可在**设置 › 关于**手动检查）。
- 界面支持英文、简体中文、繁体中文、日文、韩文、德文、法文、西班牙文。

## 系统要求

- Apple 芯片或 Intel 处理器的 Mac，macOS 14.2 或更高版本。
- 在 Apple 芯片的 macOS 27 上测试过，在 Intel 机器的 macOS 26 上做过初步测试。其他版本上，Blue Bloom 会先征得你同意再接管耳机。

## 工作原理

- Blue Bloom 直接与 macOS 的蓝牙守护进程通信，自己建立到耳机的 A2DP 通道，因此能自己选编码和码率。它同时占用免提和遥控通道，这样 macOS 不会把耳机切到通话模式，音量和按键也都经过 Blue Bloom。
- 它会添加一个名为 **Blue Bloom** 的虚拟音频设备，仅在 Blue Bloom 运行期间出现。app 播放到这个设备的声音会被编码后推到耳机。
- 退出 Blue Bloom 或关掉它时，耳机会交还给 macOS。如果音乐正在通过 Blue Bloom 播放，会先暂停播放再把声音输出切回原来的设备。

## 限制

- 默认不切入麦克风模式；若在**设置 › 音频 › 播放**开启了**通话时使用耳机**，检测到麦克风使用时会自动将耳机交回 macOS（切换有几秒延迟），结束后约 5 秒再切回。
- macOS 会用同一副蓝牙射频扫描附近设备（离开一会儿回到 Mac 时约 15 秒，以及打开“声音”菜单或控制中心时）；共用 Wi-Fi 与蓝牙射频的 Mac 在 AWDL（隔空投送/隔空播放）或 Wi-Fi Aware（`nan0`）发现期间也可能短时抢占蓝牙空口。固定码率（尤其是最高档）下这时容易断音；开启**自适应**会在扫描期间自动降档，开启**设置 › 高级 › Wi-Fi 干扰 › 推流时暂停隔空投送和隔空播放**可避免播放期间的 AWDL 与 Wi-Fi Aware（`nan0`）突发干扰。
- LHDC V5 是实验性的：编码器的输出与 Android 里的编码器完全一致，也经过独立的 LHDC V5 解码器验证，在已试过的真实耳机上能正常播放，但不同品牌、型号的固件表现不一（标准档位之间的码率尤其如此）；如果用不了，在**设置 › 编码**里关掉它。有 LHDC V5 耳机的朋友提交一份 **Headphones report** 会很有帮助，能用不能用都欢迎。更早的 LHDC 版本（3.0、4.0）不支持。
- Blue Bloom 依赖 macOS 私有接口，系统更新可能让它失效。遇到这种情况，关掉或退出 Blue Bloom 即可。

## 安装

### 下载

1. 从 [Releases](https://github.com/bluebloom-app/bluebloom/releases) 下载 `BlueBloom-<版本>.dmg`，打开后把 Blue Bloom 拖进「应用程序」。
2. 打开 Blue Bloom。它还没有用 Apple 开发者 ID 签名，第一次打开会被 macOS 拦下：到**系统设置 › 隐私与安全性**里点**仍要打开**。
3. 允许访问蓝牙，阅读首次说明，按提示安装 Blue Bloom 音频设备，需要输入一次管理员密码。

由于还没有开发者 ID 签名，每次更新后 macOS 都会重新询问蓝牙权限。如果开启了**将耳机按键用作媒体键**，更新后可能还需要在**辅助功能**中重新授权。

### 从源码构建

你需要 Xcode 26 或更高版本，以及 [Bazelisk](https://github.com/bazelbuild/bazelisk)（`brew install bazelisk`）。

```sh
git clone https://github.com/bluebloom-app/bluebloom.git
cd bluebloom
tools/install-app.sh
```

`install-app.sh` 会构建 app、安装到 `/Applications`（替换已有的那份）并打开。

## 使用

- 点菜单栏的 Blue Bloom 图标：打开或关闭、选择耳机，在推流卡片里切换编码或音质。
- 选择耳机或点**连接**时，Blue Bloom 才会去连接；耳机自己连上 Mac 时（比如开机后）也会接管。它不会自行连接或重试。
- **设置**里有通用、编码、音频、设备、插件、高级、关于几页。
- 想彻底移除，用**设置 › 高级 › 卸载 Blue Bloom…**：删除音频设备、AWDL 辅助程序（如已安装）、登录项、设置和日志，再把 app 移到废纸篓。

## 报告问题

开发者手上没有大多数耳机，能不能修好全靠日志。

1. 出问题后尽快打开**设置 › 高级 › 导出诊断信息…**，它会在桌面保存 `BlueBloom-Diagnostics-<日期>.zip`，里面有 Blue Bloom 的日志和最近两小时的 macOS 蓝牙日志。蓝牙地址已打码，设备名称会保留。
2. 用 **Bug report** 表单[提交 issue](https://github.com/bluebloom-app/bluebloom/issues/new/choose)，附上这个 zip；表单里还要贴上**复制诊断信息**得到的摘要。

非常欢迎报告还没测过的耳机：**Headphones report** 表单用来收集 Blue Bloom 在你的耳机上的表现，好坏都可以。可以用中文写。

Blue Bloom 为业余时间维护的开源项目，Issue 回复与 PR 审阅随缘进行，可能需要数周时间。

## 开发

```sh
bazel build //App:BlueBloom //CLI:bluebloom
bazel run //tools/codectest:sbc_roundtrip    # 另有 aac_roundtrip、ldac_roundtrip、lhdcv5_conformance
```

如需构建带符号裁剪与 Swift `-Osize` 优化的瘦身发布包（`tools/install-app.sh` 已默认使用 `--config=release`）：

```sh
bazel build --define=private_codecs=0 --config=release //App:BlueBloom
```

命令行工具 `bluebloom` 主要供开发使用：

```sh
bazel-bin/CLI/bluebloom list                 # 已配对的设备
bazel-bin/CLI/bluebloom probe "<设备名>"      # 耳机声明的编码
bazel-bin/CLI/bluebloom codectest            # 不用耳机，用每种编码编一段测试音
```

界面文字用 String Catalog 做本地化。改了界面文字后运行 `zsh tools/i18n/update-strings.sh`，把翻译写进 `tools/i18n/translations/<语言>.json`，再运行 `python3 tools/i18n/apply-translations.py`。

## 许可证

Blue Bloom 以 [MIT 许可证](LICENSE)发布。其中包含的第三方代码各有自己的许可证（Apache 2.0、BSD 3-Clause 和 LGPL 2.1），详见 [`third_party/README.md`](third_party/README.md)。app 的**设置 › 关于**里有完整声明。

LDAC 是 Sony Corporation 的商标。LHDC 是 Savitech Corporation 的商标。aptX 是 Qualcomm Technologies, Inc. 的商标。Samsung 和 Galaxy Buds 是 Samsung Electronics Co., Ltd. 的商标。Bluetooth 是 Bluetooth SIG, Inc. 的注册商标。其他名称归各自所有者。Blue Bloom 与上述公司没有关联，也未获其认可或认证，按原样提供，不做任何担保。
