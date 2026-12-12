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

/// 测试探针（按实例，不可观察）：视图层「没有淡入、没有骨架」的证据。
final class ThreadRenderProbe {
    var fadeIns = 0
    var skeletons = 0
}
