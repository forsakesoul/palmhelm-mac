import XCTest
@testable import PalmhelmMac

// #160 M3 §6/§8：设备「管理 GitHub 来源」开关的能力矩阵（纯函数，不起界面）。

final class ManageSourcesToggleTests: XCTestCase {
    private let me = "aaaaaaaaaaaaaaaa"
    private let other = "0123456789abcdef"

    private func device(permission: String? = "control", paused: Bool = false, revoked: Bool = false,
                        manage: Bool? = false, id: String = "0123456789abcdef") -> HookClient.Device {
        HookClient.Device(id: id, name: "iPhone", pairedT: 1, lastSeenT: nil, paused: paused, revoked: revoked,
                          permission: permission, manageGitHubSources: manage)
    }

    func testMatrix() {
        // 可控且未暂停、未授予 → 可开
        var s = ManageSourcesToggle.state(device(), selfDeviceId: me)
        XCTAssertEqual(s, ManageSourcesToggle.State(visible: true, enabled: true, isOn: false))

        // 只读 → 显示、不可开
        s = ManageSourcesToggle.state(device(permission: "readonly"), selfDeviceId: me)
        XCTAssertEqual(s, ManageSourcesToggle.State(visible: true, enabled: false, isOn: false))

        // 暂停且未授予 → 不可开
        s = ManageSourcesToggle.state(device(paused: true), selfDeviceId: me)
        XCTAssertEqual(s, ManageSourcesToggle.State(visible: true, enabled: false, isOn: false))

        // 暂停但已授予 → 可关（撤销不受暂停限制）
        s = ManageSourcesToggle.state(device(paused: true, manage: true), selfDeviceId: me)
        XCTAssertEqual(s, ManageSourcesToggle.State(visible: true, enabled: true, isOn: true))

        // 已授予且正常 → 开着，可关
        s = ManageSourcesToggle.state(device(manage: true), selfDeviceId: me)
        XCTAssertEqual(s, ManageSourcesToggle.State(visible: true, enabled: true, isOn: true))

        // 已撤销 → 隐藏
        s = ManageSourcesToggle.state(device(revoked: true), selfDeviceId: me)
        XCTAssertFalse(s.visible)

        // 本机自身 → 隐藏
        s = ManageSourcesToggle.state(device(id: me), selfDeviceId: me)
        XCTAssertFalse(s.visible)

        // 旧 Bridge 缺字段 → 隐藏
        s = ManageSourcesToggle.state(device(manage: nil), selfDeviceId: me)
        XCTAssertFalse(s.visible)
    }

    func testPermissionMissingIsNotGrantable() {
        let s = ManageSourcesToggle.state(device(permission: nil), selfDeviceId: me)
        XCTAssertTrue(s.visible)
        XCTAssertFalse(s.enabled, "没有权限字段时不可授予")
    }
}
