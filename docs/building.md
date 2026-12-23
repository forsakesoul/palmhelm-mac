English | [中文](building.zh-CN.md)

## Building from source

This repository contains the Mac app source. It is not the whole system: the Bridge is distributed as a separate binary, and the shared client package is a separate repository. The steps below build the app from a clean checkout.

1. Tools: Xcode with the Swift 6 toolchain, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and `shasum`/`curl` (both ship with macOS).
2. Fetch the Bridge binary. `scripts/bridge.env` pins the version, the download URL, and the expected SHA-256 of the Apple silicon build. The script refuses to run while the checksum is still a placeholder.
   ```sh
   scripts/bundle-bridge.sh
   ```
   The Bridge licence and third-party notices are fetched and checked the same way (the URLs and checksums are in `scripts/bridge.env`). Maintainers who build the Bridge themselves can instead copy the binary from a local `palmhelm-bridge` checkout (`dist/` produced by `scripts/build.sh`, checked against its `SHA256SUMS`); the licence files are still fetched from the pinned URLs:
   ```sh
   scripts/bundle-bridge.sh --from-dist /path/to/palmhelm-bridge
   ```
   `scripts/build-release-mac.sh` and `scripts/package-mac.sh` use the same local copy when `PALMHELM_BRIDGE_DIST=/path/to/palmhelm-bridge` is set.
3. Generate the project and build. `PalmhelmKit` is resolved from the tag pinned in `project.yml` (`exactVersion`) of [forsakesoul/palmhelm-kit](https://github.com/forsakesoul/palmhelm-kit).
   ```sh
   xcodegen generate
   xcodebuild build -project PalmhelmMac.xcodeproj -scheme PalmhelmMac -configuration Debug \
     -destination 'platform=macOS' -derivedDataPath build/dd \
     CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
   open build/dd/Build/Products/Debug/Palmhelm.app
   ```
   `CODE_SIGN_IDENTITY=-` makes an ad-hoc local signature. The project's default is Automatic signing with the `Apple Development` identity and the team in `project.yml`; to use your own team, set `DEVELOPMENT_TEAM=<your Team ID>` and `CODE_SIGN_STYLE=Automatic` instead.

Running a development build next to the installed app: the bundle identifier selects the data directory, the default port, and the Keychain service name, so the two do not share state. Change `PRODUCT_BUNDLE_IDENTIFIER` for your build to get a separate identifier:

- Data directory and port (`PalmhelmMac/Engine/EngineSettings.swift`): the app with bundle identifier `com.forsakesoul.palmhelm.mac` uses `~/.palmhelm-bridge` and port 47821; any other identifier uses `~/Library/Application Support/Palmhelm-dev/bridge` and port 47831. A port that is already in use can be changed with `defaults write <your bundle identifier> engine.port -int <port>`.
- Keychain service name (`PalmhelmMac/Core/KeychainStore.swift`): derived from the bundle identifier, so each identifier has its own secrets.

Use `scripts/test-mac.sh` for tests rather than launching a build, so test runs never write to the installed app's data directory.

## Tests

Run the Mac tests through the script, which gives the test host its own bundle identifier so it never shares preferences with the installed app:

```sh
scripts/test-mac.sh -derivedDataPath build/dd-test CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
```

Some tests need a running test Bridge and are skipped unless `TEST_RUNNER_PALMHELM_E2E_SERVER` points to one. Tests that host a real window need the test host to be the frontmost app, so they skip in a session without focus (background, headless or remote). The shared `PalmhelmKit` tests live in the Kit repository.

## Layout

- `PalmhelmMac/Engine`: `BridgeEngine` (child-process lifecycle, logs, port file), `EngineSettings` (settings to environment variables), `HookClient` (hook key on loopback: issue codes, list and revoke devices).
- `PalmhelmMac/App`: `MacSession` (pairs with the bundled Bridge or, in remote mode, another Mac's Bridge; state and event streams, approvals, sending), `ConnectionModeSwitcher` (the single entry for switching between local and remote mode), app entry and menu bar. In local mode, quitting asks for confirmation and stops the Bridge by default; with "The Bridge keeps running in the background after Palmhelm quits" enabled, the next launch takes over the running Bridge (`BridgeEngine.takeOverRunningBridge`). Remote mode runs no local Bridge, so quitting does not stop a Bridge on either Mac.
- `PalmhelmMac/Features`: main window, pairing sheet and device table, usage, settings.
- `PalmhelmMac/Notch`: non-activating overlay at the top centre with hover approvals.

## Versions

The version shown to users, 1.0, is `CFBundleShortVersionString` in `PalmhelmMac/Info.plist`. The build number is `CURRENT_PROJECT_VERSION` in `project.yml`; the packaging scripts read it from there, and `PALMHELM_BUILD_NUMBER` overrides it. It is not derived from the commit count, because the public repository starts from a single commit.
