import CoreGraphics
import Foundation

/// #287：用户往上滚到顶时自动加载更早的记录。只看滚动事实，不看“标记出现了没有”：
/// 打开对话、短列表、内容增长与新消息到达都会让标记出现或让几何变化，那些不是用户的操作，不能请求（O1-341 / O1-344）。
enum TopAutoLoadRules {
    /// 距内容顶的距离（pt）：顶部标记约 52pt 高，再留一点余量，滚进这个范围就算“到顶”。
    static let topThreshold: CGFloat = 60
    /// 一次加载（含随后的 scrollTo）之后忽略几何变化的时间（秒）。
    static let quietAfterLoad: TimeInterval = 1

    static func shouldLoad(oldOffsetY: CGFloat, newOffsetY: CGFloat, layoutChanged: Bool, quiet: Bool, showsLoadButton: Bool, loadingOlder: Bool) -> Bool {
        // quiet：加载后的 scrollTo 是程序滚动，可能比之前的偏移更小，不能因此连环加载。
        !layoutChanged && quiet && newOffsetY < oldOffsetY && newOffsetY <= topThreshold && showsLoadButton && !loadingOlder
    }
}
