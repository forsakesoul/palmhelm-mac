import Foundation
import PalmhelmKit
@testable import PalmhelmMac

/// 测试读取目标栏的方式：与生产同一份 buildRail 投影，不在生产代码里留只给测试用的入口。
extension MacSession {
    var testRail: RailSnapshot { publishRail(buildRail()); return railSnapshot }
    var railSections: [LensSection] { testRail.sections }
    var archivedThreads: [ArchivedThread] { testRail.archived }
    /// 该会话在主列表（含 Q4 原因行）。
    func onMain(_ id: String) -> Bool { placeRail(facts: railFacts(pending: pendingApprovals)).main.contains { $0.key == id } }
}
