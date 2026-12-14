import AppKit
import Testing

/// The app of a process, as the accessibility process reads it without AppKit.
struct ProcessApplicationTests {
    /// It is what the system's list of running apps says, for every app that runs now:
    /// the bundle identifier and the name that the app itself read before. The test
    /// compares and keeps nothing.
    @Test func theAppOfAProcessIsWhatTheListOfRunningAppsSays() {
        let running = NSWorkspace.shared.runningApplications
        #expect(!running.isEmpty)
        var different = 0
        for application in running {
            let found = ProcessApplication.of(application.processIdentifier)
            // An app that ended meanwhile is not compared.
            guard !application.isTerminated, NSRunningApplication(processIdentifier: application.processIdentifier) != nil else { continue }
            if found.bundleID != application.bundleIdentifier || found.name != application.localizedName { different += 1 }
        }
        #expect(different == 0)
    }

    /// A process that is no running app, and a number that is no process, name no app.
    @Test func aProcessThatIsNoRunningAppNamesNone() {
        for process in [pid_t(1), 99_999_999] {
            #expect(ProcessApplication.of(process).bundleID == nil && ProcessApplication.of(process).name == nil)
        }
        #expect(ProcessApplication.executable(of: 99_999_999) == nil)
        #expect(ProcessApplication.executable(of: getpid()) != nil)
    }

    /// Without the system's list, the app is the bundle whose `Contents/MacOS` folder
    /// holds the executable; an executable elsewhere names none.
    @Test func withoutTheListTheAppIsTheBundleOfTheExecutable() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ProcessApplicationTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let contents = folder.appending(path: "Editor.app/Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: contents.appending(path: "Helpers"), withIntermediateDirectories: true)
        let information: [String: String] = ["CFBundleIdentifier": "com.example.editor", "CFBundleName": "Editor", "CFBundleExecutable": "Editor"]
        try PropertyListSerialization.data(fromPropertyList: information, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        let found = ProcessApplication.inBundle(ofExecutable: contents.appending(path: "MacOS/Editor").path)
        #expect(found.bundleID == "com.example.editor" && found.name == "Editor")
        #expect(ProcessApplication.inBundle(ofExecutable: contents.appending(path: "Helpers/tool").path).bundleID == nil)
        #expect(ProcessApplication.inBundle(ofExecutable: "/usr/bin/true").bundleID == nil)
    }
}
