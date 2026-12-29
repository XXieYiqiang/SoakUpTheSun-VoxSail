<p align="center">
  <img src="docs/images/voxsail.png" alt="声帆图标" width="96" height="96">
</p>

<h1 align="center">声帆 VoxSail</h1>

<p align="center">
  用中文语音或文字操作 Mac。声帆可以标出屏幕上的目标，也可以在你确认后执行操作。
</p>

<p align="center">
  <strong>macOS 14+</strong> · <a href="#安装">从源码安装</a> · <a href="#第一条指令">快速上手</a> · <a href="#实时对话">实时对话</a> · <a href="#快捷键">快捷键</a> · <a href="#权限与隐私">权限与隐私</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/tasks-dark.png">
    <img src="docs/images/tasks-light.png" width="740" alt="声帆的实时对话窗口中有两项暂存任务，指令框里是「回到最初的任务」">
  </picture>
  <br>
  <sub>临时插入一件事？试试「换个任务，打开日历」。查完再说「回到最初的任务」。</sub>
</p>

## 安装

声帆 0.7.11 需要 macOS 14 或更高版本，以及带 Swift 6 的 Xcode 或 Command Line Tools。下面的构建方式使用系统 WebKit 通话，无需安装 Rust。

先运行 `swift --version` 查看版本。当前源码已兼容 Swift 6.3.3，可在终端运行以下命令。

```sh
git clone https://github.com/XXieYiqiang/SoakUpTheSun-VoxSail.git
cd SoakUpTheSun-VoxSail
VOXSAIL_ENGINE=swift Scripts/package.sh --native &&
LC_ALL=C Scripts/verify.sh --native &&
open dist/声帆.app
```

确认可以启动后，退出声帆，把 `dist/声帆.app` 拖入「应用程序」目录。默认使用临时签名，更新时可能需要重新授权。经常从源码更新的用户可选择[固定签名安装](docs/BUILDING.md#固定签名安装)。

## 第一条指令

**试试本地指令，无需 API 密钥。** 在「实时对话」的输入框键入 `打开日历`，保留默认的「逐步确认」，按 <kbd>Return</kbd>。核对浮窗里的动作后，点「确认这一步」即可。整个过程不用开始通话。

<p align="center">
  <img src="docs/images/confirm.png" width="420" alt="确认浮窗示例，声帆准备点按「出海清单」，可以确认这一步或取消">
</p>

| 想做什么 | 试试这条指令 |
| --- | --- |
| 在屏幕上找按钮 | `标出「搜索」` |
| 在当前应用里查找文字 | `按 Command+F，然后输入 声帆` |
| 在备忘录中记下会议时间 | `打开备忘录，然后按 Command+N，然后输入 今天下午三点开会` |
| 切回已取名为「行程」的暂存任务 | `返回名为行程的任务` |

点输入框右侧的麦克风可以听写，检查文字后再提交。左侧菜单提供三种操作模式。

- **只做指引**会标出目标位置，由你动手。
- **逐步确认**让你先核对目标和动作，每次只批准当前一步。
- **自动操作**直接执行明确要求的动作，包括发送和删除。

在逐步确认或自动操作模式下，单独提交 \`打开日历\`、\`请向下滚动三行\` 这类明确指令时，声帆可以直接在本机规划，省去一次联网等待。仅限已识别的应用名和指定了行数的滚动指令。实时对话、设置了额外规划说明或需要理解屏幕内容的任务仍使用原有规划流程。

<details>
<summary>只想预览步骤，不想真的操作桌面？</summary>

在终端运行以下命令。示例使用当前用户的「应用程序」目录。如果安装在系统「应用程序」目录，把第一行中的 `$HOME/Applications` 改为 `/Applications`。

```sh
app="$HOME/Applications/声帆.app/Contents/MacOS/VoxSail"
"$app" --plan '打开日历'
"$app" --plan-voice '点击搜索框，然后输入声帆，最后点击查询'
```

`--plan` 解析文字指令，`--plan-voice` 用文字模拟口述。两者都不会执行动作、读取屏幕、录音或联网。第二条命令会输出以下步骤。

```text
口述分步填写。每一步都需要重新确认。
仅预览 3 步，未执行、未识屏、未联网。
1. 点按「搜索框」
2. 输入「声帆」
3. 点按「查询」
```

预览只检查指令能否拆解，实际执行时还要在当前窗口找到对应控件。

</details>

## 实时对话

想问「这个选项在哪里？」时，可以让声帆看着屏幕提供建议。只想聊天时，也能关闭画面共享。

1. 在「模型与用量」中选择**实时对话**和**任务规划**服务。前者负责通话，后者根据指令和屏幕信息规划动作。
2. 填写并保存 API 密钥。默认的 OpenAI 组合共用一个密钥。使用百炼预设时还需填写北京地域的 Workspace ID，千问 Omni 实时对话目前为实验功能。
3. 在「实时对话」右上角打开「对话设置」。默认会把麦克风声音和所选屏幕画面共享给实时服务。要用**纯语音**，先开启「实时通话仅提供建议」，再关闭「共享屏幕」。
4. 确认共享范围和通话时长，按提示授权后点击「开始对话」。通话会产生 API 用量。「实时通话仅提供建议」只影响通话，文字指令仍按输入框左侧的模式执行。

<p align="center">
  <img src="docs/images/call.png" width="376" alt="代操作通话浮窗，右侧依次是结束并编辑、暂停任务、停止当前任务和红色的结束共享按钮">
</p>

> [!IMPORTANT]
> 要**立即停止并结束共享**，按 <kbd>Control</kbd> + <kbd>Option</kbd> + <kbd>.</kbd>，或点击浮窗的结束按钮。
>
> 在允许代为操作的通话中，一秒内连按两次 <kbd>Esc</kbd> 会停止任务并清除标注，**屏幕和麦克风仍在共享**。

<details>
<summary>自定义接口与用量</summary>

- **实时对话**支持自定义 WebRTC 接口。选择 Live Sessions 或 Omni Realtime，填入完整的 HTTPS 接口地址和模型 ID。
- **任务规划**支持 Responses 或 Chat Completions。填写包含版本路径的 HTTPS 基础地址，模型需支持图片和流式输出。
- 「测试规划 API」只发送固定的测试文字，会产生用量，不能验证通话是否可用。规划预算不包括实时通话和辅助判断的费用。

</details>

## 快捷键

| 默认组合 | 操作 |
| --- | --- |
| <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>空格</kbd> | 按住说话 |
| <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>S</kbd> | 开启或关闭连续聆听 |
| <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>K</kbd> | 在当前应用上方打开浮动输入框 |
| <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>↩</kbd> | 确认当前一步 |
| <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>.</kbd> | 立即停止 |

⌃ 表示 Control，⌥ 表示 Option。快捷键冲突时，可在「语音与快捷键」切换组合或改用 F6–F10。关掉主窗口后，声帆仍在菜单栏运行。

## 权限与隐私

可以在侧栏「系统权限」中按需授权。只用键盘输入指令时，可以不开麦克风。

| macOS 权限 | 用途 |
| --- | --- |
| 麦克风、语音识别 | 麦克风用于听写和通话，Apple 语音识别用于把声音转成指令 |
| 屏幕与系统录音 | 查找目标、核对位置和共享画面。仅采集图像，不采集系统声音 |
| 辅助功能 | 检查输入焦点，执行点按、滚动和文字输入 |
| 输入监控 | 检测人工接管和连续两次 Esc |

**哪些数据会离开 Mac？**

- 桌面语音指令默认使用 Apple 本机识别。开启在线转写后，录音会发给所选服务。在线连续聆听会先上传录音再检查唤醒词，可能包含附近的谈话。
- 保存模型配置后，即使没有开始通话，规划服务也可能收到文字指令、截图、窗口文字和操作结果。

**本机会保留什么？**

- API 密钥保存在本机钥匙串。实时任务默认在内存中保留最近画面，最多 40 张缩略图、合计 8 MB，可在「语音与快捷键」关闭。
- 暂存任务在本机保留一小时。退出应用后，任务详情会清空。时延诊断默认保留 3 天，本机任务统计默认关闭，两者可在「会话记录」中单独管理。

## 参与开发

[构建指南](docs/BUILDING.md)介绍了源码结构、签名和自检。遇到问题可以[提交 Issue](https://github.com/XXieYiqiang/SoakUpTheSun-VoxSail/issues)，附上 macOS 版本、声帆版本和复现步骤。请先移除 API 密钥和截图中的个人信息。
