import SwiftUI
import PalmhelmKit

/// 给另一台 Mac 的远程连接链接（纯函数）。
/// 主地址只用 Tailscale MagicDNS 名，不附带局域网地址：远程 Mac 只保存配对时连上的那一个地址，
/// 带上局域网地址会在同一网络下配对时存成局域网 IP，离开这个网络就再也连不上。
/// 用域名而不是 100.x：100.64/10 不在 ATS 的本地网络豁免里，自签证书握手会被系统拒绝；*.ts.net 有 Info.plist 例外。
enum RemoteMacLink {
    enum Blocker: Equatable { case bridgeStopped, notHTTPS, tailscaleOff, noHostname, noCode, expired }

    /// 不能生成链接的第一个原因；nil 表示可以生成。
    static func blocker(code: HookClient.PairCode?, at now: Date, portFile: BridgeEngine.PortFile?) -> Blocker? {
        guard let pf = portFile else { return .bridgeStopped }
        guard pf.transport == "https", pf.tls?.spkiSha256 != nil else { return .notHTTPS }
        guard pf.allBinds.contains(where: { EngineSettings.reachOne($0) == .tailscale }) else { return .tailscaleOff }
        guard host(pf) != nil else { return .noHostname }
        guard let code else { return .noCode }
        return PairingCodeClock.expired(code, at: now) ? .expired : nil
    }

    static func host(_ pf: BridgeEngine.PortFile) -> String? {
        (pf.hostnames ?? []).first { EngineSettings.validHostname($0) }
    }

    static func link(code: HookClient.PairCode?, at now: Date, portFile: BridgeEngine.PortFile?) -> String? {
        guard blocker(code: code, at: now, portFile: portFile) == nil, let pf = portFile, let host = host(pf), let code, let fp = pf.tls?.spkiSha256 else { return nil }
        let fpq = fp.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let ep = "ts:\(host):\(pf.apiPort)".addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: ".-"))) ?? ""
        return "palmhelm://pair?host=\(host)&port=\(pf.apiPort)&code=\(code.code)&tls=1&fp=\(fpq)&ep=\(ep)"
    }
}

/// 远程 Mac 连接：给另一台 Mac 一条经 Tailscale、不在同一网络也能用的配对链接。
/// 从「配对新设备」打开；与那里面向手机、局域网优先的配对链接分开，避免把局域网地址交给远程 Mac。
struct RemoteMacLinkWindow: View {
    @Environment(BridgeEngine.self) private var engine
    @Environment(EngineSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var code: HookClient.PairCode?
    @State private var issuing = false
    @State private var error: LText?
    @State private var copiedAt: Date?

    private var hook: HookClient? {
        guard settings.connectionMode == .local else { return nil }
        return engine.portFile.map { HookClient(dataDir: engine.activeDataDir, hookPort: $0.hookPort) }
    }
    private var short: String? { (engine.portFile?.tls?.spkiSha256).flatMap { SPKI.shortFingerprint(spkiSha256: $0) } }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let now = ctx.date
            let blocker = RemoteMacLink.blocker(code: code, at: now, portFile: engine.portFile)
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    PalmhelmAppIcon(size: 36)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("远程 Mac 连接").font(.title2.weight(.bold))
                        Text("另一台 Mac 经 Tailscale 连到这台 Mac，不在同一网络也能用").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                    }
                    Spacer()
                    if let code, blocker == nil || blocker == .expired {
                        let r = PairingCodeClock.remaining(code, at: now)
                        Text(r == 0 ? String(localized: "已过期，请重新发码") : String(localized: "\(r / 60):\(String(format: "%02d", r % 60)) 后失效 · 一次有效")).font(.caption.monospacedDigit()).foregroundStyle(r == 0 ? AnyShapeStyle(PalmhelmTheme.bad) : PalmhelmTheme.secondaryColorText)
                    }
                }
                if let blocker, blocker != .noCode, blocker != .expired {
                    blockerView(blocker)
                } else {
                    details(now: now, expired: blocker == .expired)
                }
                if let error { Text(error.text).font(.caption).foregroundStyle(PalmhelmTheme.bad) }
                Divider()
                Text("在另一台 Mac 上：设置 › 连接与设备，连接方式选「远程 Mac」，把链接粘贴到「配对链接」，点「使用配对链接」。两台 Mac 都要登录同一个 Tailscale 账号。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
                Text("新连上的 Mac 默认只读；要在那台 Mac 上审批或发消息，到「配对新设备」的设备列表改成可控。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("关闭") { dismiss() }
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .palmhelmPageBackground()
        .task(id: engine.portFile?.hookPort) { // Bridge 起停都会换钩子口：起来后自动发码，停了清空
            guard hook != nil else { code = nil; error = nil; return }
            await issue()
        }
        .palmhelmDefaultButtons()
    }

    @ViewBuilder private func details(now: Date, expired: Bool) -> some View {
        let link = RemoteMacLink.link(code: code, at: now, portFile: engine.portFile)
        let copied = copiedAt.map { now.timeIntervalSince($0) < 2 } ?? false
        HStack {
            Button(copied ? String(localized: "已复制") : String(localized: "复制连接链接")) {
                // 点击时按此刻重新核对，过期的链接不写剪贴板
                guard let text = RemoteMacLink.link(code: code, at: Date(), portFile: engine.portFile) else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copiedAt = Date()
            }
            .palmhelmButtonStyle(.primary)
            .disabled(link == nil)
            Button(issuing ? String(localized: "发码中…") : String(localized: "重新发码")) { Task { await issue() } }.disabled(hook == nil || issuing)
        }
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            row("地址", engine.portFile.flatMap(RemoteMacLink.host) ?? "—")
            row("端口", engine.portFile.map { String($0.apiPort) } ?? "—")
            row("配对码", code.map(\.code) ?? "— — —", dim: expired)
            row("证书短指纹", short ?? "—")
        }
        Text("手动填写时，地址用上面的 .ts.net 域名，不要填 100.x 或局域网 IP。配对时核对短指纹一致再确认。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ label: LocalizedStringKey, _ value: String, dim: Bool = false) -> some View {
        GridRow {
            Text(label).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            Text(value).font(.system(.body, design: .monospaced)).textSelection(.enabled).opacity(dim ? 0.35 : 1)
        }
    }

    @ViewBuilder private func blockerView(_ b: RemoteMacLink.Blocker) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.blockerText(b)).foregroundStyle(PalmhelmTheme.warn).fixedSize(horizontal: false, vertical: true)
            if b != .bridgeStopped { SettingsLink { Text("打开连接设置") } }
        }
    }

    static func blockerText(_ b: RemoteMacLink.Blocker) -> String {
        switch b {
        case .bridgeStopped: return String(localized: "Bridge 未运行：启动后这里会自动发码。")
        case .notHTTPS: return String(localized: "未开启 https：远程 Mac 只接受 https。在「设置 › 连接与设备」开启后重启 Bridge。")
        case .tailscaleOff: return String(localized: "未监听 Tailscale：在「设置 › 连接与设备」打开 Tailscale 监听后重启 Bridge。两台 Mac 都要登录同一个 Tailscale 账号。")
        case .noHostname: return String(localized: "没有 Tailscale 主机名：在「设置 › 连接与设备」点「重新检测」，然后重启 Bridge。")
        case .noCode, .expired: return ""
        }
    }

    private func issue() async {
        guard let hook, !issuing else { return }
        issuing = true; defer { issuing = false }
        do { code = try await hook.issuePairCode(); error = nil } catch { self.error = LText(String(localized: "发码失败：\(PairingWindow.describe(error))")) }
    }
}
