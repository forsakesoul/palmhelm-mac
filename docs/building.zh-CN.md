[English](building.md) | 中文

## 从源码构建

本仓库只包含 Mac 应用源码，不是完整系统：Bridge 以单独的二进制分发，共享的客户端包位于另一个仓库。下面的步骤从干净的 checkout 构建应用。

1. 工具：带 Swift 6 工具链的 Xcode、[XcodeGen](https://github.com/yonaskolb/XcodeGen)，以及 `shasum`/`curl`（两者随 macOS 提供）。
2. 获取 Bridge 二进制。`scripts/bridge.env` 固定了版本、下载地址以及 Apple 芯片版本的预期 SHA-256。如果校验值仍是占位值，脚本会拒绝运行。
   ```sh
   scripts/bundle-bridge.sh
   ```
   Bridge 的许可文件与第三方声明同样下载并校验（地址与校验值在 `scripts/bridge.env` 中）。自行构建 Bridge 的维护者也可以改为从本地 `palmhelm-bridge` 仓库复制二进制（使用 `scripts/build.sh` 生成的 `dist/`，并对照其 `SHA256SUMS` 校验）；许可文件仍从固定地址获取：
   ```sh
   scripts/bundle-bridge.sh --from-dist /path/to/palmhelm-bridge
   ```
   当设置了 `PALMHELM_BRIDGE_DIST=/path/to/palmhelm-bridge` 时，`scripts/build-release-mac.sh` 与 `scripts/package-mac.sh` 使用同一份本地副本。
3. 生成工程并构建。`PalmhelmKit` 从 [forsakesoul/palmhelm-kit](https://github.com/forsakesoul/palmhelm-kit) 解析，标签固定在 `project.yml`（`exactVersion`）中。
   ```sh
   xcodegen generate
   xcodebuild build -project PalmhelmMac.xcodeproj -scheme PalmhelmMac -configuration Debug \
     -destination 'platform=macOS' -derivedDataPath build/dd \
     CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
   open build/dd/Build/Products/Debug/Palmhelm.app
   ```
   `CODE_SIGN_IDENTITY=-` 生成临时的本地签名（ad-hoc）。工程默认使用自动签名，身份为 `Apple Development`，团队写在 `project.yml` 中；若要使用你自己的团队，请改为设置 `DEVELOPMENT_TEAM=<你的 Team ID>` 与 `CODE_SIGN_STYLE=Automatic`。

与已安装的应用并存运行开发版：bundle identifier 决定数据目录、默认端口和钥匙串服务名，因此两者不共享状态。为你的构建修改 `PRODUCT_BUNDLE_IDENTIFIER` 即可得到独立的 identifier：

- 数据目录与端口（`PalmhelmMac/Engine/EngineSettings.swift`）：bundle identifier 为 `com.forsakesoul.palmhelm.mac` 的应用使用 `~/.palmhelm-bridge` 与端口 47821；其它 identifier 使用 `~/Library/Application Support/Palmhelm-dev/bridge` 与端口 47831。如果端口已被占用，可用 `defaults write <你的 bundle identifier> engine.port -int <端口>` 修改。
- 钥匙串服务名（`PalmhelmMac/Core/KeychainStore.swift`）：由 bundle identifier 派生，因此每个 identifier 有各自的凭据。

测试请使用 `scripts/test-mac.sh`，而不是启动一个构建，这样测试运行不会写入已安装应用的数据目录。

## 测试

通过脚本运行 Mac 测试。脚本会为测试宿主设置独立的 bundle identifier，因此不会与已安装的应用共享偏好设置：

```sh
scripts/test-mac.sh -derivedDataPath build/dd-test CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
```

部分测试需要正在运行的测试 Bridge；除非 `TEST_RUNNER_PALMHELM_E2E_SERVER` 指向它，否则这些测试会被跳过。承载真实窗口的测试要求测试宿主处于前台，在没有焦点的会话（后台、无界面或远程）里会跳过。共享的 `PalmhelmKit` 测试位于 Kit 仓库中。

## 目录结构

- `PalmhelmMac/Engine`：`BridgeEngine`（子进程生命周期、日志、端口文件）、`EngineSettings`（设置到环境变量的映射）、`HookClient`（回环上的钩子密钥：签发配对码、列出与撤销设备）。
- `PalmhelmMac/App`：`MacSession`（与内置 Bridge 配对，远程模式下与另一台 Mac 的 Bridge 配对；状态与事件流、审批、发送）、`ConnectionModeSwitcher`（本机与远程模式切换的唯一入口）、应用入口与菜单栏。本机模式下，退出时会询问确认，默认同时停止 Bridge；若启用「退出 Palmhelm 后 Bridge 继续在后台运行」，下次启动会接管正在运行的 Bridge（`BridgeEngine.takeOverRunningBridge`）。远程模式不运行本机 Bridge，退出不会停止任何一台 Mac 上的 Bridge。
- `PalmhelmMac/Features`：主窗口、配对面板与设备表、用量、设置。
- `PalmhelmMac/Notch`：位于顶部中央、不抢焦点的浮层，支持悬停审批。

## 版本

展示给用户的版本 1.0 来自 `PalmhelmMac/Info.plist` 中的 `CFBundleShortVersionString`。构建号来自 `project.yml` 中的 `CURRENT_PROJECT_VERSION`；打包脚本从那里读取，`PALMHELM_BUILD_NUMBER` 可以覆盖它。它不是由提交数推导的，因为公开仓库从单个提交开始。
