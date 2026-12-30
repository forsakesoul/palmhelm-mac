<div align="center">

# Palmhelm for Mac

[English](README.md) | 中文

**在 iPhone 和 Mac 上指挥终端里的编码 agent。**

[下载](#下载) · [从源码构建](docs/building.zh-CN.md) · [文档](#文档)

</div>

Palmhelm for Mac 是 Palmhelm 的桌面端，本仓库是它的源码。安装包、下载页和更新日志在 [palmhelm](https://github.com/forsakesoul/palmhelm)。

<img src="docs/media/readme-mac.jpg" alt="Palmhelm for Mac 主窗口（演示数据）：左侧是会话列表，右侧是 agent 对话" width="700">

## 特性

- 把 Palmhelm Bridge 作为子进程运行。
- 显示你 Mac 上 Herdr 窗格中运行或用 `ph` 启动的编码 agent（Claude Code、Codex 等），以及在 Rex 里运行的 Claude Code、Codex 的对话、审批、窗格、配对与设备、用量和设置。
- [远程模式](docs/remote-mode.zh-CN.md)：查看并操作另一台 Mac 上的会话。
- 与 iPhone 应用共享 `PalmhelmKit` 包。

## 要求

- Apple 芯片的 Mac，macOS 15 或更高版本。
- 以下任一运行方式：在 [Herdr](https://herdr.dev) 窗格里运行的 agent；在 Rex 里运行的 Claude Code、Codex（需打开对应的审批钩子，Palmhelm 靠它发现会话）；在任意终端用 `ph claude` 或 `ph codex` 启动的 Claude Code、Codex（在 Mac 的「设置 → 引擎 → 终端命令」安装 `ph`）。其他终端会话不能接收 Palmhelm 发出的消息。

> [!IMPORTANT]
> 新配对的设备默认只读。要从它发消息和审批，需要在 Mac「配对新设备」窗口的设备表里把它改成「可控」。

## 下载

从 [Releases](https://github.com/forsakesoul/palmhelm/releases) 或[下载页](https://forsakesoul.github.io/palmhelm/)下载已签名、已公证的安装包。发行说明见[英文更新日志](https://github.com/forsakesoul/palmhelm/blob/main/CHANGELOG.md)和[中文更新日志](https://github.com/forsakesoul/palmhelm/blob/main/CHANGELOG.zh-CN.md)。

想自己构建，见[从源码构建](docs/building.zh-CN.md)。

## 文档

| 文档 | 内容 |
|---|---|
| [远程模式](docs/remote-mode.zh-CN.md) | 把一台 Mac 当作另一台 Mac 的客户端 |
| [从源码构建](docs/building.zh-CN.md) | 构建、并存开发版、测试、目录结构、版本 |
| [docs/security-and-privacy.md](docs/security-and-privacy.md) | 安全与隐私：数据存放位置、网络使用、权限边界、日志 |
| [docs/tailscale.md](docs/tailscale.md) | 外出时在局域网之外通过 Tailscale 连接 Mac |
| [docs/private-derp.md](docs/private-derp.md) | Tailscale 走中继、官方中继又离得远时，自建 DERP 中继 |

## 许可与商标

本仓库的源码以 Apache License, Version 2.0 授权（见 [LICENSE](LICENSE)）。Palmhelm Bridge 是独立的专有二进制，不适用该许可。它的许可是 [LICENSE-palmhelm-bridge.txt](https://github.com/forsakesoul/palmhelm/releases/download/bridge-0.3.28/LICENSE-palmhelm-bridge.txt)，相关第三方声明见 [THIRD_PARTY_NOTICES.txt](https://github.com/forsakesoul/palmhelm/releases/download/bridge-0.3.28/THIRD_PARTY_NOTICES.txt)；两者都随应用一起分发。Palmhelm 的名称和标识不在 Apache-2.0 授权范围内；将其用于其它产品需要取得许可。

## 安全

请通过 GitHub 的私密漏洞报告（private vulnerability reporting）报告漏洞，具体见 [SECURITY.md](SECURITY.md)。请勿为此开公开 issue。

## 贡献

见 [CONTRIBUTING.md](CONTRIBUTING.md)。
