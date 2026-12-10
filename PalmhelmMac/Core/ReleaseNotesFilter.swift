import AppKit
import Sparkle

/// 更新说明跨版本累计后（#330），只显示用户还没看过的部分：在 Sparkle 已渲染的文本上，截到「第一个构建号 ≤ 已安装构建号」的那节标题之前。
/// 任何一步对不上（找不到标题、构建号非数字、定位失败、截后为空）都不动原文。Sparkle 对委托是弱引用，持有者须强引用本对象。
final class ReleaseNotesFilter: NSObject, SPUStandardUserDriverDelegate {
    /// 说明（markdown）里第一个构建号 ≤ installedBuild 的 `## … (N)…` 标题，返回去掉 `## ` 的标题文字。
    static func firstSeenHeading(in description: String, installedBuild: String) -> String? {
        guard let installed = Int(installedBuild) else { return nil }
        for line in description.split(whereSeparator: \.isNewline) where line.hasPrefix("## ") {
            let title = line.dropFirst(3)
            guard let open = title.firstIndex(of: "("), let close = title[open...].firstIndex(of: ")"),
                  let build = Int(title[title.index(after: open)..<close]) else { continue }
            if build <= installed { return title.trimmingCharacters(in: .whitespaces) }
        }
        return nil
    }

    /// 在已渲染文本里的截断位置（UTF-16 偏移，已去掉尾部空白）；不适用或截后为空返回 nil。
    static func cutLocation(rendered: String, description: String, installedBuild: String) -> Int? {
        guard let heading = firstSeenHeading(in: description, installedBuild: installedBuild) else { return nil }
        let ns = rendered as NSString
        let hit = ns.range(of: heading)
        guard hit.location != NSNotFound else { return nil }
        var end = hit.location
        while end > 0, let scalar = Unicode.Scalar(ns.character(at: end - 1)), CharacterSet.whitespacesAndNewlines.contains(scalar) { end -= 1 }
        return end > 0 ? end : nil
    }

    func standardUserDriverWillShowReleaseNotesText(_ releaseNotesAttributedString: NSAttributedString, forUpdate update: SUAppcastItem, withBundleDisplayVersion bundleDisplayVersion: String, bundleVersion: String) -> NSAttributedString? {
        let rendered = releaseNotesAttributedString.string
        let cut = Self.cutLocation(rendered: rendered, description: update.itemDescription ?? "", installedBuild: bundleVersion)
        #if DEBUG
        print("ReleaseNotesFilter: installed=\(bundleVersion) heading=\(Self.firstSeenHeading(in: update.itemDescription ?? "", installedBuild: bundleVersion) ?? "nil") cut=\(cut.map(String.init) ?? "nil")")
        #endif
        guard let cut else { return nil }
        return releaseNotesAttributedString.attributedSubstring(from: NSRange(location: 0, length: cut))
    }
}
