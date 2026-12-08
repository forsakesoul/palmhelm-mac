import Foundation

/// 「报告问题」的诊断文本：只含版本、原因码与脱敏后的最近日志，用户预览后自己决定复制或在 GitHub 提交，App 不上传。
enum BridgeDiagnostics {
    static let issueBase = "https://github.com/forsakesoul/palmhelm/issues/new"
    /// GitHub 预填链接过长会被拒（约 8 KB）；超过时链接里不带日志，完整内容走剪贴板。
    static let urlLimit = 7000
    /// Bridge JSON 日志只保留这些字段：其余字段（会话、路径、标题等）一律不进诊断。
    static let bridgeKeys = ["ts", "level", "msg", "reason", "code", "status", "version"]

    struct Facts {
        var appVersion: String
        var build: String
        var bridgeVersion: String?
        var os: String
        var mode: String
        var status: String
        var reason: String?
        var port: Int
    }

    static func report(_ f: Facts, logs: [String], home: String, maxLogLines: Int = 40) -> String {
        var lines = [
            "Palmhelm \(f.appVersion) (\(f.build))",
            "Bridge: \(f.bridgeVersion ?? "-")",
            "macOS: \(f.os)",
            "Mode: \(f.mode)",
            "Status: \(redact(f.status, home: home))",
            "Reason: \(f.reason ?? "-")",
            "Port: \(f.port)",
        ]
        let recent = logs.suffix(maxLogLines).compactMap { sanitize($0, home: home) }
        if !recent.isEmpty { lines += ["", "Recent log:", "```"] + recent + ["```"] }
        return lines.joined(separator: "\n")
    }

    /// Bridge 的 JSON 行只留白名单字段；App 自己的行做文本脱敏；其余行（非 JSON 的子进程输出）丢弃。
    static func sanitize(_ line: String, home: String) -> String? {
        if line.hasPrefix("[palmhelm]") { return redact(line, home: home) }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return nil }
        let kept = bridgeKeys.compactMap { k in obj[k].map { "\"\(k)\":\(json($0))" } }
        return kept.isEmpty ? nil : "{" + kept.joined(separator: ",") + "}"
    }

    private static func json(_ v: Any) -> String {
        if let s = v as? String { return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        return "\(v)"
    }

    /// 用户目录 → ~ 且只留到 ~/…；非回环 IP、*.ts.net 主机名、飞书 ID 替换为占位。
    static func redact(_ s: String, home: String) -> String {
        var out = s
        if !home.isEmpty { out = out.replacingOccurrences(of: home, with: "~") }
        let rules: [(String, String)] = [
            (#"~/[^\s"'，。）)]+"#, "~/…"),
            (#"\b(?!127\.0\.0\.1\b)(?:\d{1,3}\.){3}\d{1,3}\b"#, "<ip>"),
            // IPv6：完整 8 段，或带 :: 的压缩形式（要求 :: 前有一段，保留 ::1；时间 17:34:04 不受影响）
            (#"\b(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}\b"#, "<ip>"),
            (#"\b[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4})*::(?:[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4})*)?"#, "<ip>"),
            (#"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.ts\.net"#, "<host>"),
            (#"\b(?:ou|oc|on|cli)_[A-Za-z0-9]+"#, "<id>"),
        ]
        for (p, r) in rules { out = out.replacingOccurrences(of: p, with: r, options: .regularExpression) }
        return out
    }

    /// 预填的 GitHub 新建 Issue 链接；正文过长时只放摘要（日志之前的部分）并提示粘贴。
    static func issueURL(title: String, body: String) -> URL {
        func make(_ b: String) -> URL {
            var c = URLComponents(string: issueBase)!
            c.queryItems = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "body", value: b)]
            return c.url!
        }
        let full = make(body)
        if full.absoluteString.count <= urlLimit { return full }
        let head = body.components(separatedBy: "\n\nRecent log:").first ?? ""
        return make(head + "\n\n" + String(localized: "（完整诊断已复制到剪贴板，请粘贴到这里）"))
    }
}
