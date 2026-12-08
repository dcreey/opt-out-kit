import XCTest
import OptOutKitCore
@testable import AssistedRunLogic

/// Opening the app with a VPN on warns the person once that it, or its ad and tracker blocking, can stop broker pages from opening (a VPN's DNS blocking
/// made Clearview's OneTrust form fail to load, 2026-12-08). Once per opening, not on every return from Control Center, and never after "Don't warn me again".
@MainActor
final class VPNWarningTests: XCTestCase {
    private func model(_ phone: HeadlessPlatform, defaults: UserDefaults = UserDefaults(suiteName: "ook.test.\(UUID())")!) -> AppModel {
        AppModel(store: HouseholdStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("ook-\(UUID()).sealed"), keys: FixedKey()),
                 defaults: defaults, platform: phone)
    }

    func testOpeningTheAppWithAVPNOnWarnsOnceAndWithoutOneDoesNot() {
        let phone = HeadlessPlatform()
        let m = model(phone)
        m.appDidBecomeActive()
        XCTAssertFalse(m.vpnWarning, "no VPN, no warning")

        phone.vpnIsOn = true
        m.appDidBecomeActive()
        XCTAssertFalse(m.vpnWarning, "back from Control Center (never in the background) is not opening the app")

        m.appDidEnterBackground(); m.appDidBecomeActive()
        XCTAssertTrue(m.vpnWarning, "opened again with the VPN on")
        m.vpnWarning = false
        m.appDidBecomeActive()
        XCTAssertFalse(m.vpnWarning, "not again while the app stays open")
    }

    func testTheFirstOpeningWarnsWhenAVPNIsOn() {
        let phone = HeadlessPlatform(); phone.vpnIsOn = true
        let m = model(phone)
        m.appDidBecomeActive()
        XCTAssertTrue(m.vpnWarning)
    }

    func testDontWarnMeAgainIsKept() {
        let phone = HeadlessPlatform(); phone.vpnIsOn = true
        let defaults = UserDefaults(suiteName: "ook.test.\(UUID())")!
        let m = model(phone, defaults: defaults)
        m.appDidBecomeActive()
        m.turnOffVPNWarning()
        XCTAssertFalse(m.vpnWarning)
        m.appDidEnterBackground(); m.appDidBecomeActive()
        XCTAssertFalse(m.vpnWarning, "turned off")
        let later = model(phone, defaults: defaults)
        later.appDidBecomeActive()
        XCTAssertFalse(later.vpnWarning, "and stays off the next time the app starts")
    }
}
