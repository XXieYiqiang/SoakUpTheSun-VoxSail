# 声帆构建指南

[返回 README](../README.md) · [兼容构建](#兼容构建) · [固定签名安装](#固定签名安装) · [代码导览](#代码导览)

以下步骤适用于 **VoxSail 0.7.11（57）**。应用最低支持 macOS 14，Swift Package 要求 Swift 6 工具链。运行 `swift --version` 查看编译器版本。首次构建需要 Xcode 或 Command Line Tools。

## 兼容构建

当前源码已限定 `SailCore.SpeechChannel` 的模块名，并拆分了实时对话页的模型名称表达式。使用 Swift 6.3.3 时可以直接构建。

**1. 获取源码。** 已经克隆项目的读者直接进入仓库根目录即可。

```sh
git clone https://github.com/XXieYiqiang/SoakUpTheSun-VoxSail.git
cd SoakUpTheSun-VoxSail
```

**2. 编译并自检。** 如果计划使用固定签名，请改为执行[固定签名安装](#固定签名安装)。

```sh
VOXSAIL_ENGINE=swift Scripts/package.sh --native &&
Scripts/verify.sh --native &&
open dist/声帆.app
```

`--native` 构建与当前 Mac 处理器匹配的应用，`--universal` 同时包含 Apple 芯片和 Intel 两种架构。`VOXSAIL_ENGINE=swift` 选择 Swift 计算核心和系统 WebKit 通道，即使已安装 Rust 也能使用。

**3. 安装应用。** 退出刚启动的声帆，运行 `open dist`，把「声帆」拖入「应用程序」目录。先完成自检再移动应用，因为脚本需要比对压缩包和应用本体。

## 固定签名安装

如果经常从源码更新，可以在首次安装时配置固定签名。下面第一条命令会在登录钥匙串创建或复用声帆专用的本机代码签名身份。第二条命令构建通用应用，安装到 `~/Applications/声帆.app`。本机签名不等同于 Apple 公证。

```sh
Scripts/signing.sh setup
VOXSAIL_ENGINE=swift Scripts/install-local.sh
```

之后更新时，先退出声帆，在新源码目录中运行第二条命令。执行 `Scripts/signing.sh status` 可以核对签名身份和安装位置。

## 常见问题

- **提示「检测到已安装的声帆」或签名不一致。** 脚本会保护 `~/Applications/声帆.app`。如果确认原来装的是临时签名版，请先退出并把旧版移到其他位置备份，再重新打包。已有固定身份时，请先核对原签名。
- **找不到原生 UDP 选项。** Swift 版本使用系统 WebKit。选择 Rust 计算核心并启用原生 WebRTC 需要 Rust 1.95 或更高版本。使用 `VOXSAIL_ENGINE=rust Scripts/package.sh --native` 时，首次构建可能需要联网获取 [Cargo.lock](../RustCore/Cargo.lock) 中的依赖。

## 本机自检

在仓库根目录运行离线回归。第一条命令测试口令、练习区操作、任务切换和实时事件乱序。第二条单独测量优化构建的解析、流式回复、定位和帧比较耗时。所有模型回复和通话事件都来自合成样例，无需密钥、录屏或麦克风权限。

```sh
VOXSAIL_ENGINE=swift Scripts/swift.sh test
VOXSAIL_ENGINE=swift VOXSAIL_BENCHMARK=1 Scripts/swift.sh test -c release -Xswiftc -enable-testing --filter localLatency
```

基准先预热一次，再测 31 批。输出的 `p50_us` 和 `p95_us` 是每批单次平均耗时的中位数和第 95 百分位，单位为微秒。比较改动时请使用同一台机器、编译参数和输入，并核对 `checksum`。这些时间不包括网络或模型推理。

在有图形桌面的 Mac 上，可在第一条命令前加 `VOXSAIL_TEST_UI=1`，离屏测试主窗口和浮窗的指令输入框。测试会模拟输入拼音、取消选字、确认汉字和清空正文，无需切换系统输入法。启用后脚本会串行运行测试，避免 AppKit 启动影响其他测试的计时。

若要让系统 Vision 识别合成页面，在第一条命令前加 `VOXSAIL_TEST_VISION=1`。通话入口的内存回放依赖调试构建，发布构建仍会验证转写判定和动作解析。测试范围、实测结果和对照方法见[性能与准确度回归](PERFORMANCE.md)。

[发布包检查脚本](../Scripts/verify.sh)会验证压缩包、签名、架构和通话通道，并用静音和合成画面测试 WebRTC。需要单独检查时，可在带图形桌面的会话中运行以下命令。

```sh
app="dist/声帆.app/Contents/MacOS/VoxSail"
"$app" --plan '打开日历'
"$app" --check-media
"$app" --render-ui "$PWD/artifacts/readme-preview"
```

`--plan` 只预览步骤。`--check-media` 使用本机合成应答，不会建立真实 API 通话。README 中的图标、主窗口及确认浮窗来自[内置界面预览](../Sources/VoxSail/Diagnostics/Rendering.swift)，通话浮窗可通过追加 `--live-only` 生成。

## 代码导览

| 目录 | 职责 |
| --- | --- |
| [VoxSail](../Sources/VoxSail) | SwiftUI 窗口、浮窗、对话设置和会话记录 |
| [SailCore](../Sources/SailCore) | 中文指令解析、任务规划、逐步确认和任务切换 |
| [MacBridge](../Sources/MacBridge) | 屏幕识别、键鼠操作、语音输入与 WebRTC |
| [RustCore](../RustCore) | 可选的图像计算和原生 WebRTC 通道 |
| [Scripts](../Scripts) | 构建、签名、打包与自检 |
| [VoxSailTarget](../Sources/VoxSailTarget) | 独立的试验窗口，用于检查跨进程的屏幕识别与操作 |

可选原生媒体组件的第三方许可见 [WebRTC Notices](../Resources/WebRTC-Notices.txt) 和 [Apache 2.0 文本](../Resources/Apache-2.0.txt)。
