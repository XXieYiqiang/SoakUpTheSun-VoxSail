# 声帆构建指南

[返回 README](../README.md) · [兼容构建](#兼容构建) · [固定签名安装](#固定签名安装) · [代码导览](#代码导览)

以下步骤适用于 **VoxSail 0.7.25（71）**。应用最低支持 macOS 14，Swift Package 要求 Swift 6 工具链。运行 `swift --version` 查看编译器版本。首次构建需要 Xcode 或 Command Line Tools。

## 兼容构建

在 Apple 芯片、macOS 26.5.1 和 Swift 6.3.3 上，直接编译会遇到两个问题。

- `SpeechChannel` 和 macOS SDK 的同名类型冲突，需要指定为 `SailCore.SpeechChannel`。
- `DuplexPane.swift` 里显示模型名称的字符串表达式会导致类型检查超时，拆成几段即可。

**1. 获取源码。** 已经克隆项目的读者直接进入仓库根目录即可。

```sh
git clone https://github.com/XXieYiqiang/SoakUpTheSun-VoxSail.git
cd SoakUpTheSun-VoxSail
```

**2. 在副本中处理兼容问题。** 下面的 macOS 命令从当前 Git 提交导出一份源码，所有替换都只作用于副本。副本不包含尚未提交的工作区更改。其他版本请先确认这两个问题是否仍然存在。

```sh
mkdir -p artifacts &&
build_dir="$(mktemp -d "$PWD/artifacts/voxsail.XXXXXXXX")" &&
git archive HEAD Package.swift Resources Scripts Sources RustCore | tar -x -C "$build_dir" &&
cd "$build_dir" &&
sed -i '' 's/SpeechChannel/SailCore.SpeechChannel/g' \
  Sources/MacBridge/VoiceInput.swift Sources/MacBridge/ScreenCall.swift \
  Sources/VoxSail/Services/Connections.swift &&
sed -i '' 's|Text(voice.model + .*)|let planHost: String = origin == target ? "" : " · " + target\
                            let planSuffix: String = guideOnly ? "" : "   /   " + plan.model + planHost\
                            let modelDescription: String = voice.model + " · " + origin + planSuffix\
                            Text(modelDescription)|' Sources/VoxSail/Views/DuplexPane.swift
```

**3. 编译并自检。** 继续使用当前终端，留在刚创建的构建目录中。如果计划使用固定签名，请改为执行[固定签名安装](#固定签名安装)。

```sh
VOXSAIL_ENGINE=swift Scripts/package.sh --native &&
LC_ALL=C Scripts/verify.sh --native &&
open dist/声帆.app
```

`--native` 构建与当前 Mac 处理器匹配的应用，`--universal` 同时包含 Apple 芯片和 Intel 两种架构。`VOXSAIL_ENGINE=swift` 选择 Swift 计算核心和系统 WebKit 通道，即使已安装 Rust 也能使用。

**4. 安装应用。** 退出刚启动的声帆，运行 `open dist`，把「声帆」拖入「应用程序」目录。使用兼容构建时，`dist` 位于 `$build_dir` 下。先完成自检再移动应用，因为脚本需要比对压缩包和应用本体。

## 固定签名安装

如果经常从源码更新，可以在首次安装时配置固定签名。下面第一条命令会在登录钥匙串创建或复用声帆专用的本机代码签名身份。第二条命令构建通用应用，安装到 `~/Applications/声帆.app`。本机签名不等同于 Apple 公证。

```sh
Scripts/signing.sh setup
VOXSAIL_ENGINE=swift Scripts/install-local.sh
```

之后更新时，先退出声帆，在新源码目录中运行第二条命令。使用 Swift 6.3.3 时，先完成[兼容构建](#兼容构建)的前两步。执行 `Scripts/signing.sh status` 可以核对签名身份和安装位置。

## 常见问题

- **提示「检测到已安装的声帆」或签名不一致。** 脚本会保护 `~/Applications/声帆.app`。如果确认原来装的是临时签名版，请先退出并把旧版移到其他位置备份，再重新打包。已有固定身份时，请先核对原签名。
- **验证脚本提示 `unbound variable`。** 部分系统的 Bash 会把中文标点当成变量名的一部分。用 `LC_ALL=C Scripts/verify.sh --native` 重试。验证通用包时去掉 `--native`。
- **找不到原生 UDP 选项。** Swift 版本使用系统 WebKit。选择 Rust 计算核心并启用原生 WebRTC 需要 Rust 1.95 或更高版本。使用 `VOXSAIL_ENGINE=rust Scripts/package.sh --native` 时，首次构建可能需要联网获取 [Cargo.lock](../RustCore/Cargo.lock) 中的依赖。

## 本机自检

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
