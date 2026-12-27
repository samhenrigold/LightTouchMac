import Foundation
import Testing

@testable import FirmwareKit

struct A6Setup9Tests {
    @Test(arguments: [6, 7, 8, 9, 10]) func explicitLocationChoiceCoversBothNativeDomains(major: Int) {
        let enabled = SystemEdits.finishedSetup(
            major: major, language: "en", locale: "en_US", locationServicesEnabled: true)
        let legacy = SystemEdits.finishedSetup(major: major, language: "en", locale: "en_US")
        let key =
            major >= 8
            ? "LocationServicesEnabledIn8.0" : major == 7 ? "LocationServicesEnabledIn7.0" : "LocationServicesEnabled"
        for path in [SystemEdits.locationd, SystemEdits.locationdLocal] {
            #expect(enabled.first { $0.path == path }?.keys[key] as? Int == 1)
            #expect(legacy.first { $0.path == path }?.keys[key] as? Int == 0)
        }
    }
    /// 7.0.3 brought iCloud Keychain and its Setup version; marked with 7.0's it opens "Update Completed".
    @Test(arguments: [("7.0", 4), ("7.0.2", 4), ("7.0.3", 5), ("7.0.6", 5), ("7.1.2", 5)])
    func marksSetupAtTheVersionItAsksFor(version: String, setup: Int) throws {
        let seeds = SystemEdits.finishedSetup(
            major: 7, language: "en", locale: "en_US", productVersion: version, a6: true)
        let buddy = try #require(seeds.first { $0.path == SystemEdits.purpleBuddy }?.keys)
        #expect(buddy["SetupVersion"] as? Int == setup)
        #expect(buddy["AppleIDPB\(setup)Presented"] as? Bool == true)
    }
    @Test func seedsNativeSetupCompletionPredicates() throws {
        let seeds = SystemEdits.finishedSetup(major: 9, language: "en", locale: "en_US", productVersion: "9.0")
        let buddy = try #require(seeds.first { $0.path == SystemEdits.purpleBuddy }?.keys)
        #expect(buddy["SetupVersion"] as? Int == 9)
        for key in [
            "AppleIDPB9Presented", "Passcode4Presented", "PBDiagnostics2Presented", "AssistantPresented", "SetupDone",
            "SetupFinishedAllSteps"
        ] {
            #expect(buddy[key] as? Bool == true)
        }
        #expect(buddy["AppleIDPB5Presented"] == nil)
        let local = try #require(seeds.first { $0.path == SystemEdits.purpleBuddyLocal }?.keys)
        #expect(local["LocationServices5Presented"] as? Bool == true)
        for key in [
            "ShouldRunKeychainSyncMiniBuddy", "ShouldRunMesaMiniBuddy", "ShouldRunPaymentMiniBuddy",
            "ShouldRunDiagnosticsMiniBuddy", "ShouldRunHSA2MiniBuddy"
        ] {
            #expect(local[key] as? Bool == false)
        }
        // 9.3.5's Setup already asks for iOS 10's version: with 9 it says Hello again
        let later = SystemEdits.finishedSetup(major: 9, language: "en", locale: "en_US", productVersion: "9.3.5")
        #expect(later.first { $0.path == SystemEdits.purpleBuddy }?.keys["SetupVersion"] as? Int == 10)
    }

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["FK_ACTIVATION_N42_13A344"] != nil,
            "Set FK_ACTIVATION_N42_13A344 to original mobactivationd"))
    func admitsOnlyMatchingOriginalActivationComponent() throws {
        let path = try #require(ProcessInfo.processInfo.environment["FK_ACTIVATION_N42_13A344"])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        let path9 = Activation.activationDaemons[1]
        let plan = try #require(Activation.nativeGestaltPlan(component: bytes, path: path9))
        #expect(plan.inputSHA256 == plan.outputSHA256)
        #expect(plan.nativeCacheRequired == true)
        #expect(plan.gestaltOverrides?.count == 1)
        #expect(plan.component == path9)
    }
}
