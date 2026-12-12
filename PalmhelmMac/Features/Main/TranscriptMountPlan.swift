import Foundation
import PalmhelmKit

/// 会话记录分帧挂载（#202 M3）：点击当帧 0 行，之后每帧向上补 step 行，补完后才视为挂载完成。
/// 计划属于某个线程：换线程的首帧不沿用上一个线程的进度。
struct TranscriptMountPlan: Equatable {
    static let step = 10
    private(set) var threadId: String?
    private(set) var mounted = 0
    private(set) var done = false

    mutating func begin(_ id: String) { threadId = id; mounted = 0; done = false }
    mutating func reset() { threadId = nil; mounted = 0; done = false }

    /// 补一帧；返回是否已补完（补完后行集合随数据增长，不再截断）。
    @discardableResult
    mutating func advance(total: Int) -> Bool {
        mounted = min(total, mounted + Self.step)
        done = mounted >= total
        return done
    }

    func rows<T>(_ all: [T], for id: String) -> [T] {
        guard threadId == id else { return [] }
        return done ? all : Array(all.suffix(mounted))
    }

    func isDone(for id: String) -> Bool { threadId == id && done }
}

/// 确认时已在界面上的条目：全部 id，加最后一条（上翻加载的更早页排在它之前，不淡入）。
struct TranscriptFadeBaseline: Equatable {
    var ids: Set<String>
    var lastId: String?
    init(items: [TranscriptItem]) { ids = Set(items.map(\.id)); lastId = items.last?.id }
}

/// 测试探针（按实例，不可观察）：视图层「没有淡入、没有骨架」的证据。
final class ThreadRenderProbe {
    var fadeIns = 0
    var skeletons = 0
}

/// 淡入判定：只有确认之后、排在已知末行之后的新行淡入。基线由会话在确认的同一次修改里记下（含缓存与首个应答带来的全部行）；
/// 没有基线（尚未确认过）时不淡入，挂载首帧也不整列淡入（#199、#202）；上翻加载的更早页在末行之前，不淡入。
enum TranscriptFade {
    static func index(_ ids: [String]) -> [String: Int] { Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a }) }

    /// order 是 index(ids) 的结果，整列渲染一次计算，逐行 O(1)。
    static func enabled(settled: Bool, baseline: TranscriptFadeBaseline?, order: [String: Int], itemId: String) -> Bool {
        guard settled, let baseline, !baseline.ids.contains(itemId) else { return false }
        guard let last = baseline.lastId else { return true } // 基线是空线程：之后追加的行都是新行
        guard let li = order[last], let ii = order[itemId] else { return false }
        return ii > li
    }
}
