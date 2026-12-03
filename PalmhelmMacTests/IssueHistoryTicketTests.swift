import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// M6 §5：历史票据的采纳规则与查询 limit 的边界。
final class IssueHistoryTicketTests: XCTestCase {
    private func ticket(epoch: Int = 1, bridge: String = "bridge-a", device: String = "dev-1", viewer: String? = "v1",
                        signature: String = "s1@g1", source: String? = "s1", limit: Int = 20, revision: Int = 1) -> IssueHistoryTicket {
        IssueHistoryTicket(epoch: epoch, bridgeId: bridge, deviceId: device, viewerKey: viewer, sourceSignature: signature,
                           sourceId: source, limit: limit, revision: revision)
    }

    func testTicketMatchesOnlyWhenEveryFieldStillMatches() {
        let started = ticket()
        XCTAssertTrue(started == ticket())
        XCTAssertFalse(started == ticket(epoch: 2), "换连接")
        XCTAssertFalse(started == ticket(bridge: "bridge-b"), "换 Bridge")
        XCTAssertFalse(started == ticket(device: "dev-2"), "换设备")
        XCTAssertFalse(started == ticket(viewer: "v2"), "账号变化")
        XCTAssertFalse(started == ticket(signature: "s1@g2"), "来源代次变化")
        XCTAssertFalse(started == ticket(source: nil), "筛选变化")
        XCTAssertFalse(started == ticket(revision: 2), "重建 pager 的修订变化")
    }

    func testLimitIsClampedToOneThroughFifty() {
        XCTAssertEqual(IssueHistoryTicket.clampedLimit(0), 1)
        XCTAssertEqual(IssueHistoryTicket.clampedLimit(20), 20)
        XCTAssertEqual(IssueHistoryTicket.clampedLimit(999), 50)
    }

    func testSourceSignatureIgnoresOrderAndKeepsGenerations() throws {
        let a = try JSONDecoder().decode(IssueTaskSource.self, from: Data(#"{"sourceId":"a","repo":"o/a","generation":"1"}"#.utf8))
        let b = try JSONDecoder().decode(IssueTaskSource.self, from: Data(#"{"sourceId":"b","repo":"o/b","generation":"2"}"#.utf8))
        XCTAssertEqual(IssueHistoryTicket.signature([a, b]), IssueHistoryTicket.signature([b, a]))
        let bRegen = try JSONDecoder().decode(IssueTaskSource.self, from: Data(#"{"sourceId":"b","repo":"o/b","generation":"3"}"#.utf8))
        XCTAssertNotEqual(IssueHistoryTicket.signature([a, b]), IssueHistoryTicket.signature([a, bRegen]), "同 ID 换代次不同签名")
    }
}
