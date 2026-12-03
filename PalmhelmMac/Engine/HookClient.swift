import Foundation
import PalmhelmKit

/// 本机管理口里的操作（测试可注入假实现，不碰真实 Bridge）。来源与能力方法有默认实现，旧假对象无需修改。
protocol HookAdmin: Sendable {
    func issuePairCode() async throws -> HookClient.PairCode
    func setPermission(deviceId: String, _ permission: DevicePermission) async throws
    func devices(all: Bool) async throws -> [HookClient.Device]
    func remove(deviceId: String) async throws
    func sources(discover: Bool) async throws -> HookClient.SourceList
    func addSource(repo: String) async throws -> HookClient.SourceItem
    func removeSource(sourceId: String, generation: String) async throws -> Bool
    func checkIssueClaim(claimId: String, generation: String) async throws -> IssueTaskClaimResult
    func releaseIssueClaim(claimId: String, generation: String) async throws -> IssueTaskClaimResult
    func setManageGitHubSources(deviceId: String, enabled: Bool) async throws
}

extension HookAdmin {
    func sources(discover: Bool) async throws -> HookClient.SourceList { throw HookClient.HookError.http(404) }
    func addSource(repo: String) async throws -> HookClient.SourceItem { throw HookClient.HookError.http(404) }
    func removeSource(sourceId: String, generation: String) async throws -> Bool { throw HookClient.HookError.http(404) }
    func setManageGitHubSources(deviceId: String, enabled: Bool) async throws { throw HookClient.HookError.http(404) }
    /// 领取核对与释放（M6 §3.2）：默认明确失败，未用的替身不会偶然进入真实 Hook。
    func checkIssueClaim(claimId: String, generation: String) async throws -> IssueTaskClaimResult { throw HookClient.HookError.http(404) }
    func releaseIssueClaim(claimId: String, generation: String) async throws -> IssueTaskClaimResult { throw HookClient.HookError.http(404) }
}

// 本机 owner 管理入口：Hook 密钥 + 回环（Bridge 钩子口）。密钥只从数据目录私有文件读，不进日志，不出现在任何错误描述里。
struct HookClient: HookAdmin, Sendable {
    struct PairCode: Sendable { let code: String; let expiresT: Int }
    struct Device: Decodable, Sendable, Identifiable {
        let id: String
        let name: String
        let pairedT: Int
        let lastSeenT: Int?
        let paused: Bool
        let revoked: Bool
        /// readonly | control；旧 Bridge 没有该字段。
        let permission: String?
        /// 是否允许管理 GitHub 来源；旧 Bridge 缺失即 nil。
        var manageGitHubSources: Bool? = nil
    }
    struct SourceItem: Decodable, Sendable, Equatable {
        let sourceId: String
        let repo: String
        let generation: String
    }
    struct SourceList: Decodable, Sendable, Equatable {
        let sources: [SourceItem]
        let sourceGeneration: String
        /// 只在 discover=1 时出现。
        let discovered: [String]?
    }
    private struct DevicesPage: Decodable { let devices: [Device]; let next: String? }
    private struct PairResp: Decodable { let code: String; let expiresT: Int }

    /// 错误只保留类别与状态码；错误体不解码、不进入描述（见 §1.3）。
    enum HookError: Error {
        case bridgeNotRunning, unauthorized, invalidResponse, invalidRequest
        /// HTTP 409：调用方只重读，不自动重试。
        case conflict
        case http(Int)
    }

    let dataDir: String
    let hookPort: Int
    /// 测试接缝：生产传 nil（临时 ephemeral 配置）；测试注入 URLProtocol 替身。
    var sessionConfiguration: URLSessionConfiguration? = nil

    private var secret: String? {
        let url = URL(fileURLWithPath: dataDir).appendingPathComponent("hook.secret")
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 不跟随重定向：3xx 原样当作失败（避免把密钥头带到别处）。
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private func makeSession() -> URLSession {
        let cfg = sessionConfiguration ?? URLSessionConfiguration.ephemeral
        cfg.proxyConfigurations = []   // 显式不用系统代理（macOS 14+）
        cfg.connectionProxyDictionary = [:]   // 同时清空旧式代理字典，保证带密钥的请求不经任何代理
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)
    }

    /// 领取写请求（M6 §3.2）：与 request 同样的回环 Secret 与不跟随重定向；非 2xx 保留状态码与有界错误体中的 code，不把原 body、路径或 Secret 写进错误。
    private func claimRequest(_ method: String, _ path: String, body: Data) async throws -> Data {
        guard let secret else { throw HookError.bridgeNotRunning }
        guard let url = URL(string: "http://127.0.0.1:\(hookPort)\(path)") else { throw HookError.invalidRequest }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 5
        req.setValue("Hook \(secret)", forHTTPHeaderField: "Authorization")
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard data.count <= 64 * 1024 else { throw HookError.invalidResponse }
        // E1：与设备路径同一套 Kit 解码（{"error": …}），只取 code，不回显整段错误体。
        // L2：401 与其它 Hook 调用一致，映射为 unauthorized（修复提示）。
        if code == 401 { throw HookError.unauthorized }
        guard (200..<300).contains(code) else { throw IssueTaskError.failure(status: code, body: data, optionsRoute: false) }
        return data
    }

    private func writeIssueClaim(claimId: String, generation: String, release: Bool) async throws -> IssueTaskClaimResult {
        guard IssueTaskClaimBody.validClaimId(claimId), IssueTaskClaimBody.validGeneration(generation) else {
            throw HookError.invalidRequest
        }
        let action = release ? "release" : "check"
        let body = release ? IssueTaskClaimBody.release(generation: generation) : IssueTaskClaimBody.check(generation: generation)
        let data = try await claimRequest("POST", "/hooks/github/claims/\(claimId)/\(action)", body: body)
        // 解码失败按结果不明处理（上层映射为 unknown），不乐观释放。
        guard let result = try? JSONDecoder().decode(IssueTaskClaimResult.self, from: data) else { throw HookError.invalidResponse }
        return result
    }

    func checkIssueClaim(claimId: String, generation: String) async throws -> IssueTaskClaimResult {
        try await writeIssueClaim(claimId: claimId, generation: generation, release: false)
    }

    func releaseIssueClaim(claimId: String, generation: String) async throws -> IssueTaskClaimResult {
        try await writeIssueClaim(claimId: claimId, generation: generation, release: true)
    }

    private func request(_ method: String, _ path: String, body: Data? = nil) async throws -> Data {
        guard let secret else { throw HookError.bridgeNotRunning }
        guard let url = URL(string: "http://127.0.0.1:\(hookPort)\(path)") else { throw HookError.invalidRequest }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 5
        req.setValue("Hook \(secret)", forHTTPHeaderField: "Authorization")
        if let body { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200..<300: break
        case 401: throw HookError.unauthorized
        case 409: throw HookError.conflict
        default: throw HookError.http(code)
        }
        guard data.count <= 64 * 1024 else { throw HookError.invalidResponse }
        return data
    }

    // MARK: 参数校验（发请求之前完成）

    static func isHex16(_ s: String) -> Bool {
        s.count == 16 && s.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// 规范正十进制：无符号、无前导零、大于 0。
    static func isCanonicalGeneration(_ g: String) -> Bool {
        guard let n = Int64(g), n > 0 else { return false }
        return String(n) == g
    }

    static func isValidRepo(_ s: String) -> Bool { EngineSettings.validGitHubRepo(s) }

    // MARK: 设备

    func issuePairCode() async throws -> PairCode {
        let r = try JSONDecoder().decode(PairResp.self, from: try await request("POST", "/hooks/pair"))
        return PairCode(code: r.code, expiresT: r.expiresT)
    }

    func devices(all: Bool) async throws -> [Device] {
        var out: [Device] = []
        var after: String?
        for _ in 0..<20 {
            var path = "/hooks/devices?limit=100" + (all ? "&all=1" : "")
            if let after { path += "&after=\(after)" }
            let page = try JSONDecoder().decode(DevicesPage.self, from: try await request("GET", path))
            out.append(contentsOf: page.devices)
            guard let next = page.next else { break }
            after = next
        }
        return out
    }

    /// 设备权限只在本机改（设备自己没有接口能改）；新配对的设备默认只读。
    func setPermission(deviceId: String, _ permission: DevicePermission) async throws {
        guard Self.isHex16(deviceId) else { throw HookError.invalidRequest }
        struct Resp: Decodable { struct D: Decodable { let id: String; let permission: String }; let device: D }
        let body = try JSONEncoder().encode(["permission": permission.rawValue])
        let r = try JSONDecoder().decode(Resp.self, from: try await request("POST", "/hooks/devices/\(deviceId)/permission", body: body))
        guard r.device.id == deviceId, r.device.permission == permission.rawValue else { throw HookError.invalidResponse }
    }

    func remove(deviceId: String) async throws {
        guard Self.isHex16(deviceId) else { throw HookError.invalidRequest }
        struct Removed: Decodable { let removed: String }
        let r = try JSONDecoder().decode(Removed.self, from: try await request("DELETE", "/hooks/devices/\(deviceId)"))
        guard r.removed == deviceId else { throw HookError.invalidResponse }
    }

    /// 设备的「管理 GitHub 来源」能力（M3 §1.2）：回包的 id 与值必须与请求一致。
    func setManageGitHubSources(deviceId: String, enabled: Bool) async throws {
        guard Self.isHex16(deviceId) else { throw HookError.invalidRequest }
        struct Body: Encodable { let enabled: Bool }
        struct Resp: Decodable { struct D: Decodable { let id: String; let manageGitHubSources: Bool }; let device: D }
        let body = try JSONEncoder().encode(Body(enabled: enabled))
        let r = try JSONDecoder().decode(Resp.self, from: try await request("POST", "/hooks/devices/\(deviceId)/github-sources-permission", body: body))
        guard r.device.id == deviceId, r.device.manageGitHubSources == enabled else { throw HookError.invalidResponse }
    }

    // MARK: GitHub 来源（只限本机钩子）

    /// 读取清单与清单代次；discover 为真时附带可发现的仓库。每个 sourceId 与代次都必须规范，否则视为异常回包。
    func sources(discover: Bool) async throws -> SourceList {
        let path = discover ? "/hooks/github/sources?discover=1" : "/hooks/github/sources"
        let list = try JSONDecoder().decode(SourceList.self, from: try await request("GET", path))
        // 从未增删过来源的库，Bridge 回清单代次 "0"；单项代次总是 ≥ 1。
        guard list.sourceGeneration == "0" || Self.isCanonicalGeneration(list.sourceGeneration),
              list.sources.allSatisfy({ Self.isHex16($0.sourceId) && Self.isCanonicalGeneration($0.generation) }) else {
            throw HookError.invalidResponse
        }
        return list
    }

    func addSource(repo: String) async throws -> SourceItem {
        guard Self.isValidRepo(repo) else { throw HookError.invalidRequest }
        struct Resp: Decodable { let source: SourceItem; let sourceGeneration: String }
        let body = try JSONEncoder().encode(["repo": repo])
        let r = try JSONDecoder().decode(Resp.self, from: try await request("POST", "/hooks/github/sources", body: body))
        // Bridge 对已存在的仓库按小写键幂等返回原有写法：比较不分大小写（L1）。
        guard r.source.repo.caseInsensitiveCompare(repo) == .orderedSame, Self.isHex16(r.source.sourceId),
              Self.isCanonicalGeneration(r.source.generation), Self.isCanonicalGeneration(r.sourceGeneration) else {
            throw HookError.invalidResponse
        }
        return r.source
    }

    /// 移除（M3 §1.2）：sourceId 与代次先校验；返回 removed。
    func removeSource(sourceId: String, generation: String) async throws -> Bool {
        guard Self.isHex16(sourceId), Self.isCanonicalGeneration(generation) else { throw HookError.invalidRequest }
        struct Resp: Decodable { let removed: Bool; let sourceGeneration: String }
        let r = try JSONDecoder().decode(Resp.self, from: try await request("DELETE", "/hooks/github/sources/\(sourceId)?generation=\(generation)"))
        guard Self.isCanonicalGeneration(r.sourceGeneration) else { throw HookError.invalidResponse }
        return r.removed
    }
}
