import Foundation

// #261 S4：常用目录。文件只由内置 Bridge 的 `dirs list|add|remove` 子命令读写（格式、校验、并发写都在 Bridge 一份），这里只调用它。
// 约束（261.md「S4 调用约束」）：每次都显式传 --data-dir；退出码 0/1 都解析 stdout，2 是用法错误（stdout 为空）；调用串行。

struct LaunchDirItem: Equatable, Sendable {
    let path: String
    /// 此刻磁盘上已不再是目录（Bridge 判定）。
    let missing: Bool
}

enum LaunchDirsCommand {
    enum Action: Equatable, Sendable { case list, add(String), remove(String) }

    enum Outcome: Equatable, Sendable {
        case ok([LaunchDirItem])
        case failed(String)
    }

    /// 与 bridge internal/launchdirs 的固定原因码一致；其余一律 failed，不回显原文。
    static let knownReasons: Set<String> = [
        "not_absolute", "not_clean", "not_found", "not_directory", "limit_reached",
        "file_unsafe", "data_dir_unavailable", "internal", "usage", "failed",
    ]

    static func arguments(_ action: Action, dataDir: String) -> [String] {
        let head = ["dirs", "--data-dir", dataDir]
        switch action {
        case .list: return head + ["list"]
        case .add(let p): return head + ["add", p]
        case .remove(let p): return head + ["remove", p]
        }
    }

    static func environment(dataDir: String, home: String) -> [String: String] {
        ["PATH": "/usr/bin:/bin", "HOME": home, "BRIDGE_DATA_DIR": dataDir]
    }

    /// 退出码 0 / 1：解析 stdout 的一行 JSON；2（用法错误，stdout 为空）与其他情况：usage / failed。
    static func parse(status: Int32, stdout: Data) -> Outcome {
        guard status == 0 || status == 1 else { return .failed(status == 2 ? "usage" : "failed") }
        guard let object = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any] else { return .failed("failed") }
        if object["ok"] as? Bool == true, status == 0 {
            guard let raw = object["dirs"] as? [[String: Any]] else { return .failed("failed") }
            let items = raw.compactMap { d in (d["path"] as? String).map { LaunchDirItem(path: $0, missing: d["missing"] as? Bool ?? false) } }
            return .ok(items)
        }
        let reason = object["reason"] as? String
        return .failed(reason.flatMap { knownReasons.contains($0) ? $0 : nil } ?? "failed")
    }

    static func message(for reason: String) -> String {
        switch reason {
        case "not_absolute", "not_clean": return String(localized: "目录路径不规范，请重新选择")
        case "not_found": return String(localized: "目录不存在")
        case "not_directory": return String(localized: "选择的不是文件夹")
        case "limit_reached": return String(localized: "常用目录最多 20 个，请先删除不用的")
        case "file_unsafe": return String(localized: "文件权限异常")
        case "data_dir_unavailable": return String(localized: "数据目录不可用，请检查设置里的数据目录")
        case "internal": return String(localized: "Bridge 内部错误，请稍后重试")
        case "usage": return String(localized: "命令参数不对")
        default: return String(localized: "失败（未知原因）")
        }
    }

    /// 真实调用：argv 直传不经 shell；stdout 读完再等退出。
    static func run(binary: String, action: Action, dataDir: String, home: String) async -> Outcome {
        await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: binary)
            p.arguments = arguments(action, dataDir: dataDir)
            p.environment = environment(dataDir: dataDir, home: home)
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            do { try p.run() } catch { return Outcome.failed("failed") }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return parse(status: p.terminationStatus, stdout: data)
        }.value
    }
}

/// 设置页的状态：调用一律排队串行；每次成功的应答就是最新完整列表（添加、删除后无需另外刷新）。
@MainActor @Observable
final class LaunchDirsModel {
    typealias Runner = @Sendable (LaunchDirsCommand.Action) async -> LaunchDirsCommand.Outcome

    private(set) var dirs: [LaunchDirItem] = []
    private(set) var loaded = false
    private(set) var note: String?
    private(set) var pending = 0
    var busy: Bool { pending > 0 }

    /// 列表为空时显示的占位：第一次读取失败时不能一直停在“正在读取…”（失败提示已在 note 里）。
    var emptyPlaceholder: String? {
        guard dirs.isEmpty else { return nil }
        if loaded { return String(localized: "还没有常用目录") }
        return note == nil ? String(localized: "正在读取…") : nil
    }

    private var tail: Task<Void, Never> = Task {}

    /// 换数据目录 / 二进制后旧结果作废：代次变了，排在前面的应答不再写入。
    private var generation = 0

    func reset() {
        generation += 1
        if !dirs.isEmpty { dirs = [] }
        if loaded { loaded = false }
        if note != nil { note = nil }
    }

    func submit(_ action: LaunchDirsCommand.Action, runner: @escaping Runner) {
        let gen = generation
        pending += 1
        let previous = tail
        tail = Task { [weak self] in
            await previous.value
            let outcome = await runner(action)
            guard let self else { return }
            self.pending -= 1
            guard gen == self.generation else { return }
            switch outcome {
            case .ok(let items):
                if items != self.dirs { self.dirs = items }
                if !self.loaded { self.loaded = true }
                if self.note != nil { self.note = nil }
            case .failed(let reason):
                let text = LaunchDirsCommand.message(for: reason)
                if self.note != text { self.note = text }
            }
        }
    }
}
