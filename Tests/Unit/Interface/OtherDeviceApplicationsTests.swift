import AppKit
import Testing
@testable import App

@MainActor struct OtherDeviceApplicationsTests {
    /// Every app that LaunchServices registers for another device is found by its bundle
    /// identifier, in any letter case, with a name and an icon; an app of this Mac is not.
    @Test(.timeLimit(.minutes(1)), .liveSystem) func theAppsOfOtherDevicesAreFound() throws {
        let sources = AppCatalog.Sources.real
        #expect(OtherDeviceApplications.application(bundleID: "com.apple.finder") == nil)
        // The Finder's name in the language the system shows it in ("访达" in Simplified Chinese).
        let shown = FileManager.default.displayName(atPath: SystemString.finderPath)
        #expect(sources.installed("com.apple.finder")?.name == (shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown))
        let enumerator = try #require((NSClassFromString("LSApplicationRecord") as AnyObject)
            .perform(NSSelectorFromString("remotePlaceholderEnumerator"))?.takeUnretainedValue() as? NSEnumerator)
        var count = 0
        while let record = enumerator.nextObject() as? NSObject, let bundleID = record.value(forKey: "bundleIdentifier") as? String {
            count += 1
            let found = try #require(OtherDeviceApplications.application(bundleID: bundleID.uppercased()))
            #expect(found.name == record.value(forKey: "localizedName") as? String)
            if count == 1 {
                let application = try #require(sources.otherDevices(bundleID))
                #expect(application.defaultIcon?.width == 128)
            }
        }
        print("Apps of other devices: \(count)")
    }
}
