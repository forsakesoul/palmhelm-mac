import XCTest
@testable import PalmhelmMac

/// 旧自研更新的开关迁移到 Sparkle（#189）：只用注入的临时偏好域，不碰真实偏好。
final class AppUpdaterMigrationTests: XCTestCase {
    private var suites: [String] = []

    private func defaults() -> UserDefaults {
        let name = "AppUpdaterMigrationTests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    override func tearDown() {
        for s in suites { UserDefaults().removePersistentDomain(forName: s) }
        suites = []
        super.tearDown()
    }

    private let legacyKey = UpdatePreferenceMigration.legacyAutoKey
    private let checks = UpdatePreferenceMigration.sparkleChecksKey
    private let downloads = UpdatePreferenceMigration.sparkleDownloadsKey

    func testExplicitlyOffLegacySwitchTurnsBothSparkleSwitchesOff() {
        let legacy = defaults(), sparkle = defaults()
        legacy.set(false, forKey: legacyKey)
        UpdatePreferenceMigration.run(legacy: legacy, sparkle: sparkle)
        XCTAssertEqual(sparkle.object(forKey: checks) as? Bool, false)
        XCTAssertEqual(sparkle.object(forKey: downloads) as? Bool, false)
    }

    func testUnsetLegacySwitchWritesNothingToSparkle() {
        let legacy = defaults(), sparkle = defaults()
        UpdatePreferenceMigration.run(legacy: legacy, sparkle: sparkle)
        XCTAssertNil(sparkle.object(forKey: checks))
        XCTAssertNil(sparkle.object(forKey: downloads))
    }

    func testLegacyOnLeavesSparkleDefaultsAlone() {
        let legacy = defaults(), sparkle = defaults()
        legacy.set(true, forKey: legacyKey)
        UpdatePreferenceMigration.run(legacy: legacy, sparkle: sparkle)
        XCTAssertNil(sparkle.object(forKey: checks))
        XCTAssertNil(sparkle.object(forKey: downloads))
    }

    func testExistingSparklePreferenceIsNotOverwritten() {
        let legacy = defaults(), sparkle = defaults()
        legacy.set(false, forKey: legacyKey)
        sparkle.set(true, forKey: checks)
        UpdatePreferenceMigration.run(legacy: legacy, sparkle: sparkle)
        XCTAssertEqual(sparkle.object(forKey: checks) as? Bool, true)
        XCTAssertNil(sparkle.object(forKey: downloads))
    }

    func testLegacyKeysAreRemovedAfterMigration() {
        let legacy = defaults(), sparkle = defaults()
        legacy.set(false, forKey: legacyKey)
        legacy.set(7, forKey: "palmhelm.update.skippedBuild")
        legacy.set(Date(), forKey: "palmhelm.update.lastCheck")
        UpdatePreferenceMigration.run(legacy: legacy, sparkle: sparkle)
        XCTAssertNil(legacy.object(forKey: legacyKey))
        XCTAssertNil(legacy.object(forKey: "palmhelm.update.skippedBuild"))
        XCTAssertNil(legacy.object(forKey: "palmhelm.update.lastCheck"))
    }
}
