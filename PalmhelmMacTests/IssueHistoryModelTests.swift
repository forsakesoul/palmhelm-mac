import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// M6 §5：历史分页——游标原样传递、nextCursor 为 nil 即末页、迟到回包丢弃。
@MainActor
final class IssueHistoryModelTests: XCTestCase {
    private func base(source: String? = nil) -> IssueHistoryTicket {
        IssueHistoryTicket(epoch: 1, bridgeId: "bridge-a", deviceId: "dev-1", viewerKey: "v1", sourceSignature: "s1@g1",
                           sourceId: source, limit: 20, revision: 0)
    }

    private func page(_ items: [String], next: String?) throws -> IssueTaskHistoryPage {
        let rows = items.map { #"{"id":"\#($0)","acceptedAt":1,"dispatchState":"unknown","sourceHidden":true,"source":{"kind":"hidden","id":"s","available":false}}"# }.joined(separator: ",")
        return try JSONDecoder().decode(IssueTaskHistoryPage.self, from: Data(#"{"items":[\#(rows)],"nextCursor":\#(next.map { "\"\($0)\"" } ?? "null")}"#.utf8))
    }

    func testCursorPassesThroughUnchangedAndNilEndsTheList() async throws {
        let model = IssueHistoryModel()
        var seen: [String?] = []
        let first = try page(["h1", "h2"], next: "c1")
        let last = try page(["h3"], next: nil)
        model.fetch = { _, cursor in
            seen.append(cursor)
            return cursor == nil ? first : last
        }
        let t = base()
        await model.start(t)
        XCTAssertEqual(model.pager.items.map(\.id), ["h1", "h2"])
        XCTAssertEqual(model.pager.phase, .idle, "还有下一页，不是末页")
        let started = try XCTUnwrap(model.ticket)
        await model.loadMore(for: started)
        XCTAssertEqual(seen, [nil, "c1"], "游标原样传递")
        XCTAssertEqual(model.pager.items.map(\.id), ["h1", "h2", "h3"], "保留服务器顺序")
        XCTAssertEqual(model.pager.phase, .end, "nextCursor 为 nil 即末页")
    }

    func testLateReplyAfterTicketChangeIsDropped() async throws {
        let model = IssueHistoryModel()
        let gate = AcceptanceGate()
        let stale = try page(["old"], next: nil)
        model.fetch = { _, _ in
            await gate.wait()
            return stale
        }
        let task = Task { @MainActor in await model.start(self.base()) }
        // 首屏在途时票据被新的首屏替换（例如来源代次变化）。
        model.fetch = { _, _ in try self.page(["new"], next: nil) }
        await model.start(IssueHistoryTicket(epoch: 1, bridgeId: "bridge-a", deviceId: "dev-1", viewerKey: "v1",
                                             sourceSignature: "s1@g2", sourceId: nil, limit: 20, revision: 0))
        await gate.release()
        await task.value
        XCTAssertEqual(model.pager.items.map(\.id), ["new"], "迟到的旧回包不落地")
    }

    // M6 R4：复位后在途回包不落地，行与票据清空。
    func testResetDropsRowsAndLateReplies() async throws {
        let model = IssueHistoryModel()
        let gate = AcceptanceGate()
        let inFlight = AcceptanceBox(false)
        model.fetch = { _, _ in
            inFlight.value = true
            await gate.wait()
            return try self.page(["late"], next: nil)
        }
        let task = Task { @MainActor in await model.start(self.base()) }
        for _ in 0..<2000 where !inFlight.value { await Task.yield() }   // 确认回包确实在途
        model.reset()
        await gate.release()
        await task.value
        XCTAssertTrue(model.pager.items.isEmpty, "复位后不落地")
        XCTAssertNil(model.ticket)
    }

    // M6 §5 恢复：source_changed 清旧行并只自动重开一次；不循环。
    func testSourceChangedRestartsFirstPageOnceAndDoesNotLoop() async throws {
        let model = IssueHistoryModel()
        var calls = 0
        model.fetch = { _, _ in
            calls += 1
            if calls == 1 { throw IssueTaskError.http(status: 409, code: "source_changed", reason: nil, holderLabel: nil) }
            return try self.page(["fresh"], next: nil)
        }
        await model.start(base())
        XCTAssertEqual(calls, 2, "只自动重开一次")
        XCTAssertEqual(model.pager.items.map(\.id), ["fresh"])
        // 再次失败（第三次）不再自动恢复，给出失败相位。
        var more = 0
        model.fetch = { _, _ in
            more += 1
            throw IssueTaskError.http(status: 409, code: "source_changed", reason: nil, holderLabel: nil)
        }
        await model.start(base())
        XCTAssertEqual(more, 2, "恢复后再失败不循环")
        if case .failed = model.pager.phase {} else { XCTFail("应给出显式重试") }
    }

    // M6 §5 恢复：not_found 在用筛选时清掉筛选，回到无筛选首屏。
    func testNotFoundClearsSourceFilterAndRestartsUnfiltered() async throws {
        let model = IssueHistoryModel()
        var queries: [IssueTaskHistoryQuery] = []
        model.fetch = { q, _ in
            queries.append(q)
            if q.sourceId != nil { throw IssueTaskError.http(status: 404, code: "not_found", reason: nil, holderLabel: nil) }
            return try self.page(["all"], next: nil)
        }
        await model.start(base(source: "s1"))
        XCTAssertEqual(queries.map(\.sourceId), ["s1", nil], "清掉筛选后无筛选首屏")
        XCTAssertNil(model.ticket?.sourceId)
        XCTAssertEqual(model.pager.items.map(\.id), ["all"])
    }

    // M6 §5：续页得到 manualOnly 时不与 GitHub 页拼接，丢弃并重开一次首屏。
    func testManualOnlyContinuationIsNotStitchedWithGitHubRows() async throws {
        let model = IssueHistoryModel()
        var cursors: [String?] = []
        var firstPages = 0
        model.fetch = { _, cursor in
            cursors.append(cursor)
            if cursor == nil {
                firstPages += 1
                // 第一次是 GitHub 首屏；重开后的首屏返回新数据。
                return firstPages == 1 ? try self.page(["gh1"], next: "c1") : try self.page(["fresh"], next: nil)
            }
            return try self.manualPage(["manual1"])
        }
        await model.start(base())
        await model.loadMore(for: try XCTUnwrap(model.ticket))
        XCTAssertEqual(cursors, [nil, "c1", nil], "续页 manualOnly 后从头重开一次")
        XCTAssertEqual(model.pager.items.map(\.id), ["fresh"], "GitHub 行与 manualOnly 行都不拼接")
    }

    private func manualPage(_ items: [String]) throws -> IssueTaskHistoryPage {
        let rows = items.map { #"{"id":"\#($0)","acceptedAt":1,"dispatchState":"unknown","sourceHidden":true,"source":{"kind":"hidden","id":"s","available":false}}"# }.joined(separator: ",")
        return try JSONDecoder().decode(IssueTaskHistoryPage.self, from: Data(#"{"items":[\#(rows)],"nextCursor":null,"manualOnly":true}"#.utf8))
    }

    // H1：失败后重试发出 1 次请求，并沿用原游标。
    func testRetryAfterFailureSendsExactlyOneRequest() async throws {
        let model = IssueHistoryModel()
        var calls = 0
        model.fetch = { _, _ in
            calls += 1
            if calls == 1 { throw URLError(.timedOut) }
            return try self.page(["back"], next: nil)
        }
        await model.start(base())
        let current = try XCTUnwrap(model.ticket)
        XCTAssertEqual(calls, 1)
        await model.retry(for: current)
        XCTAssertEqual(calls, 2, "重试只发出一次请求")
        XCTAssertEqual(model.pager.items.map(\.id), ["back"])
    }

    // H2：关闭历史只作废在途回包，已加载的行与票据保留；复位才清空。
    func testInvalidateKeepsRowsAndLateReplyIsDropped() async throws {
        let model = IssueHistoryModel()
        model.fetch = { _, _ in try self.page(["kept"], next: nil) }
        await model.start(base())
        XCTAssertEqual(model.pager.items.map(\.id), ["kept"])
        let gate = AcceptanceGate()
        let inFlight = AcceptanceBox(false)
        model.fetch = { _, _ in
            inFlight.value = true
            await gate.wait()
            return try self.page(["late"], next: nil)
        }
        let current = try XCTUnwrap(model.ticket)
        let task = Task { @MainActor in await model.loadMore(for: current) }
        for _ in 0..<2000 where !inFlight.value { await Task.yield() }
        model.invalidateInFlight()
        await gate.release()
        await task.value
        XCTAssertEqual(model.pager.items.map(\.id), ["kept"], "作废后迟到回包不落地，原行保留")
        XCTAssertNotNil(model.ticket, "票据保留")
    }
}
