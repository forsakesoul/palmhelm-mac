import CryptoKit
import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// M5 R1/S1–S3：待核对槽只按 (bridgeScope, deviceId) 读写；读不了的槽不是空槽；写入只在空槽上新建，之后按 CAS 更新或清除。
@MainActor
final class IssuePendingSlotTests: XCTestCase {
    private func record(bridge: String, device: String, msg: String = "00000000-0000-4000-8000-0000000000a1", at: Int64 = 1) throws -> IssuePendingEnvelope {
        let request = IssueTaskRequest(targetId: "t1", destinationVersion: "dv", source: .manual(title: "T", description: "D", referenceUrl: nil),
                                       instructions: "x", ackClosed: false, clientMsgId: msg, textDigest: "digest")
        let kit = try XCTUnwrap(IssueTaskPendingRecord.make(bridgeScope: bridge, deviceId: device, draftId: nil, createdAt: at, request: request))
        return IssuePendingEnvelope(record: kit, summary: "[任务] x", targetId: "t1")
    }

    private func tempRoot() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("w2-pending-\(UUID().uuidString)", isDirectory: true)
    }

    func testSlotIsIsolatedByBridgeAndDevice() throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let a = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let b = IssuePendingSlotKey(bridgeScope: "bridge-b", deviceId: "dev-1")
        let r = try record(bridge: "bridge-a", device: "dev-1")
        XCTAssertTrue(try slots.reserve(r, for: a))
        XCTAssertEqual(slots.state(for: b), .empty, "另一台 Bridge 看不到这条记录")
        if case .pending = slots.state(for: a) {} else { XCTFail("原槽应投影为待核对") }
        XCTAssertTrue(try slots.clear(expecting: IssuePendingExpectation(r), for: a))
        XCTAssertEqual(slots.state(for: a), .empty)
    }

    func testEnvelopeKeepsSummaryAndTargetAndRejectsForeignBinding() throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let env = try record(bridge: "bridge-a", device: "dev-1")
        XCTAssertTrue(try slots.reserve(env, for: key))
        XCTAssertEqual(slots.state(for: key), .pending(env), "信封保留 summary 与 targetId")
        let bytes = try env.encoded()
        XCTAssertEqual(IssuePendingEnvelope.restore(bytes, bridgeScope: "bridge-b", deviceId: "dev-1"), .lost, "绑定不符为 lost")
        XCTAssertEqual(IssuePendingEnvelope.restore(Data("{}".utf8), bridgeScope: "bridge-a", deviceId: "dev-1"), .lost, "解码失败为 lost")
    }

    func testMissingIdentityHasNoSlot() {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        XCTAssertEqual(slots.state(for: nil), .noIdentity, "缺少 Bridge 或设备标识时不读不写")
    }

    func testRecordFromAnotherBindingIsLostNotReplayable() throws {
        let backend = MemoryIssuePendingSlotBackend()
        let slots = IssuePendingSlots(backend: backend)
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        try backend.write(try record(bridge: "bridge-z", device: "dev-1").encoded(), for: key)
        XCTAssertEqual(slots.state(for: key), .lost, "绑定不符只提示，不作为可重投记录")
    }

    // S1：读不了不算空：不能新建、不能覆盖、不能清除。
    func testUnreadableSlotIsNotEmptyAndCannotBeOverwritten() throws {
        let backend = MemoryIssuePendingSlotBackend()
        let slots = IssuePendingSlots(backend: backend)
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        backend.markUnreadable(key)
        XCTAssertEqual(slots.state(for: key), .unreadable)
        XCTAssertFalse(try slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key), "读取失败的槽不能新建")
        XCTAssertFalse(try slots.clear(expecting: IssuePendingExpectation(try record(bridge: "bridge-a", device: "dev-1")), for: key))
    }

    // S3：CAS —— 更新与清除都要求 clientMsgId 与 createdAt 一致；不一致即零写入。
    func testCompareAndSwapRequiresMatchingClientMsgIdAndCreatedAt() throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let original = try record(bridge: "bridge-a", device: "dev-1")
        XCTAssertTrue(try slots.reserve(original, for: key))
        XCTAssertFalse(try slots.reserve(try record(bridge: "bridge-a", device: "dev-1", msg: "00000000-0000-4000-8000-0000000000a2"), for: key), "已有记录时不能再新建")
        let otherMsg = try record(bridge: "bridge-a", device: "dev-1", msg: "00000000-0000-4000-8000-0000000000a2")
        XCTAssertFalse(try slots.update(original, expecting: IssuePendingExpectation(otherMsg), for: key))
        let otherTime = try record(bridge: "bridge-a", device: "dev-1", at: 2)
        XCTAssertFalse(try slots.clear(expecting: IssuePendingExpectation(otherTime), for: key))
        XCTAssertTrue(try slots.update(original, expecting: IssuePendingExpectation(original), for: key))
        XCTAssertTrue(try slots.clear(expecting: IssuePendingExpectation(original), for: key))
        XCTAssertEqual(slots.state(for: key), .empty)
    }

    // S2：文件后端——目录 0700、文件 0600、原子替换、读回一致。
    func testFileBackendPermissionsAndAtomicReplacement() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root))
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let first = try record(bridge: "bridge-a", device: "dev-1")
        XCTAssertTrue(try slots.reserve(first, for: key))
        let attrs = try FileManager.default.attributesOfItem(atPath: root.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(files.count, 1, "临时文件不留在目录里")
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(files[0]).path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue(files[0].hasSuffix(".v1.json"), "文件名带版本号")
        XCTAssertEqual(slots.state(for: key), .pending(first), "读回一致")
        let second = try record(bridge: "bridge-a", device: "dev-1", at: 5)
        XCTAssertTrue(try slots.update(second, expecting: IssuePendingExpectation(first), for: key))
        XCTAssertEqual(slots.state(for: key), .pending(second), "原子替换后读到新内容")
    }

    // S2：符号链接、超长文件都读取失败（unreadable），不当作空槽。
    func testFileBackendRejectsSymlinkAndOversizedFiles() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = FileIssuePendingSlotBackend(root: root)
        let slots = IssuePendingSlots(backend: backend)
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        XCTAssertTrue(try slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key))
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: root.path).first)
        let target = root.appendingPathComponent(file).path
        // 把槽文件换成指向别处的符号链接
        let elsewhere = root.deletingLastPathComponent().appendingPathComponent("w2-elsewhere-\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: elsewhere)
        try FileManager.default.removeItem(atPath: target)
        try FileManager.default.createSymbolicLink(atPath: target, withDestinationPath: elsewhere.path)
        XCTAssertEqual(slots.state(for: key), .unreadable, "符号链接不能读")
        try? FileManager.default.removeItem(at: elsewhere)
        // 超长文件
        try FileManager.default.removeItem(atPath: target)
        try Data(repeating: 0x20, count: PrivateFile.defaultMaxBytes + 1).write(to: URL(fileURLWithPath: target))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target)
        XCTAssertEqual(slots.state(for: key), .unreadable, "超长文件拒绝读取")
    }

    // S2/L1：损坏的内容（能读但解不开）是 lost，不是 unreadable，也不作为可重投记录。
    func testCorruptFileIsLost() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = FileIssuePendingSlotBackend(root: root)
        let slots = IssuePendingSlots(backend: backend)
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        XCTAssertTrue(try slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key))
        let file = root.appendingPathComponent(try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: root.path).first)).path
        try Data("not json".utf8).write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        XCTAssertEqual(slots.state(for: key), .lost)
        XCTAssertFalse(try slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key), "损坏的槽不能被覆盖（N4）")
        let fingerprint = try XCTUnwrap(slots.lostFingerprint(for: key))
        XCTAssertFalse(try slots.clearLost(fingerprint: "其他字节", for: key), "指纹不符不清除（A1 #4）")
        XCTAssertTrue(try slots.clearLost(fingerprint: fingerprint, for: key), "指纹一致才清除 lost 槽（N1）")
        XCTAssertEqual(slots.state(for: key), .empty)
    }

    // A1 #4：清除 lost 绑定打开确认框时的原始字节；字节被换掉后，旧确认不再清除。
    func testClearLostRequiresSameFingerprint() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root))
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        XCTAssertTrue(try slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key))
        let file = root.appendingPathComponent(try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: root.path).first)).path
        try Data("not json".utf8).write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        let shown = try XCTUnwrap(slots.lostFingerprint(for: key))
        try Data("still not json".utf8).write(to: URL(fileURLWithPath: file))
        XCTAssertFalse(try slots.clearLost(fingerprint: shown, for: key), "字节已变：旧确认不清除")
        XCTAssertEqual(slots.state(for: key), .lost)
        let now = try XCTUnwrap(slots.lostFingerprint(for: key))
        XCTAssertTrue(try slots.clearLost(fingerprint: now, for: key))
        XCTAssertEqual(slots.state(for: key), .empty)
    }

    // L1：文件名为 SHA-256(JSON 数组 ["issue-pending-v1", bridgeScope, deviceId])。
    func testFilenameIsDigestOfVersionedJSONArray() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root))
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        XCTAssertTrue(try slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key))
        let material = try JSONEncoder().encode(["issue-pending-v1", "bridge-a", "dev-1"])
        let expected = SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined() + ".v1.json"
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [expected])
    }

    // N3：根目录不是目录（普通文件）时拒绝写入，不覆盖。
    func testRootThatIsNotDirectoryRefusesWrites() throws {
        let root = tempRoot()
        try Data("x".utf8).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root))
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        XCTAssertEqual(slots.state(for: key), .unreadable, "根不是目录时槽不可读")
        XCTAssertFalse(try slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key), "不能新建到非目录根中")
        XCTAssertEqual(try String(contentsOf: root, encoding: .utf8), "x", "原文件不被覆盖")
    }

    // L2：同一根目录的两个文件后端实例（模拟重启）读到同一条记录。
    func testRecordSurvivesRestartWithAFreshBackendOnTheSameRoot() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let first = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root))
        let env = try record(bridge: "bridge-a", device: "dev-1")
        XCTAssertTrue(try first.reserve(env, for: key))
        let restarted = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root))
        XCTAssertEqual(restarted.state(for: key), .pending(env), "重启后记录仍在")
    }

    // L5：槽键只在两个标识都存在时产生；缺少连接时为 nil（MacSession 未连接）。
    func testSlotKeyIsNilWithoutAConnectedBridge() {
        let session = MacSession()
        XCTAssertNil(session.issuePendingSlotKey, "没有已认证的 Bridge 与设备时没有槽")
    }

    // A1 #3：首次建根目录时父目录与根目录各同步一次（顺序：先父目录，再根目录）。
    func testFirstDirectoryCreationIsSynced() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let synced = AcceptanceBox<[String]>([])
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root, syncDirectory: { path in synced.value.append(path); return true }))
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        XCTAssertTrue((try? slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key)) ?? false)
        XCTAssertEqual(synced.value.first, root.deletingLastPathComponent().path, "最近的父目录先同步")
        XCTAssertEqual(synced.value.last, root.path, "根目录最后同步")
    }

    // A1 #3：unlink 之后也要目录同步；同步失败时清除报错。
    func testUnlinkIsSyncedAndFailureSurfaces() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ok = AcceptanceBox(true)
        let synced = AcceptanceBox<[String]>([])
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root, syncDirectory: { path in synced.value.append(path); return ok.value }))
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let envelope = try record(bridge: "bridge-a", device: "dev-1")
        XCTAssertTrue((try? slots.reserve(envelope, for: key)) ?? false)
        synced.value.removeAll()
        XCTAssertTrue((try? slots.clear(expecting: IssuePendingExpectation(envelope), for: key)) ?? false)
        XCTAssertEqual(synced.value, [root.path], "unlink 之后同步根目录")
        XCTAssertTrue((try? slots.reserve(envelope, for: key)) ?? false)
        ok.value = false
        // unlink 已生效但落盘未知：清除必须报失败，调用方不得把它当作已确认清除。
        XCTAssertFalse((try? slots.clear(expecting: IssuePendingExpectation(envelope), for: key)) ?? false, "同步失败：清除不得报成功")
    }

    // O1-186 第 3 项：rename 之后目录同步失败时 reserve 失败（向上传播），不视为已写入。
    func testDirectorySyncFailureMakesReserveFail() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root, syncDirectory: { _ in false }))
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        XCTAssertFalse((try? slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key)) ?? false, "目录同步失败：reserve 不得成功")
    }
}
