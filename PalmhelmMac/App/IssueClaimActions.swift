import Foundation
import PalmhelmKit

// M6 §3.1/§3.3：领取核对与释放的纯规则——路径选择、单飞门禁与票据比对。网络与界面在别处接线。

/// 动作种类：核对或释放（§3）。
enum IssueClaimKind: Equatable {
    case check
    case release
}

/// 一次动作只选定一个路径（§3.1）：经验证的本机 Hook，或远程设备。没有可验证路径时为 nil，不自动另走。
enum IssueClaimRoute: Equatable {
    case localHook
    case device
}

enum IssueClaimRouteRule {
    /// localHookVerified：本机模式、端点与引擎一致且有有效 portFile（M3 的判定）。
    /// remoteControl：当前配对可控、连接有效；paused：设备暂停。远程不因本机 Hook 不可用而降级成别的路径之外的任何写入。
    static func choose(localHookVerified: Bool, remoteControl: Bool, paused: Bool) -> IssueClaimRoute? {
        if localHookVerified { return .localHook }
        if remoteControl && !paused { return .device }
        return nil
    }
}

/// 冻结的动作票据：发出前必须与当前状态完全一致，否则放弃（§3.3）。
/// 包含动作种类、来源代次与权限快照：确认框开着时代次变、降权或撤源都会让票据失效（D1）。
struct IssueClaimTicket: Equatable {
    let kind: IssueClaimKind
    let claimId: String
    let generation: String
    let sourceId: String
    let number: Int
    let sourceGeneration: String?
    let route: IssueClaimRoute
    let epoch: Int
    let bridgeId: String
    let deviceId: String
    let canManage: Bool
    let canControl: Bool
    let paused: Bool
    /// 账号证据（Options.viewerKey）：账号切换即与冻结值不符，零请求（M6 D1 / O1-139）。
    let viewerKey: String?
    /// 来源代次（A1 #1）：本端撤源或重加都会推进；已应用的代次必须等于当前代次。
    let sourcesRevision: Int
    let appliedSourcesRevision: Int?
    /// 权限代次：同一 epoch 内 可控 → 只读 → 可控 也会让旧票据失效。
    let controlRevocations: Int
    /// 选定路径的端点身份：本机 Hook 绑定主机、端口与证书指纹；设备路径为会话端点。
    let endpoint: String
}

/// 同一 Session 的领取动作单飞（§3.3）：同一时间只允许一个核对或释放在途，跨窗口共用（D2：挂在 MacSession 上）。
@MainActor
@Observable
final class IssueClaimFlight {
    private(set) var inFlight: IssueClaimTicket?

    /// 占用单飞：已有在途动作，或票据与当前状态不符时返回 false，不发请求。
    func begin(_ ticket: IssueClaimTicket, current: IssueClaimTicket) -> Bool {
        guard inFlight == nil, ticket == current else { return false }
        inFlight = ticket
        return true
    }

    /// 结束在途动作；只释放与 ticket 一致的占用，避免迟到的结束清掉新动作。
    func end(_ ticket: IssueClaimTicket) {
        if inFlight == ticket { inFlight = nil }
    }
}

/// 领取动作的执行（A1 #1 / 1c）：在 Task 内、POST 之前复核一次；通过之后才获取该路径的客户端。任何一步不满足都零调用。
@MainActor
enum IssueClaimExecution {
    static func run(_ kind: IssueClaimKind, frozen: IssueClaimTicket, flight: IssueClaimFlight,
                    live: () -> (IssueClaimTicket, IssueTaskClaim)?,
                    hook: () -> (any HookAdmin)?, transport: () -> IssueTaskTransport?) async -> Result<IssueTaskClaimResult, Error>? {
        // 两种动作都必须带点击时冻结的票据（A1-203 2）；Task 内按当前证据重建后与之比较。
        guard let (now, claim) = live() else { return nil }
        guard flight.begin(frozen, current: now) else { return nil } // 冻结票据与当前证据不一致，或已有在途动作
        defer { flight.end(frozen) }
        // 复核刚刚通过，这里才取客户端；与上面的检查之间没有 await。
        switch now.route {
        case .localHook:
            guard let h = hook() else { return nil }
            return await perform(kind, claim: claim) {
                try await h.checkIssueClaim(claimId: claim.claimId, generation: claim.generation)
            } release: {
                try await h.releaseIssueClaim(claimId: claim.claimId, generation: claim.generation)
            }
        case .device:
            guard let t = transport() else { return nil }
            return await perform(kind, claim: claim) {
                try await t.issueTaskClaimCheck(claimId: claim.claimId, generation: claim.generation)
            } release: {
                try await t.issueTaskClaimRelease(claimId: claim.claimId, generation: claim.generation)
            }
        }
    }

    private static func perform(_ kind: IssueClaimKind, claim: IssueTaskClaim,
                                check: () async throws -> IssueTaskClaimResult,
                                release: () async throws -> IssueTaskClaimResult) async -> Result<IssueTaskClaimResult, Error> {
        do { return .success(try await (kind == .check ? check() : release())) }
        catch { return .failure(error) }
    }
}
