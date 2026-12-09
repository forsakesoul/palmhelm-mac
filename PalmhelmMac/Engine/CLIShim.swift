import Foundation

/// #140：`~/.local/bin/ph`（开发版 `phd`）。只做一件事：把 `claude`/`codex`/`run …` 交给内置 Bridge，并带上本 App 的数据目录，
/// 让终端里 `ph claude` 连到这份 App 的 Bridge。纯逻辑，界面见 CLIShimRow。
enum CLIShim {
    enum Status: Equatable { case absent, installed, stale, foreign }
    enum ShimError: Error, Equatable { case badPath, foreign }

    static let releaseBundleId = "com.forsakesoul.palmhelm.mac"

    static func name(bundleId: String) -> String { bundleId == releaseBundleId ? "ph" : "phd" }

    static func installURL(bundleId: String, home: String) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".local/bin").appendingPathComponent(name(bundleId: bundleId))
    }

    private static func marker(_ bundleId: String) -> String { "# palmhelm-mac-cli v1 \(bundleId)" }

    private static func quote(_ s: String) -> String { s.replacingOccurrences(of: "'", with: "'\\''") }

    static func script(binary: String, dataDir: String, bundleId: String) throws -> String {
        for s in [binary, dataDir, bundleId] where s.contains("\n") || s.contains("\r") || s.contains("\0") { throw ShimError.badPath }
        return """
        #!/bin/sh
        \(marker(bundleId))
        case "$1" in
          run) ;;
          claude|codex) set -- run "$@" ;;
          *) echo "usage: \(name(bundleId: bundleId)) claude|codex [args…]" >&2; exit 2 ;;
        esac
        BRIDGE_DATA_DIR='\(quote(dataDir))' exec '\(quote(binary))' "$@"

        """
    }

    static func status(at url: URL, expected: String, bundleId: String) -> Status {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return .absent } // 不跟随符号链接
        guard attrs[.type] as? FileAttributeType == .typeRegular, let data = fm.contents(atPath: url.path), let text = String(data: data, encoding: .utf8) else { return .foreign }
        if text == expected { return .installed }
        let lines = text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
        return lines.count > 1 && lines[1] == Substring(marker(bundleId)) ? .stale : .foreign
    }

    static func install(at url: URL, expected: String, bundleId: String) throws {
        switch status(at: url, expected: expected, bundleId: bundleId) {
        case .installed: return
        case .foreign: throw ShimError.foreign
        case .absent, .stale: break
        }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmp) }
        try Data(expected.utf8).write(to: tmp)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.path)
        guard rename(tmp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func uninstall(at url: URL, expected: String, bundleId: String) throws {
        switch status(at: url, expected: expected, bundleId: bundleId) {
        case .absent: return
        case .foreign: throw ShimError.foreign
        case .installed, .stale: try FileManager.default.removeItem(at: url)
        }
    }
}
