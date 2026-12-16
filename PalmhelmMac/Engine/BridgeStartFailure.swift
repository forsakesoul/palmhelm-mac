import Darwin
import Foundation

/// Bridge 启动失败的原因码 → 一句结果 + 下一步。Bridge 只给白名单码（palmhelm-bridge docs/ops/configuration.md「启动失败」），
/// 原码留在括号里，上报时能对上。
enum BridgeStartFailure {
    static func text(_ reason: String) -> String {
        String(localized: "\(summary(reason))（\(reason)）")
    }

    /// #203：另一份 Palmhelm 启动的后台 Bridge 占着这个数据目录。location 已脱敏（只有 .app 名和所在目录，主目录显示为 ~）。
    static let foreignCopyCode = "foreign_copy"
    static func foreignCopy(location: String, appRunning: Bool) -> String {
        appRunning
            ? String(localized: "另一份 Palmhelm 正在运行，请先退出它。位置：\(location)（\(foreignCopyCode)）")
            : String(localized: "另一份 Palmhelm 启动的 Bridge 正在后台运行。位置：\(location)（\(foreignCopyCode)）")
    }

    static func displayLocation(appPath: String, home: String = NSHomeDirectory()) -> String {
        let url = URL(fileURLWithPath: appPath)
        var dir = url.deletingLastPathComponent().path
        if dir == home { dir = "~" } else if dir.hasPrefix(home + "/") { dir = "~" + dir.dropFirst(home.count) }
        return dir + "/" + url.lastPathComponent
    }

    private static func summary(_ r: String) -> String {
        if r.hasPrefix("config_missing:") { return String(localized: "缺少配置 \(String(r.dropFirst(15)))，在设置里补全后再启动") }
        // #44：同一码涵盖飞书开关与身份变化（Bridge 不区分方向），只能给出恢复或换空目录两条路
        if r == "config_invalid:BRIDGE_LOCAL_API_SCOPE" { return String(localized: "飞书设置与这个数据目录首次启用时的不一致：在 设置 → 飞书 恢复当时的配置，或在 设置 → 引擎 换一个新的空数据目录（原数据保留，需重新配对设备）") }
        if r.hasPrefix("config_invalid:") { return String(localized: "配置 \(String(r.dropFirst(15))) 无效，在设置里改正后再启动") }
        switch r {
        case "listen_failed": return String(localized: "监听端口失败，端口可能被其他程序占用，可在 设置 → 连接与设备 里换端口")
        case "app_already_running": return String(localized: "已有另一个 Bridge 使用同一飞书应用在运行，先停掉它再启动")
        case "app_lock_failed": return String(localized: "无法获取单实例锁，请重新启动 Bridge")
        case "data_dir_invalid": return String(localized: "数据目录不可用，检查 设置 → 引擎 里的数据目录")
        case "data_dir_legacy_db_present": return String(localized: "数据目录里有旧版数据库，换一个数据目录或报告问题")
        case "db_open_failed": return String(localized: "数据库打不开，确认磁盘空间与数据目录权限后再启动")
        case "identity_invalid": return String(localized: "Bridge 身份文件无效，请报告问题")
        case "tls_unavailable", "tls_invalid": return String(localized: "https 证书不可用，请重新启动，仍失败请报告问题")
        case "shutdown_timeout": return String(localized: "上次停止超时，请重新启动")
        default: return String(localized: "Bridge 没能启动，请重新启动，仍失败请报告问题")
        }
    }
}

/// listen_failed 之后 App 自己查到的端口占用情况。Bridge 的失败行不带地址与端口（白名单契约），由 App 补齐。
struct PortConflict: Equatable, Sendable {
    struct Holder: Equatable, Sendable { let pid: Int; let name: String }
    let port: Int
    /// bind 返回 EADDRINUSE 的地址。
    let busy: [String]
    /// 正在监听该端口的进程；只看得到当前用户的进程。
    let holders: [Holder]

    /// 状态行与日志共用的一句话。
    var summary: String {
        // 端口与 pid 按字符串插值：数字插值会按地区加千分位（47,821）
        let addrs = busy.joined(separator: ", "), port = String(port), pid = holders.first.map { String($0.pid) } ?? ""
        if let h = holders.first {
            let who = h.name == "palmhelm-bridge" ? String(localized: "另一个 Palmhelm Bridge（pid \(pid)）") : String(localized: "\(h.name)（pid \(pid)）")
            return String(localized: "端口 \(port) 已被 \(who) 占用，停掉它，或在 设置 → 连接与设备 里换端口")
        }
        if !busy.isEmpty {
            return String(localized: "端口 \(port) 已被占用（\(addrs)），看不到占用进程（可能属于其他用户或系统），可在 设置 → 连接与设备 里换端口")
        }
        return String(localized: "端口 \(port) 现在没有被占用，可能已释放，可直接重新启动")
    }
}

enum PortProbe {
    /// 试 bind 每个地址；与 Go 的 net.Listen 一样带 SO_REUSEADDR，避免 TIME_WAIT 误判为占用。
    static func busyAddresses(_ binds: [String], port: Int) -> [String] {
        binds.filter { addr in
            var hints = addrinfo(ai_flags: AI_NUMERICHOST | AI_PASSIVE, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(addr, String(port), &hints, &res) == 0, let ai = res else { return false }
            defer { freeaddrinfo(res) }
            let fd = socket(ai.pointee.ai_family, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            return bind(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) != 0 && errno == EADDRINUSE
        }
    }

    /// 用 lsof 找监听该端口的进程（最多等 timeout 秒）。
    static func holders(port: Int, timeout: TimeInterval = 2) -> [PortConflict.Holder] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "+c", "0", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        nonisolated(unsafe) let proc = p // Process 不是 Sendable；超时回调只调 isRunning/terminate，二者线程安全
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if proc.isRunning { proc.terminate() } }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return parseLsof(String(decoding: data, as: UTF8.self))
    }

    /// lsof -F 输出：p<pid> 开始一个进程，c<命令名> 是它的名字；其余字段忽略。只保留名字（不取路径与参数）。
    static func parseLsof(_ out: String) -> [PortConflict.Holder] {
        var result: [PortConflict.Holder] = []
        var pid: Int?
        for line in out.split(separator: "\n") {
            if line.hasPrefix("p") { pid = Int(line.dropFirst()) }
            else if line.hasPrefix("c"), let id = pid, !result.contains(where: { $0.pid == id }) {
                result.append(.init(pid: id, name: String(line.dropFirst())))
            }
        }
        return result
    }

    static func probe(binds: [String], port: Int) -> PortConflict {
        PortConflict(port: port, busy: busyAddresses(binds, port: port), holders: holders(port: port))
    }
}
