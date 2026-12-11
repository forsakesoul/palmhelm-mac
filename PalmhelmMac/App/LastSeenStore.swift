import CryptoKit
import Darwin
import Foundation
import PalmhelmKit

// 冷启动先显示上次内容（#202）：会话列表与最近会话最新一页正文的落盘存储。
// 目录 <root>/<端点哈希>/{list.json, transcripts/<目标哈希>.json}；端点之下同一份 list.json 里记录 bridge.id，
// 首个 state 到达时由调用方核对。写入与 wipe 全部经同一条串行队列；wipe 抬高 minGeneration，之前发起的在途写入落盘前被丢弃。
// 用串行队列而不是 actor：退出前要能同步等队列排空（flush）。日志与错误只记类型，不带标题、路径或正文。

final class LastSeenStore: @unchecked Sendable {
    static let maxFileBytes = 1 << 20

    /// 单个会话正文的文件格式。
    struct StoredTranscript: Codable {
        static let currentSchema = 1
        var schema = StoredTranscript.currentSchema
        var targetId: String
        /// 写入时的 Bridge 身份：读取按它匹配（同端点换了 Bridge 不会读到别人的正文）。
        var bridgeId: String?
        var savedAt: Date
        var items: [TranscriptItem]
    }

    nonisolated let root: URL
    private let queue = DispatchQueue(label: "palmhelm.lastseen", qos: .utility)
    /// 只在 queue 上读写：按端点的最低有效代次，加一个全局的（wipe(nil)）。写入带提交时的代次，低于最低值落盘前丢弃。
    private var minGenerations: [String: Int] = [:]
    private var minAllGeneration = 0
    private func accepts(_ generation: Int, endpoint: String) -> Bool { generation >= max(minAllGeneration, minGenerations[endpoint] ?? 0) }
    /// 被丢弃（旧代次、超限、写失败）的写入计数，只在 queue 上累加；测试经 flush() 之后读。
    private var dropped = 0
    var droppedWrites: Int { queue.sync { dropped } }

    /// 等队列里已提交的写入与 wipe 全部完成（退出前、测试用）。
    func flush() { queue.sync {} }

    init(root: URL) {
        self.root = root
        Self.ensureRoot(root)
        queue.async { [self] in // 上次崩在写一半留下的临时文件：写入都在这条队列上，此时看到的 .tmp-* 一定是残留
            for e in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] { Self.sweepTmp(e); Self.sweepTmp(e.appendingPathComponent("transcripts", isDirectory: true)) }
        }
    }

    private nonisolated static func sweepTmp(_ dir: URL) {
        for u in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where u.lastPathComponent.hasPrefix(".tmp-") { try? FileManager.default.removeItem(at: u) }
    }

    /// 根目录 0700 并排除备份（缓存可重建，不进 Time Machine）；每次写入前都补一次，wipe 之后重建的根目录也一样。
    private nonisolated static func ensureRoot(_ root: URL) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        var r = root; try? r.setResourceValues(v)
    }

    /// 生产目录：Application Support/<bundle id>/LastSeen。
    nonisolated static func productionRoot() -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "palmhelm", isDirectory: true).appendingPathComponent("LastSeen", isDirectory: true)
    }

    nonisolated static func endpointKey(_ e: BridgeEndpoint?) -> String? { e.map { "\($0.host):\($0.port)" } }

    private nonisolated static func hash(_ s: String, bytes: Int = 12) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(bytes).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated func directory(for endpoint: String) -> URL { root.appendingPathComponent(Self.hash(endpoint), isDirectory: true) }
    nonisolated func listURL(_ endpoint: String) -> URL { directory(for: endpoint).appendingPathComponent("list.json") }
    nonisolated func transcriptURL(_ endpoint: String, _ targetId: String) -> URL {
        directory(for: endpoint).appendingPathComponent("transcripts", isDirectory: true).appendingPathComponent(Self.hash(targetId, bytes: 16) + ".json")
    }

    // MARK: 同步读（启动 / 打开线程时在主线程调用；文件有 1MB 上限）

    nonisolated func readList(endpoint: String) -> LastSeenList? {
        guard let data = Self.read(listURL(endpoint)) else { return nil }
        return LastSeenList.decode(data)
    }

    /// 读正文并把文件的修改时间更新为现在（最近使用）。损坏、schema 更高、目标不符都按未命中。
    nonisolated func readTranscript(endpoint: String, targetId: String, bridgeId: String?) -> [TranscriptItem]? {
        let url = transcriptURL(endpoint, targetId)
        guard let data = Self.read(url) else { return nil }
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        guard let stored = try? d.decode(StoredTranscript.self, from: data), stored.schema <= StoredTranscript.currentSchema, stored.targetId == targetId, stored.bridgeId == bridgeId else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return stored.items
    }

    // MARK: 写（串行）

    /// 值（Sendable）在调用线程已复制好，编码与落盘在队列上做。
    func writeList(_ list: LastSeenList, endpoint: String, generation: Int) {
        queue.async { [self] in
            guard accepts(generation, endpoint: endpoint), let data = try? list.encoded(), data.count <= Self.maxFileBytes, Self.write(data, to: listURL(endpoint), root: root) else { dropped += 1; return }
        }
    }

    func writeTranscript(_ items: [TranscriptItem], targetId: String, endpoint: String, bridgeId: String?, generation: Int, now: Date = Date()) {
        queue.async { [self] in
            let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
            let url = transcriptURL(endpoint, targetId)
            guard accepts(generation, endpoint: endpoint), let data = try? e.encode(StoredTranscript(targetId: targetId, bridgeId: bridgeId, savedAt: now, items: items)), data.count <= Self.maxFileBytes, Self.write(data, to: url, root: root) else { dropped += 1; return }
            evict(in: url.deletingLastPathComponent())
        }
    }

    /// 取消配对 / 删除远程 Bridge：抬高代次并清空（endpoint 为 nil 清全部）。代次由调用方在主线程先递增再传入。
    func wipe(endpoint: String?, minGeneration gen: Int) {
        queue.async { [self] in
            if let endpoint { minGenerations[endpoint] = max(minGenerations[endpoint] ?? 0, gen) } else { minAllGeneration = max(minAllGeneration, gen) }
            if let endpoint { try? FileManager.default.removeItem(at: directory(for: endpoint)) }
            else { for u in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: u) } } // 只删子目录：根目录的 0700 与排除备份属性保留
        }
    }

    private func evict(in dir: URL) {
        Self.sweepTmp(dir)
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
        // 只统计 .json（残留的 .tmp-* 不算），并先从总额里扣掉同端点 list.json 的大小。
        let listBytes = (try? FileManager.default.attributesOfItem(atPath: dir.deletingLastPathComponent().appendingPathComponent("list.json").path)[.size] as? Int) ?? 0
        let files = urls.filter { $0.pathExtension == "json" }.compactMap { u -> (name: String, bytes: Int, modified: Date)? in
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { return nil }
            return (u.lastPathComponent, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
        }
        for name in LastSeenEviction.plan(files: files, maxBytes: max(0, LastSeenEviction.maxBytes - (listBytes ?? 0))) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
    }

    // MARK: 文件（O_NOFOLLOW、0600、同目录临时文件 + rename）

    private nonisolated static func read(_ url: URL) -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= off_t(maxFileBytes) else { return nil }
        return try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(st.st_size)) // 抛错而不是 ObjC 异常
    }

    private nonisolated static func write(_ data: Data, to url: URL, root: URL) -> Bool {
        ensureRoot(root)
        let dir = url.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) } catch { return false }
        let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        var ok = true
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n <= 0 { ok = false; return }
                off += n
            }
        }
        ok = ok && fsync(fd) == 0
        Darwin.close(fd)
        guard ok, Darwin.rename(tmp.path, url.path) == 0 else { try? FileManager.default.removeItem(at: tmp); return false }
        return true
    }
}
