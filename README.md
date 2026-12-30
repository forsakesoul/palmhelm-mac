<div align="center">

# Palmhelm for Mac

English | [中文](README.zh-CN.md)

**Watch and steer the coding agents running in your terminal, from your iPhone and Mac.**

[Download](#download) · [Building from source](docs/building.md) · [Docs](#documentation)

</div>

Palmhelm for Mac is the desktop app of Palmhelm, and this repository is its source code. Installers, the download page and the changelog are in [palmhelm](https://github.com/forsakesoul/palmhelm).

<img src="docs/media/readme-mac.jpg" alt="Palmhelm for Mac main window with demo data: the session list on the left and the agent conversation on the right (the interface shown is in Chinese)" width="700">

## Features

- Runs the Palmhelm Bridge as a child process.
- Shows the conversations, approval requests, Herdr panes, pairing and devices, usage, and settings for the coding agents (Claude Code, Codex and others) that run in Herdr panes on your Mac or are started with `ph`, and for Claude Code and Codex running in Rex.
- [Remote mode](docs/remote-mode.md): view and control the sessions on another Mac.
- Shares the `PalmhelmKit` package with the iPhone app.

## Requirements

- An Apple silicon Mac running macOS 15 or later.
- One of these: agents running in [Herdr](https://herdr.dev) panes, Claude Code or Codex running in Rex (with that agent's approval hook turned on, which is how Palmhelm finds the session), or Claude Code or Codex started with `ph claude` or `ph codex` in any terminal (install `ph` on your Mac in Settings → Engine → Terminal command). Other terminal sessions can't receive messages from Palmhelm.

> [!IMPORTANT]
> A newly paired device is read-only. To send messages and answer approvals from it, set it to "Can control" in the device table of the Mac's "Pair new device" window.

## Download

Download the signed, notarized installer from [Releases](https://github.com/forsakesoul/palmhelm/releases) or the [download page](https://forsakesoul.github.io/palmhelm/). The release notes are in the [English changelog](https://github.com/forsakesoul/palmhelm/blob/main/CHANGELOG.md) and the [中文更新日志](https://github.com/forsakesoul/palmhelm/blob/main/CHANGELOG.zh-CN.md).

To build it yourself, see [Building from source](docs/building.md).

## Documentation

| Document | Contents |
|---|---|
| [Remote mode](docs/remote-mode.md) | Using one Mac as a client of another |
| [Building from source](docs/building.md) | Build, development builds, tests, layout, versions |
| [docs/security-and-privacy.md](docs/security-and-privacy.md) (in Chinese) | Security and privacy: where data is stored, network use, permission boundaries, logging |
| [docs/tailscale.md](docs/tailscale.md) (in Chinese) | Reaching the Mac from an iPhone away from the local network with Tailscale |
| [docs/private-derp.md](docs/private-derp.md) (in Chinese) | Running your own Tailscale DERP relay when Tailscale has to relay and its relays are far away |

## Licence and trademarks

The source code in this repository is licensed under the Apache License, Version 2.0 (see [LICENSE](LICENSE)). Palmhelm Bridge is a separate, proprietary binary and is not covered by that licence. Its licence is [LICENSE-palmhelm-bridge.txt](https://github.com/forsakesoul/palmhelm/releases/download/bridge-0.3.28/LICENSE-palmhelm-bridge.txt), and the third-party notices for it are in [THIRD_PARTY_NOTICES.txt](https://github.com/forsakesoul/palmhelm/releases/download/bridge-0.3.28/THIRD_PARTY_NOTICES.txt); both are shipped inside the app. The Palmhelm name and logo are not licensed under Apache-2.0; using them for a different product needs permission.

## Security

Report vulnerabilities privately through GitHub's private vulnerability reporting, as described in [SECURITY.md](SECURITY.md). Do not open a public issue for them.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).
