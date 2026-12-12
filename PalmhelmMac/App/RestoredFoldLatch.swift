import Foundation

/// 恢复期（无实时 state）以折叠预览呈现过的行，连上后继续折叠，直到用户展开或出现新的一条，
/// 与实时口径一致（已按预览呈现的行不因 working 翻转而重排）。
final class RestoredFoldLatch {
    private var ids: Set<String> = []

    func reset() { ids = [] }

    /// 返回这一行是否按“正在写、不折叠”处理。恢复期 working 恒为 false，因而按折叠呈现并记入。
    func streaming(id: String, isLast: Bool, working: Bool, hasState: Bool, foldable: Bool, expanded: Bool) -> Bool {
        if !hasState {
            if foldable, !expanded { ids.insert(id) }
            return false
        }
        return isLast && working && !ids.contains(id)
    }
}
