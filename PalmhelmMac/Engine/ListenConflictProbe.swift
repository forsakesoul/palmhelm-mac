import Foundation
import Darwin

/// Bridge 报 `listen_failed` 后，在 Mac 侧查出是哪个地址和端口冲突、被哪个进程占用，只产出一行日志。
/// 分类、lsof 解析和文案是纯函数；套接字与 lsof 只在 `probe` 里。
enum ListenConflictProbe {
    enum Outcome: Equatable {
        case inUse, addressGone, bindable
        case other(Int32)
    }

    struct Listener: Equatable {
        let pid: Int32
        let name: String
        let address: String
        var isBridge = false
    }

    /// `listeners == nil` 表示没查到（lsof 无输出、非零退出或超时）。
    struct Result: Equatable {
        let bind: String
        let outcome: Outcome
        var listeners: [Listener]?
    }

    /// 一次探测的完整结果：日志行与失败卡片都由它得出（同一份事实，两处文案不会各查一次）。
    struct Conflict: Equatable {
        let port: Int
        let results: [Result]
        var logLine: String { ListenConflictProbe.describe(port: port, results: results) }
    }

    static func classify(errno code: Int32) -> Outcome {
        switch code {
        case 0: .bindable
        case EADDRINUSE: .inUse
        case EADDRNOTAVAIL: .addressGone
        default: .other(code)
        }
    }

    /// 解析 `lsof -nP -F pcn` 输出：p 开新进程，c 为进程名，n 为地址；f 等其他前缀忽略。
    static func parseLsof(_ text: String) -> [Listener] {
        var out: [Listener] = []
        var pid: Int32?
        var name = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            guard let tag = raw.first else { continue }
            let value = String(raw.dropFirst())
            switch tag {
            case "p": pid = Int32(value); name = ""
            case "c": name = value
            case "n":
                guard let pid, let colon = value.lastIndex(of: ":") else { continue }
                out.append(Listener(pid: pid, name: name, address: String(value[..<colon])))
            default: break
            }
        }
        return out
    }

    /// 与 bind 同一地址的监听者；没有精确匹配时返回全部（通配监听者也会让具体地址失败）。
    static func matching(_ listeners: [Listener], bind: String) -> [Listener] {
        let exact = listeners.filter { $0.address.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) == bind }
        let list = exact.isEmpty ? listeners : exact
        var seen = Set<Int32>()
        return list.filter { seen.insert($0.pid).inserted }
    }

    static func describe(port: Int, results: [Result]) -> String {
        var parts: [String] = []
        var hint = false
        for r in results {
            switch r.outcome {
            case .bindable: continue
            case .inUse:
                hint = true
                let who = r.listeners.map { $0.isEmpty ? "进程不可见（可能属于其他用户或系统）" : $0.map { "\($0.isBridge ? "另一个 Palmhelm Bridge" : $0.name)（pid \($0.pid)）" }.joined(separator: "、") } ?? "未能查明占用进程"
                parts.append("端口 \(port) 已被占用（\(r.bind)），占用进程 \(who)")
            case .addressGone: parts.append("地址 \(r.bind) 已不在本机（网络刚变化过）")
            case .other(let e): parts.append("地址 \(r.bind) 无法绑定（错误 \(e)）")
            }
        }
        if parts.isEmpty { return "[palmhelm] 启动失败原因未能复现：监听端口当前可用（可能是冲突已消失，或 Bridge 内部回环端口失败）" }
        return "[palmhelm] 启动失败：" + parts.joined(separator: "；") + (hint ? "。停掉该进程，或在 设置 → 连接与设备 里换端口" : "")
    }

    // MARK: I/O

    /// 只 bind 不 listen、立即关闭。必须设 SO_REUSEADDR：Go 的监听套接字在 Darwin 上带它，
    /// 不设会把与失败无关的通配占用者（如 `nc -l`）误报成原因。
    static func bindErrno(_ bind: String, port: Int) -> Int32 {
        let v6 = bind.contains(":")
        let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        let p = UInt16(clamping: port).bigEndian
        let rc: Int32
        if v6 {
            var a = sockaddr_in6(); a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); a.sin6_family = sa_family_t(AF_INET6); a.sin6_port = p
            guard inet_pton(AF_INET6, bind, &a.sin6_addr) == 1 else { return EINVAL }
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        } else {
            var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_port = p
            guard inet_pton(AF_INET, bind, &a.sin_addr) == 1 else { return EINVAL }
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        return rc == 0 ? 0 : errno
    }

    /// lsof 没有匹配项时退出码为 1 且无输出，说明端口被占用但本用户看不到占用者（其他用户或系统进程），所以 0、1 都按“查询成功”处理，空数组由文案写成“进程不可见”；
    /// 其他退出码才是查询本身出错，返回 nil（“未能查明”）。
    static func lsofResult(status: Int32, output: String) -> [Listener]? {
        status == 0 || status == 1 ? parseLsof(output) : nil
    }

    /// 阻塞至多 `timeout` 秒；启动失败、超时或 lsof 自身出错返回 nil，没有可见监听者返回空数组。
    static func lsofListeners(port: Int, timeout: TimeInterval) -> [Listener]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-F", "pcn"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        guard (try? p.run()) != nil else { return nil }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return nil }
        guard let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) else { return nil }
        return lsofResult(status: p.terminationStatus, output: text)
    }

    /// 阻塞调用，调用方放到后台线程。整体约 2 秒上限（bind 探测是毫秒级，余量给 lsof）。
    static func probe(port: Int, binds: [String], processProbe: BridgeProcessProbing = SystemProcessProbe()) -> Conflict {
        var results = binds.map { Result(bind: $0, outcome: classify(errno: bindErrno($0, port: port))) }
        if results.contains(where: { $0.outcome == .inUse }) {
            let all = lsofListeners(port: port, timeout: 1.5)
            for i in results.indices where results[i].outcome == .inUse {
                results[i].listeners = all.map { matching($0, bind: results[i].bind).map { l in
                    var l = l
                    l.isBridge = processProbe.snapshot(pid: l.pid).map { URL(fileURLWithPath: $0.executable).lastPathComponent == "palmhelm-bridge" } ?? false
                    return l
                } }
            }
        }
        return Conflict(port: port, results: results)
    }
}
