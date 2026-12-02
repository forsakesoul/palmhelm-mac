import CryptoKit
import Foundation
import PalmhelmKit

// M5 R1/R5：待核对派发记录的槽存储。按 (bridgeScope, deviceId) 分槽，只存 Kit 的 IssueTaskPendingRecord 编码字节。
// 写入只在空槽上 reserve，之后只能按 clientMsgId + createdAt 做 CAS 更新或清除；读不了的槽既不算空也不能覆盖（S1–S3）。

/// 槽键：两端都必须是已认证连接给出的稳定标识，缺一即无槽（不回落为 "local"）。
struct IssuePendingSlotKey: Hashable {
    let bridgeScope: String
    let deviceId: String
}

/// 槽内的信封（裁决 O1-098）：Kit 记录原样，外加受理气泡需要的 summary 与 targetId。summary 只用于受理气泡，待核对卡不显示。
struct IssuePendingEnvelope: Codable, Equatable {
    static let currentSchemaVersion = 1
    let schemaVersion: Int
    let record: IssueTaskPendingRecord
    let summary: String
    let targetId: String

    init(record: IssueTaskPendingRecord, summary: String, targetId: String) {
        self.schemaVersion = Self.currentSchemaVersion
        self.record = record
        self.summary = summary
        self.targetId = targetId
    }

    /// 恢复校验顺序：解码失败、schemaVersion、bridgeScope、deviceId 任一不符即 lost（不作为可重投记录）。
    static func restore(_ data: Data, bridgeScope: String, deviceId: String) -> IssuePendingRestore {
        guard let envelope = try? JSONDecoder().decode(IssuePendingEnvelope.self, from: data),
              envelope.schemaVersion == currentSchemaVersion,
              envelope.record.bridgeScope == bridgeScope, envelope.record.deviceId == deviceId else { return .lost }
        return .pending(envelope)
    }

    func encoded() throws -> Data { try JSONEncoder().encode(self) }
}

enum IssuePendingRestore: Equatable {
    case pending(IssuePendingEnvelope)
    case lost
}

/// 后端读取的三态（S1）：不存在与读取失败必须区分，读失败的槽不能当作空槽。
enum IssuePendingSlotRead: Equatable {
    case absent
    case data(Data)
    case failed
}

/// 存储后端：生产为应用私有目录中的文件，测试为内存实现。
protocol IssuePendingSlotBackend: AnyObject {
    func read(_ key: IssuePendingSlotKey) -> IssuePendingSlotRead
    /// nil 表示删除该槽文件。
    func write(_ data: Data?, for key: IssuePendingSlotKey) throws
}

/// 目录不可用时的后端（O1-105 fail closed）：任何读取都是 failed，任何写入都拒绝。不退化为内存，否则重启后记录丢失且可新建派发。
final class UnavailableIssuePendingSlotBackend: IssuePendingSlotBackend {
    init() {}

    func read(_ key: IssuePendingSlotKey) -> IssuePendingSlotRead { .failed }

    func write(_ data: Data?, for key: IssuePendingSlotKey) throws { throw PrivateFile.Failure.io("unavailable") }
}

/// 内存后端（测试与截图替身）。
final class MemoryIssuePendingSlotBackend: IssuePendingSlotBackend {
    private var slots: [IssuePendingSlotKey: Data] = [:]
    private var unreadable: Set<IssuePendingSlotKey> = []

    init() {}

    /// 测试用：把某个槽标为读取失败（例如权限不符），以验证它不会被当作空槽覆盖。
    func markUnreadable(_ key: IssuePendingSlotKey) { unreadable.insert(key) }

    func read(_ key: IssuePendingSlotKey) -> IssuePendingSlotRead {
        if unreadable.contains(key) { return .failed }
        guard let data = slots[key] else { return .absent }
        return .data(data)
    }

    func write(_ data: Data?, for key: IssuePendingSlotKey) throws { slots[key] = data }
}

/// 文件后端（S2、L1、L3）：根目录 0700；每槽一个文件 `<SHA-256>.v1.json`（0600），原子替换（fsync 后 rename）。
/// 读取复用 PrivateFile：拒绝符号链接、非普通文件、非当前用户、非 0600 与超长文件。
final class FileIssuePendingSlotBackend: IssuePendingSlotBackend {
    private let root: URL
    /// 目录同步（rename 之后）：返回是否成功。测试用它注入失败；生产为 open + fsync。
    private let syncDirectory: (String) -> Bool
    /// 祖先目录链是否已在本实例中同步成功（A1-203 3）：失败则下一次预写重新同步，不能因根已存在而跳过。
    private var ancestorsDurable = false

    init(root: URL, syncDirectory: @escaping (String) -> Bool = FileIssuePendingSlotBackend.fsyncDirectory) {
        self.root = root
        self.syncDirectory = syncDirectory
    }

    /// 根目录的全部祖先（由近及远，不含 /）：新建目录可能是多层，每一层都须落盘。
    static func ancestors(of url: URL) -> [String] {
        var out: [String] = []
        var p = url.deletingLastPathComponent()
        while p.path != "/" && !p.path.isEmpty {
            out.append(p.path)
            p = p.deletingLastPathComponent()
        }
        return out
    }

    static func fsyncDirectory(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fsync(fd) == 0
    }

    /// 文件名 = SHA-256(JSON 数组 ["issue-pending-v1", bridgeScope, deviceId])（O1-099 L1，发布前定死）。
    private func path(_ key: IssuePendingSlotKey) -> String {
        let material = (try? JSONEncoder().encode(["issue-pending-v1", key.bridgeScope, key.deviceId])) ?? Data()
        let digest = SHA256.hash(data: material)
        return root.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined() + ".v1.json").path
    }

    func read(_ key: IssuePendingSlotKey) -> IssuePendingSlotRead {
        let file = path(key)
        var st = stat()
        // lstat：不存在即为 absent；存在但无法读（含符号链接）则 failed，绝不当作空槽。
        if lstat(file, &st) != 0 {
            return errno == ENOENT ? .absent : .failed
        }
        guard let data = try? PrivateFile.read(file) else { return .failed }
        return .data(data)
    }

    func write(_ data: Data?, for key: IssuePendingSlotKey) throws {
        let file = path(key)
        guard let data else {
            // unlink 之后同样要让目录项落盘；没有文件可删时无需同步（A1 #3）。
            guard unlink(file) == 0 else {
                if errno == ENOENT { return }
                throw PrivateFile.Failure.io("unlink")
            }
            guard syncDirectory(root.path) else { throw PrivateFile.Failure.io("dir_sync") }
            return
        }
        var probe = stat()
        if lstat(root.path, &probe) != 0 {
            guard errno == ENOENT else { throw PrivateFile.Failure.io("root_stat") }
            ancestorsDurable = false   // 根被删除后重建：整条祖先链在下一次预写前重新同步（A1-020）
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // 根目录必须是真目录（不跟随符号链接）、属于当前用户、模式 0700；否则拒绝写入（N3）。
        var dirStat = stat()
        guard lstat(root.path, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR else { throw PrivateFile.Failure.unsafe("root_not_directory") }
        guard dirStat.st_uid == geteuid(), (dirStat.st_mode & 0o777) == 0o700 else { throw PrivateFile.Failure.unsafe("root_mode") }
        // 目录链持久化（A1-203 3）：每层祖先都须落盘；失败则 ancestorsDurable 保持 false，下次预写重试。
        if !ancestorsDurable {
            for dir in Self.ancestors(of: root) {
                guard syncDirectory(dir) else { throw PrivateFile.Failure.io("parent_dir_sync") }
            }
            ancestorsDurable = true
        }
        try PrivateFile.writeAtomically(data, to: file)
        // 目录同步让 rename 落盘（N5）；失败必须向上传播，调用方据此零 POST（O1-186 第 3 项）。
        guard syncDirectory(root.path) else { throw PrivateFile.Failure.io("dir_sync") }
    }
}

/// 槽的投影（S1）：noIdentity 与 unreadable 分开；unreadable 禁止新建，也不给清除入口。
enum IssuePendingSlotState: Equatable {
    case empty
    case pending(IssuePendingEnvelope)
    case lost
    /// 没有已认证的 Bridge 或设备标识：不读也不写任何槽。
    case noIdentity
    /// 槽存在但读取失败：不能新建，也不能清除，只能等它恢复可读。
    case unreadable
}

/// 界面文案（N2）：不可读与损坏时给固定说明与恢复方法，不显示记录内容。
enum IssuePendingCopy {
    static var unreadable: String {
        String(localized: "这台设备上的待核对派发暂时无法读取，因此不能开始新的派发。请检查 Palmhelm 的应用数据目录权限，或重启 Palmhelm 后再试。")
    }
    static var lost: String {
        String(localized: "待核对派发的记录与当前 Bridge 或设备不符，无法重新提交。确认已检查之后，可以清除这条记录。")
    }
}

extension IssuePendingCopy {
    /// 清除 lost 记录前的说明（O1-117 R1）：点明重复风险。
    static var clearLostWarning: String {
        String(localized: "清除后这条记录将不再能重投。如果原请求其实已被受理，可能会重复派发，请先在会话里核对。")
    }
    static var noIdentity: String {
        String(localized: "还没有配对，无法查看或检查待核对的派发。")
    }
    static var occupied: String {
        String(localized: "已有一条待核对的派发，请先核对或放弃它。")
    }
}

/// 同一槽的写入单飞（O1-188 第 4 项）：挂在会话上，首次提交与重投共享，从预写前持续到结果入槽。跨 sheet 共用。
@MainActor
@Observable
final class IssuePendingWriteFlight {
    private var busy: Set<IssuePendingSlotKey> = []

    /// 占用：同一槽已有在途写入时返回 false，不发请求。
    func begin(_ key: IssuePendingSlotKey) -> Bool { busy.insert(key).inserted }

    func end(_ key: IssuePendingSlotKey) { busy.remove(key) }

    func isBusy(_ key: IssuePendingSlotKey) -> Bool { busy.contains(key) }
}

/// CAS 的比对键：记录的 clientMsgId 与 createdAt 必须与调用方持有的一致（S3）。
struct IssuePendingExpectation: Equatable {
    let clientMsgId: String
    let createdAt: Int64

    init(_ envelope: IssuePendingEnvelope) {
        clientMsgId = envelope.record.request.clientMsgId ?? ""
        createdAt = envelope.record.createdAt
    }
}

/// 待核对记录的读写入口（M5 R1）。写入先于发出：写失败时调用方必须零 POST。
@MainActor
final class IssuePendingSlots {
    private let backend: IssuePendingSlotBackend

    init(backend: IssuePendingSlotBackend) { self.backend = backend }

    func state(for key: IssuePendingSlotKey?) -> IssuePendingSlotState {
        guard let key else { return .noIdentity }
        switch backend.read(key) {
        case .failed:
            return .unreadable
        case .absent:
            return .empty
        case let .data(data):
            switch IssuePendingEnvelope.restore(data, bridgeScope: key.bridgeScope, deviceId: key.deviceId) {
            case let .pending(envelope): return .pending(envelope)
            case .lost: return .lost
            }
        }
    }

    /// 只在空槽上新建（S3）：已有记录、读取失败或无标识都返回 false 且不写入。
    @discardableResult
    func reserve(_ envelope: IssuePendingEnvelope, for key: IssuePendingSlotKey?) throws -> Bool {
        guard let key, case .empty = state(for: key) else { return false }
        try backend.write(try envelope.encoded(), for: key)
        return true
    }

    /// 按 CAS 更新（S3）：记录的 clientMsgId 与 createdAt 必须匹配，否则不写入。
    @discardableResult
    func update(_ envelope: IssuePendingEnvelope, expecting: IssuePendingExpectation, for key: IssuePendingSlotKey?) throws -> Bool {
        guard let key, case let .pending(current) = state(for: key), IssuePendingExpectation(current) == expecting else { return false }
        try backend.write(try envelope.encoded(), for: key)
        return true
    }

    /// lost 槽原始字节的 SHA-256（A1 #4）：确认框打开时冻结；字节被换掉或已恢复，指纹随之变化。
    func lostFingerprint(for key: IssuePendingSlotKey?) -> String? {
        guard let key, case .lost = state(for: key), case let .data(data) = backend.read(key) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 用户确认「已检查」后清除 lost 槽（N1，A1 #4）：指纹须与打开确认框时冻结的字节一致，槽已不是 lost 则不写入。
    @discardableResult
    func clearLost(fingerprint: String, for key: IssuePendingSlotKey?) throws -> Bool {
        guard let key, lostFingerprint(for: key) == fingerprint else { return false }
        try backend.write(nil, for: key)
        return true
    }

    /// 按 CAS 清除（S3）：只清除与调用方持有的记录一致的槽。
    @discardableResult
    func clear(expecting: IssuePendingExpectation, for key: IssuePendingSlotKey?) throws -> Bool {
        guard let key, case let .pending(current) = state(for: key), IssuePendingExpectation(current) == expecting else { return false }
        try backend.write(nil, for: key)
        return true
    }
}

extension FileIssuePendingSlotBackend {
    /// 生产根目录（L3）：Application Support/Palmhelm/IssueDispatch/<bundle ID>。测试注入临时根，不用这里。
    static func standardRoot(bundleId: String) throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appendingPathComponent("Palmhelm", isDirectory: true)
            .appendingPathComponent("IssueDispatch", isDirectory: true)
            .appendingPathComponent(bundleId, isDirectory: true)
    }
}
