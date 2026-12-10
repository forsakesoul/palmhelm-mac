import AppKit
import Observation
import Sparkle

// 开发构建与测试宿主不创建 controller：不联网，也不读写 Sparkle 偏好。

@MainActor @Observable
final class AppUpdater {
    // 镜像只在 KVO 通知后从 Sparkle 读取当前值再写入：回调里带的是旧值时会回填窗口。
    private(set) var canCheckForUpdates = false
    private(set) var automaticallyChecksForUpdates = false
    private(set) var automaticallyDownloadsUpdates = false

    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    /// Sparkle 对用户界面委托是弱引用：由本对象强持有（#330）。
    @ObservationIgnored private let releaseNotesFilter = ReleaseNotesFilter()
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    var isAvailable: Bool { controller != nil }

    init(enabled: Bool) {
        guard enabled else { controller = nil; return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: releaseNotesFilter)
        self.controller = controller
        let updater = controller.updater
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.initial]) { [weak self] _, _ in
                Task { @MainActor in self?.syncFromSparkle() }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.initial]) { [weak self] _, _ in
                Task { @MainActor in self?.syncFromSparkle() }
            },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.initial]) { [weak self] _, _ in
                Task { @MainActor in self?.syncFromSparkle() }
            },
        ]
    }

    private func syncFromSparkle() {
        guard let updater = controller?.updater else { return }
        if canCheckForUpdates != updater.canCheckForUpdates { canCheckForUpdates = updater.canCheckForUpdates }
        if automaticallyChecksForUpdates != updater.automaticallyChecksForUpdates { automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates }
        if automaticallyDownloadsUpdates != updater.automaticallyDownloadsUpdates { automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates }
    }

    /// 生产装配：先迁移旧偏好，再启动 Sparkle（Sparkle 在启动时读取偏好）。
    static func production() -> AppUpdater {
        let enabled = RuntimeEnvironment.isDistribution
        if enabled { UpdatePreferenceMigration.run(legacy: AppDefaults.standard, sparkle: .standard) }
        return AppUpdater(enabled: enabled)
    }

    func checkForUpdates() { controller?.checkForUpdates(nil) }
    func setAutomaticallyChecks(_ on: Bool) { controller?.updater.automaticallyChecksForUpdates = on }
    func setAutomaticallyDownloads(_ on: Bool) { controller?.updater.automaticallyDownloadsUpdates = on }
}

/// 旧自研更新（#115）的偏好迁移（CONTRIBUTING：格式变化须兼容已有安装）。只执行一次：迁移后删除旧键。
enum UpdatePreferenceMigration {
    static let legacyAutoKey = "palmhelm.update.auto"
    static let legacyObsoleteKeys = ["palmhelm.update.skippedBuild", "palmhelm.update.lastCheck"]
    static let sparkleChecksKey = "SUEnableAutomaticChecks"
    static let sparkleDownloadsKey = "SUAutomaticallyUpdate"

    static func run(legacy: UserDefaults, sparkle: UserDefaults) {
        // 旧开关显式关闭，且 Sparkle 还没有自己的显式偏好：两项都关。旧值为开或未设置时沿用 Info.plist 默认。
        if legacy.object(forKey: legacyAutoKey) as? Bool == false, sparkle.object(forKey: sparkleChecksKey) == nil {
            sparkle.set(false, forKey: sparkleChecksKey)
            sparkle.set(false, forKey: sparkleDownloadsKey)
        }
        // 跳过记录与上次检查时间属于旧机制，切换后直接丢弃（已裁决，不迁移）。
        for key in [legacyAutoKey] + legacyObsoleteKeys { legacy.removeObject(forKey: key) }
    }
}
