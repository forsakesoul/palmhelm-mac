import Foundation

/// Bridge 启动失败的原因。`.code` 是 Bridge 在 `bridge_start_failed` 里给的白名单原因码（或 Mac 自己的固定码）；
/// `.local` 是 Mac 侧已经翻译好的文字（二进制缺失、监听配置无效等），原样显示。
/// `conflict` 只在 `listen_failed` 探测完成后才有：状态先同步置为失败，探测结果随后补进来。
enum FailureReason: Equatable {
    case code(String, conflict: ListenConflictProbe.Conflict? = nil)
    case local(LText)

    var rawCode: String? { if case .code(let c, _) = self { c } else { nil } }
}

/// 失败原因 → 一句结果 + 下一步。菜单栏、主窗口、设置页都经这里取文案，三处标题逐字相同。
/// 覆盖 Bridge `docs/ops/configuration.md` 白名单的全部原因码；未知码用通用文案，不回显原文（避免把意外内容显示出来）。
enum BridgeFailureText {
    struct Text: Equatable {
        let headline: String
        let nextStep: String
    }

    static func describe(_ reason: FailureReason) -> Text {
        switch reason {
        case .local(let t):
            return Text(headline: String(localized: "Bridge 没能启动：\(t.text)"), nextStep: "")
        case .code(let raw, let conflict):
            let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
            let code = parts.first ?? raw
            let variable = parts.count > 1 ? parts[1] : nil
            switch code {
            case "config_missing":
                return Text(headline: String(localized: "Bridge 没能启动：缺少配置 \(variable ?? "?")"), nextStep: String(localized: "补上这项配置后点「重新启动」。"))
            case "config_invalid":
                return Text(headline: String(localized: "Bridge 没能启动：配置 \(variable ?? "?") 的值无效"), nextStep: String(localized: "检查这项配置的值后点「重新启动」。"))
            case "data_dir_invalid":
                return Text(headline: String(localized: "Bridge 没能启动：数据目录不可用"), nextStep: String(localized: "在 设置 → 引擎 里换一个可写的数据目录，或检查目录权限后点「重新启动」。"))
            case "identity_invalid":
                return Text(headline: String(localized: "Bridge 没能启动：设备身份记录无法读取"), nextStep: String(localized: "数据目录里的身份记录已损坏。可以从备份恢复，或换一个数据目录重新开始。"))
            case "tls_unavailable":
                return Text(headline: String(localized: "Bridge 没能启动：无法启用 https 直连"), nextStep: String(localized: "关掉 设置 → 连接与设备 里的 https 直连后点「重新启动」。"))
            case "tls_invalid":
                return Text(headline: String(localized: "Bridge 没能启动：https 证书无效"), nextStep: String(localized: "关掉 设置 → 连接与设备 里的 https 直连后点「重新启动」。"))
            case "app_already_running":
                return Text(headline: String(localized: "Bridge 没能启动：同一个数据目录已有 Bridge 在运行"), nextStep: String(localized: "退出另一份 Palmhelm 或停掉那个 Bridge，再点「重新启动」。"))
            case "app_lock_failed":
                return Text(headline: String(localized: "Bridge 没能启动：无法取得数据目录的运行锁"), nextStep: String(localized: "检查数据目录是否可写、磁盘是否已满，然后点「重新启动」。"))
            case "db_open_failed":
                return Text(headline: String(localized: "Bridge 没能启动：无法打开数据库"), nextStep: String(localized: "检查数据目录的权限与磁盘空间；仍失败时换一个数据目录。"))
            case "listen_failed":
                return listenText(conflict)
            case "start_failed":
                return Text(headline: String(localized: "Bridge 没能启动：启动过程中出错"), nextStep: String(localized: "点「重新启动」再试一次；仍失败时到 设置 → 日志 查看详情。"))
            case "shutdown_timeout":
                return Text(headline: String(localized: "Bridge 没能启动：上一次停止还没有结束"), nextStep: String(localized: "等几秒后点「重新启动」。"))
            default:
                return Text(headline: String(localized: "Bridge 没能启动"), nextStep: String(localized: "到 设置 → 日志 查看详情后点「重新启动」。"))
            }
        }
    }

    private static let generalListen = Text(
        headline: String(localized: "Bridge 没能启动：监听端口不可用"),
        nextStep: String(localized: "端口可能被其他程序占用。在 设置 → 连接与设备 里换一个端口，或停掉占用它的程序。"))

    /// 端口与占用进程来自 `ListenConflictProbe`（同一次探测也写进日志）；探测还没回来或没有复现时用通用文案。
    private static func listenText(_ conflict: ListenConflictProbe.Conflict?) -> Text {
        guard let c = conflict else { return generalListen }
        let port = String(c.port)
        for r in c.results {
            switch r.outcome {
            case .bindable: continue
            case .inUse:
                let headline = String(localized: "Bridge 没能启动：端口 \(port) 被占用")
                guard let listeners = r.listeners else { return Text(headline: headline, nextStep: String(localized: "未能查明占用进程。在 设置 → 连接与设备 里换一个端口。")) }
                if listeners.isEmpty { return Text(headline: headline, nextStep: String(localized: "占用进程不可见（可能属于其他用户或系统）。在 设置 → 连接与设备 里换一个端口。")) }
                if listeners.contains(where: \.isBridge) {
                    return Text(headline: headline, nextStep: String(localized: "占用进程是另一个 Palmhelm Bridge。退出另一份 Palmhelm 或停掉它，再点「重新启动」。"))
                }
                let who = listeners.map { "\($0.name)（pid \($0.pid)）" }.joined(separator: "、")
                return Text(headline: headline, nextStep: String(localized: "占用进程 \(who)。停掉它，或在 设置 → 连接与设备 里换一个端口。"))
            case .addressGone:
                return Text(headline: String(localized: "Bridge 没能启动：地址 \(r.bind) 已不在本机"), nextStep: String(localized: "网络刚变化过。稍后点「重新启动」，或在 设置 → 连接与设备 检查监听地址。"))
            case .other:
                return Text(headline: String(localized: "Bridge 没能启动：地址 \(r.bind) 无法监听"), nextStep: generalListen.nextStep)
            }
        }
        return generalListen
    }
}
