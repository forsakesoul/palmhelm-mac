import Foundation
import PalmhelmKit
import XCTest
@testable import PalmhelmMac

// #160 M3 §8：Hook 窄方法的固定路径与 body、参数校验先于请求、不跟随重定向、错误体不外泄、回包校验。
// 只用 URLProtocol 替身与临时数据目录；不读取真实 hook.secret，不连真实 Bridge。

final class HookStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [Data] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        HookStub.requests.append(request)
        HookStub.bodies.append(request.httpBody ?? HookStub.readStream(request.httpBodyStream) ?? Data())
        let (code, headers, data) = HookStub.handler?(request) ?? (500, [:], Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    /// URLSession 把 POST body 交给 URLProtocol 时是流，不是 httpBody。
    static func readStream(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

final class HookClientSourcesTests: XCTestCase {
    private let secret = "test-secret"
    private var dataDir: URL!

    override func setUpWithError() throws {
        dataDir = FileManager.default.temporaryDirectory.appendingPathComponent("hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try secret.write(to: dataDir.appendingPathComponent("hook.secret"), atomically: true, encoding: .utf8)
        HookStub.requests = []
        HookStub.bodies = []
        HookStub.handler = nil
    }

    override func tearDownWithError() throws {
        HookStub.handler = nil
        try? FileManager.default.removeItem(at: dataDir)
    }

    private func makeClient() -> HookClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [HookStub.self]
        var client = HookClient(dataDir: dataDir.path, hookPort: 9)
        client.sessionConfiguration = cfg
        return client
    }

    private func json(_ s: String) -> Data { Data(s.utf8) }

    private func bodyObject(_ index: Int) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: HookStub.bodies[index]) as? [String: Any])
    }

    private let sid = "0123456789abcdef"

    // §8 固定路径、方法、body 与认证头
    func testFixedPathsMethodsAndBodies() async throws {
        HookStub.handler = { req in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("GET", "/hooks/github/sources"):
                return (200, [:], self.json(#"{"sources":[{"sourceId":"0123456789abcdef","repo":"octo/handoff","generation":"7"}],"sourceGeneration":"7"}"#))
            case ("POST", "/hooks/github/sources"):
                return (200, [:], self.json(#"{"source":{"sourceId":"fedcba9876543210","repo":"octo/new","generation":"8"},"sourceGeneration":"8"}"#))
            case ("DELETE", "/hooks/github/sources/0123456789abcdef"):
                return (200, [:], self.json(#"{"removed":true,"sourceGeneration":"9"}"#))
            case ("POST", "/hooks/devices/0123456789abcdef/github-sources-permission"):
                return (200, [:], self.json(#"{"device":{"id":"0123456789abcdef","manageGitHubSources":true}}"#))
            default:
                return (404, [:], Data())
            }
        }
        let c = makeClient()
        _ = try await c.sources(discover: false)
        XCTAssertEqual(HookStub.requests[0].url?.query, nil)
        XCTAssertEqual(HookStub.requests[0].httpMethod, "GET")

        _ = try await c.sources(discover: true)
        XCTAssertEqual(HookStub.requests[1].url?.query, "discover=1")

        let added = try await c.addSource(repo: "octo/new")
        XCTAssertEqual(added.repo, "octo/new")
        XCTAssertEqual(HookStub.requests[2].httpMethod, "POST")
        XCTAssertEqual(try bodyObject(2) as NSDictionary, ["repo": "octo/new"] as NSDictionary, "body 恰好是 repo")

        let removed = try await c.removeSource(sourceId: sid, generation: "7")
        XCTAssertTrue(removed)
        XCTAssertEqual(HookStub.requests[3].httpMethod, "DELETE")
        XCTAssertEqual(HookStub.requests[3].url?.query, "generation=7")

        try await c.setManageGitHubSources(deviceId: sid, enabled: true)
        XCTAssertEqual(try bodyObject(4) as NSDictionary, ["enabled": true] as NSDictionary, "body 恰好是 enabled")

        for r in HookStub.requests {
            XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Hook \(secret)", "认证头只带本机密钥")
        }
    }

    // §8 参数非法时在发请求之前失败
    func testRejectsInvalidIdsBeforeRequest() async {
        HookStub.handler = { _ in (200, [:], self.json("{}")) }
        let c = makeClient()
        for generation in ["0", "05", "+5", ""] {
            await assertInvalid { _ = try await c.removeSource(sourceId: self.sid, generation: generation) }
        }
        await assertInvalid { _ = try await c.removeSource(sourceId: "XYZ", generation: "7") }
        await assertInvalid { _ = try await c.addSource(repo: "bad repo") }
        await assertInvalid { try await c.setManageGitHubSources(deviceId: "short", enabled: true) }
        await assertInvalid { try await c.setPermission(deviceId: "../x", .control) }
        await assertInvalid { try await c.remove(deviceId: "../x") }
        XCTAssertEqual(HookStub.requests.count, 0, "参数非法不得发出任何请求")
    }

    private func assertInvalid(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("应当因参数非法失败", file: file, line: line)
        } catch HookClient.HookError.invalidRequest {
        } catch {
            XCTFail("错误类别应为 invalidRequest，实际为 \(error)", file: file, line: line)
        }
    }

    // §8 不跟随重定向；409 只保留类别，错误体与密钥不进入描述
    func testRedirectIsNotFollowedAndConflictHasNoBody() async throws {
        HookStub.handler = { _ in (302, ["Location": "http://evil.example/steal"], Data()) }
        let c = makeClient()
        do {
            _ = try await c.sources(discover: false)
            XCTFail("重定向应当失败")
        } catch HookClient.HookError.http(let code) {
            XCTAssertEqual(code, 302)
        }
        XCTAssertEqual(HookStub.requests.count, 1, "不跟随重定向")

        HookStub.requests = []
        HookStub.handler = { _ in (409, [:], self.json("secret-body-text")) }
        do {
            _ = try await c.removeSource(sourceId: sid, generation: "7")
            XCTFail("409 应当失败")
        } catch let error as HookClient.HookError {
            guard case .conflict = error else { return XCTFail("应为 conflict") }
            let description = "\(error)"
            XCTAssertFalse(description.contains("secret-body-text"), "错误体不进入描述")
            XCTAssertFalse(description.contains(secret), "密钥不进入描述")
        }
    }

    // §8 回包与请求不一致、或 id 不规范 → invalidResponse
    func testResponseMismatchIsInvalid() async throws {
        HookStub.handler = { req in
            if req.url?.path == "/hooks/github/sources" {
                return (200, [:], self.json(#"{"source":{"sourceId":"fedcba9876543210","repo":"octo/other","generation":"8"},"sourceGeneration":"8"}"#))
            }
            return (200, [:], self.json(#"{"device":{"id":"0123456789abcdef","manageGitHubSources":false}}"#))
        }
        let c = makeClient()
        do {
            _ = try await c.addSource(repo: "octo/new")
            XCTFail("repo 不一致应当失败")
        } catch HookClient.HookError.invalidResponse {
        }
        do {
            try await c.setManageGitHubSources(deviceId: sid, enabled: true)
            XCTFail("开关值不一致应当失败")
        } catch HookClient.HookError.invalidResponse {
        }
    }

    // h8：全新库从未增删来源时清单代次为 "0"，应为合法空清单；单项代次仍须 ≥ 1。
    func testFreshLibraryListGenerationZeroIsAccepted() async throws {
        HookStub.handler = { _ in (200, [:], self.json(#"{"sources":[],"sourceGeneration":"0"}"#)) }
        let empty = try await makeClient().sources(discover: false)
        XCTAssertTrue(empty.sources.isEmpty)

        HookStub.handler = { _ in (200, [:], self.json(#"{"sources":[{"sourceId":"0123456789abcdef","repo":"octo/handoff","generation":"0"}],"sourceGeneration":"1"}"#)) }
        do {
            _ = try await makeClient().sources(discover: false)
            XCTFail("单项代次为 0 应当失败")
        } catch HookClient.HookError.invalidResponse {
        }
    }

    // L1：Bridge 对已存在仓库按小写键幂等返回原写法：仅大小写不同不算回包不一致。
    func testAddSourceAcceptsCaseOnlyRepoDifference() async throws {
        HookStub.handler = { _ in
            (200, [:], self.json(#"{"source":{"sourceId":"fedcba9876543210","repo":"Octo/Repo","generation":"8"},"sourceGeneration":"8"}"#))
        }
        let c = makeClient()
        let item = try await c.addSource(repo: "octo/repo")
        XCTAssertEqual(item.repo, "Octo/Repo")
    }
}

/// 领取写路径（M6 E2）：回环地址、Hook 认证头、精确 body、不跟随重定向、错误码按 Kit 解码且不回显 body 或 Secret。
final class HookClaimRouteTests: XCTestCase {
    private let secret = "test-secret-claim"
    private let claimId = "0123456789abcdef0123456789abcdef"
    private var dataDir: URL!

    override func setUpWithError() throws {
        dataDir = FileManager.default.temporaryDirectory.appendingPathComponent("hook-claim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try secret.write(to: dataDir.appendingPathComponent("hook.secret"), atomically: true, encoding: .utf8)
        HookStub.requests = []
        HookStub.bodies = []
        HookStub.handler = nil
    }

    override func tearDownWithError() throws {
        HookStub.handler = nil
        try? FileManager.default.removeItem(at: dataDir)
    }

    private func makeClient() -> HookClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [HookStub.self]
        var client = HookClient(dataDir: dataDir.path, hookPort: 9)
        client.sessionConfiguration = cfg
        return client
    }

    private let okBody = Data(#"{"released":false,"cancelledCount":0,"mayStillRun":false,"status":"holding"}"#.utf8)

    func testCheckPostsExactBodyToLoopbackWithHookAuth() async throws {
        HookStub.handler = { _ in (200, ["Content-Type": "application/json"], self.okBody) }
        _ = try await makeClient().checkIssueClaim(claimId: claimId, generation: "7")
        let req = try XCTUnwrap(HookStub.requests.first)
        XCTAssertEqual(req.url?.absoluteString, "http://127.0.0.1:9/hooks/github/claims/\(claimId)/check")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Hook \(secret)")
        XCTAssertEqual(HookStub.bodies.first, IssueTaskClaimBody.check(generation: "7"), "body 精确")
    }

    func testRedirectIsNotFollowed() async throws {
        HookStub.handler = { _ in (302, ["Location": "http://example.invalid/steal"], Data()) }
        do {
            _ = try await makeClient().releaseIssueClaim(claimId: claimId, generation: "7")
            XCTFail("302 不应被当作成功")
        } catch {}
        XCTAssertEqual(HookStub.requests.count, 1, "不跟随重定向")
        XCTAssertFalse(HookStub.requests.contains { $0.url?.host == "example.invalid" })
    }

    func testFixedErrorCodesAreDecodedAndBodyIsNotEchoed() async throws {
        for code in ["claim_changed", "busy", "shutting_down", "not_found"] {
            HookStub.handler = { _ in (409, [:], Data(#"{"error":"\#(code)","detail":"secret-\#(self.secret)"}"#.utf8)) }
            do {
                _ = try await makeClient().checkIssueClaim(claimId: claimId, generation: "7")
                XCTFail("\(code) 应为错误")
            } catch {
                let e = try XCTUnwrap(error as? IssueTaskError, "使用 Kit 的错误类型")
                XCTAssertEqual(e, .http(status: 409, code: code, reason: nil, holderLabel: nil))
                XCTAssertFalse("\(error)".contains(secret), "错误描述不含 Secret")
                XCTAssertFalse("\(error)".contains("detail"), "错误描述不含 body")
            }
        }
    }

    func testInvalidClaimIdSendsNothing() async throws {
        HookStub.handler = { _ in (200, [:], self.okBody) }
        do {
            _ = try await makeClient().checkIssueClaim(claimId: "BAD", generation: "7")
            XCTFail("非法 id 不应发出")
        } catch {}
        XCTAssertEqual(HookStub.requests.count, 0, "非法 id 零请求")
    }
}

extension HookClaimRouteTests {
    // L2：401 映射为 unauthorized（修复提示），与其它 Hook 调用一致。
    func testUnauthorizedClaimMapsToHookUnauthorized() async throws {
        HookStub.handler = { _ in (401, [:], Data(#"{"error":"unauthorized"}"#.utf8)) }
        do {
            _ = try await makeClient().checkIssueClaim(claimId: "0123456789abcdef0123456789abcdef", generation: "7")
            XCTFail("401 应为错误")
        } catch {
            if case HookClient.HookError.unauthorized = error {} else { XCTFail("应映射为 unauthorized") }
        }
    }
}
