import XCTest
@testable import ForceHiDPI

final class PreferencesTests: XCTestCase {
    private let screens = ["0x1:0x2:0x3", "0x1:0x2:0x4", "0x1:0x5:0x6"]
    private var prior: [String: [String: Any]] = [:]
    private var local: [String: Any] = [:]
    private lazy var prefs = Preferences(readDomain: { [unowned self] name, host, keys in
        let values = CFEqual(host, kCFPreferencesCurrentHost) ? self.local : self.prior[name] ?? [:]
        return values.filter { keys.contains($0.key) }
    }, writeDomain: { [unowned self] name, host, values in
        XCTAssertEqual(name, "com.amar.forcehidpi-multi")
        XCTAssertTrue(CFEqual(host, kCFPreferencesCurrentHost))
        self.local.merge(values) { _, new in new }
        return true
    })

    private func seed(_ values: [String: Any], in name: String) {
        prior[name, default: [:]].merge(values) { _, new in new }
    }

    func testAccessOfferIsLocalAndDoesNotSuppressMigration() {
        seed(["displaySelection": screens, "offeredWindowAccess": true], in: prefs.domain)
        XCTAssertTrue(prefs.claimWindowAccessOffer())
        XCTAssertEqual(prefs.load()["displaySelection"] as? [String], screens)
        XCTAssertFalse(prefs.claimWindowAccessOffer())
    }

    func testShortcutRequiresKnownBrightnessOnSamePanel() {
        let panel = DisplaySelector(screens[0])!
        XCTAssertNil(BrightnessSetting().stepped(for: panel, by: -0.2))
        let setting = BrightnessSetting(panel: panel, level: 0.3)
        XCTAssertNil(setting.stepped(for: DisplaySelector(screens[1])!, by: -0.2))
        XCTAssertEqual(setting.stepped(for: panel, by: -0.2)!, 0.1, accuracy: 0.001)
        XCTAssertEqual(setting.stepped(for: panel, by: -0.5), 0)
        XCTAssertEqual(setting.stepped(for: panel, by: 0.9), 1)
        XCTAssertNil(BrightnessSetting(panel: panel, level: 1).stepped(for: panel, by: 0.2))
    }

    func testBrightnessRequiresAnExplicitPanelMatch() {
        let first = DisplaySelector(screens[0])!
        let second = DisplaySelector(screens[1])!
        XCTAssertNil(BrightnessSetting().restored(for: first))
        let choice = BrightnessSetting(panel: first, level: 0.5)
        XCTAssertEqual(choice.restored(for: first), 0.5)
        XCTAssertNil(choice.restored(for: second))
        let ambiguous = DisplaySelector(vendorID: 1, productID: 2)
        XCTAssertNil(BrightnessSetting(panel: ambiguous).restored(for: ambiguous))
        XCTAssertTrue(prefs.save(["brightnessPanel": first.description, "brightness": 0.5]))
        XCTAssertEqual(prefs.load()["brightnessPanel"] as? String, first.description)
    }

    func testExplicitMacOSOnlySurvivesRelaunchAndCanBeCleared() {
        XCTAssertTrue(prefs.save(["displaySelection": [String]()]))
        XCTAssertNil(prefs.load()["allDisplaysManagedByOS"])
        XCTAssertTrue(prefs.save(["allDisplaysManagedByOS": true]))
        let manager = DisplayManager(selectors: [])
        manager.allDisplaysManagedByOS = prefs.load()["allDisplaysManagedByOS"] as? Bool == true
        XCTAssertNil(manager.findTargets())
        XCTAssertNil(manager.findTargets(includeChanges: true))
        XCTAssertTrue(prefs.save(["displaySelection": screens, "allDisplaysManagedByOS": false]))
        XCTAssertEqual(prefs.load()["allDisplaysManagedByOS"] as? Bool, false)
    }

    func testMigrationPrefersMultiAndPreservesOriginalDomains() {
        seed(["displaySelection": ["original"]], in: prefs.legacyDomain)
        seed(["displaySelection": Array(screens.prefix(2)), "unrelated": 7], in: prefs.domain)
        let initial = prefs.load()
        XCTAssertEqual(initial["displaySelection"] as? [String], Array(screens.prefix(2)))
        XCTAssertNil(initial["unrelated"])
        XCTAssertTrue(prefs.save(["displaySelection": screens, "preferNative": true]))
        seed(["unrelated": 8], in: prefs.domain)
        XCTAssertEqual(prefs.load()["displaySelection"] as? [String], screens)
        for (domain, expected) in [(prefs.legacyDomain, ["original"]), (prefs.domain, Array(screens.prefix(2)))] {
            XCTAssertEqual(prior[domain]?["displaySelection"] as? [String], expected)
        }
    }

    func testImportsLegacyOnceEvenWithFrameworkKeys() {
        seed(["unrelated": true], in: prefs.domain)
        seed(["displaySelection": screens], in: prefs.legacyDomain)
        XCTAssertEqual(prefs.load()["displaySelection"] as? [String], screens)
        XCTAssertTrue(prefs.save(["displaySelection": [String]()]))
        seed(["displaySelection": ["changed"]], in: prefs.legacyDomain)
        XCTAssertEqual(prefs.load()["displaySelection"] as? [String], [])
    }

    func testReadAfterFrameworkUpdate() {
        let values: [String: Any] = ["displaySelection": screens, "tryNativeByDisplay": [screens[1]: false, screens[2]: true], "brightness": 0.65,
                                     "displayTuning": [screens[0]: ["scale": 2.0, "compositeSDR": false]],
                                     "triggerApps": [["name": "Test", "enabled": true]]]
        XCTAssertTrue(prefs.save(values))
        seed(["unrelated": true], in: prefs.domain)
        XCTAssertEqual(prefs.load() as NSDictionary, values as NSDictionary)
    }

    func testMigrationIncludesEverySupportedSetting() {
        let values: [String: Any] = [
            "preferNative": false, "displaySelection": screens, "preserveWindowPositions": true,
            "displayTuning": [screens[1]: ["scale": 2.5]], "hdrMode": true, "scaleFactor": 2.0,
            "refreshRate": 60, "brightness": 0.6, "autoManageWithExternal": false, "perfLogging": false,
            "triggerApps": [["name": "Test"]], "pauseForGames": false, "offeredDefaults": ["test"],
            "brightnessUp": ["keyCode": 116, "modifiers": 4352],
            "brightnessDown": ["keyCode": 121, "modifiers": 4352]
        ]
        seed(values, in: prefs.domain)
        XCTAssertEqual(prefs.load() as NSDictionary, values as NSDictionary)
        XCTAssertEqual(local as NSDictionary, values as NSDictionary)
        XCTAssertEqual(prior[prefs.domain] as NSDictionary?, values as NSDictionary)
    }

    func testRememberedNameIsLocalAndSeparateFromAliases() throws {
        let old = try XCTUnwrap(DisplaySelector(screens[0]))
        let other = try XCTUnwrap(DisplaySelector(screens[1]))
        var names = DisplayNames()
        names.remember("LG UltraFine", for: old)
        names.remember("Display 0x1:0x2", for: old)
        XCTAssertTrue(prefs.saveMonitorNames(names))
        let loaded = prefs.monitorNames()
        var aliases = DisplayNames()
        XCTAssertEqual(loaded.offlineLabel(old, aliases: aliases), "LG UltraFine")
        XCTAssertEqual(loaded.offlineLabel(other, aliases: aliases), "Saved display")
        aliases[old] = "Office"
        XCTAssertEqual(loaded.offlineLabel(old, aliases: aliases), "Office")
        seed(["displaySelection": screens], in: prefs.domain)
        XCTAssertEqual(prefs.load()["displaySelection"] as? [String], screens)
    }

    func testNamesFollowPhysicalPanelsAcrossReconnectAndRelaunch() {
        func panel(_ id: UInt32, _ serial: UInt32) -> DisplayTarget {
            DisplayTarget(displayID: id, panelSize: .uhd4K, vendorID: 1,
                          productID: 2, refreshRate: 60, unit: .serial(serial))
        }
        var names = DisplayNames()
        names[panel(5, 403649).selector] = "  LG 4K Main "
        names[panel(2, 362270).selector] = "LG 4K Right"
        XCTAssertTrue(prefs.save(["displayNames": names.values]))
        let loaded = DisplayNames(prefs.load()["displayNames"] as? [String: String] ?? [:])
        XCTAssertEqual(loaded.label(for: panel(2, 403649)), "LG 4K Main")
        XCTAssertEqual(loaded.virtualName(for: panel(5, 362270)), "LG 4K Right")
        XCTAssertNil(loaded[panel(5, 777).selector])
    }

    func testDisplayNamesClearAndIgnoreAmbiguousModels() {
        let selector = DisplaySelector(vendorID: 1, productID: 2, unit: .uuid(UUID()))
        var names = DisplayNames(["invalid": "Unknown", "0x1:0x2": "Any LG"])
        XCTAssertTrue(names.values.isEmpty)
        names[selector] = "Left\nLG"
        XCTAssertEqual(DisplayNames(names.values)[selector], "Left LG")
        names[selector] = "   "
        XCTAssertTrue(names.values.isEmpty)
    }

    func testFirstDisplaySetupIsLocalAndSurvivesSettingsMigration() {
        seed(["initialDisplaySetup": "accepted", "userApprovedHardware": true,
              "displaySelection": screens, "preferNative": true],
             in: prefs.domain)
        XCTAssertEqual(prefs.displaySetup(), .pending)
        XCTAssertTrue(prefs.saveDisplaySetup(.pending))
        XCTAssertEqual(local["userApprovedHardware"] as? Bool, false)
        XCTAssertEqual(prefs.load()["displaySelection"] as? [String], screens)
        XCTAssertEqual(prefs.displaySetup(), .pending)
        XCTAssertTrue(prefs.saveDisplaySetup(.reverted))
        XCTAssertEqual(local["userApprovedHardware"] as? Bool, false)
        XCTAssertTrue(prefs.save(["displaySelection": screens, "preferNative": true]))
        XCTAssertEqual(prefs.displaySetup(), .reverted)
        XCTAssertTrue(prefs.saveDisplaySetup(.accepted))
        XCTAssertEqual(local["userApprovedHardware"] as? Bool, true)
        XCTAssertFalse(prefs.displaySetup().needsConfirmation)
        XCTAssertEqual(prefs.displaySetup(), .accepted)
    }

    func testExistingLocalSettingsNeverImplyApproval() {
        for selection in [[String](), screens] {
            for preferNative in [true, false] {
                local = ["displaySelection": selection, "preferNative": preferNative]
                XCTAssertEqual(prefs.displaySetup(), .pending)
                XCTAssertTrue(prefs.displaySetup().needsConfirmation)
                XCTAssertTrue(prefs.saveDisplaySetup(.pending))
                XCTAssertEqual(prefs.load()["displaySelection"] as? [String], selection)
                XCTAssertEqual(prefs.load()["preferNative"] as? Bool, preferNative)
                XCTAssertEqual(local["userApprovedHardware"] as? Bool, false)
            }
        }
        local["initialDisplaySetup"] = "invalid"
        XCTAssertEqual(prefs.displaySetup(), .pending)
    }

    func testSavedSettingsChangesDoNotResetExplicitApproval() {
        XCTAssertTrue(prefs.saveDisplaySetup(.accepted))
        XCTAssertTrue(prefs.save(["displaySelection": screens, "preferNative": true]))
        XCTAssertEqual(prefs.displaySetup(), .accepted)
        XCTAssertFalse(prefs.displaySetup().needsConfirmation)
    }

    func testApprovalCannotBeImportedOrSetByOrdinaryPreferenceWrites() {
        seed(["initialDisplaySetup": "accepted", "userApprovedHardware": true,
              "brightness": 0.5], in: prefs.legacyDomain)
        XCTAssertEqual(prefs.load()["brightness"] as? Double, 0.5)
        XCTAssertNil(local["userApprovedHardware"])
        XCTAssertFalse(prefs.save(["userApprovedHardware": true]))
        XCTAssertTrue(prefs.displaySetup().needsConfirmation)
    }

    func testIncompleteApprovalDoesNotBypassConfirmation() {
        local = ["initialDisplaySetup": "accepted", "userApprovedHardware": false]
        XCTAssertTrue(prefs.displaySetup().needsConfirmation)
        local = ["userApprovedHardware": true]
        XCTAssertTrue(prefs.displaySetup().needsConfirmation)
        local["initialDisplaySetup"] = "reverted"
        XCTAssertEqual(prefs.displaySetup(), .reverted)
        XCTAssertTrue(prefs.displaySetup().needsConfirmation)
    }

    func testDisplaySetupCannotClaimAnUnverifiedSave() {
        prefs.writeDomain = { _, _, _ in true }
        XCTAssertFalse(prefs.saveDisplaySetup(.accepted))
        XCTAssertEqual(prefs.displaySetup(), .pending)
    }

    func testDetectsFailedWriteAndStaleReadback() {
        prefs.writeDomain = { _, _, _ in false }
        XCTAssertFalse(prefs.save(["displaySelection": screens]))
        prefs.writeDomain = { _, _, _ in true }
        XCTAssertFalse(prefs.save(["displaySelection": screens]))
    }

    func testRejectsInvalidSettingsWithoutLosingSelection() {
        XCTAssertTrue(prefs.save(["displaySelection": screens]))
        XCTAssertFalse(prefs.save(["displaySelection": NSNull()]))
        XCTAssertFalse(prefs.save(["unrelated": 10]))
        XCTAssertEqual(prefs.load()["displaySelection"] as? [String], screens)
    }
}
