import Foundation
import Synchronization

/// The helper that reads what plays: the system's `perl`, which the system's media service
/// answers, loads the app's `libNowPlayingHelper.dylib` and calls its `run`, which writes
/// one line of JSON for each change (`Packages/NowPlayingHelper/`).
nonisolated final class NowPlayingHelperProcess: NowPlayingHelper {
    /// The status the helper ends with when the service lacks what it needs.
    static let faultStatus: Int32 = 3

    static let program = URL(filePath: "/usr/bin/perl")
    /// Loads the library named by the first argument and calls `run`, which does not return.
    static let script = """
        use DynaLoader;
        my $library = DynaLoader::dl_load_file($ARGV[0], 0) or die DynaLoader::dl_error();
        my $run = DynaLoader::dl_find_symbol($library, "run") or die DynaLoader::dl_error();
        DynaLoader::dl_install_xsub("main::run", $run);
        main::run();
        """

    /// The library in the app's bundle.
    static var library: URL? {
        Bundle.main.privateFrameworksURL?.appending(path: "libNowPlayingHelper.dylib")
    }

    private let process = Process()
    /// What came of the output after its last full line.
    private let pending = Mutex(Data())

    /// Starts the helper; `nil` when it cannot be started.
    static func start(
        onAnswer: @escaping @Sendable (NowPlayingAnswer) -> Void, onExit: @escaping @Sendable (Int32) -> Void
    ) -> NowPlayingHelperProcess? {
        guard let library, FileManager.default.fileExists(atPath: library.path) else { return nil }
        let helper = NowPlayingHelperProcess()
        do {
            try helper.start(library: library, onAnswer: onAnswer, onExit: onExit)
            return helper
        } catch {
            return nil
        }
    }

    private func start(
        library: URL, onAnswer: @escaping @Sendable (NowPlayingAnswer) -> Void, onExit: @escaping @Sendable (Int32) -> Void
    ) throws {
        let output = Pipe()
        process.executableURL = Self.program
        process.arguments = ["-e", Self.script, library.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let lines = self.pending.withLock { pending -> [Data] in
                pending.append(data)
                var lines: [Data] = []
                while let end = pending.firstIndex(of: UInt8(ascii: "\n")) {
                    lines.append(pending[pending.startIndex..<end])
                    pending.removeSubrange(pending.startIndex...end)
                }
                return lines
            }
            for line in lines {
                if let answer = NowPlayingAnswer.decoded(line), answer.fault == nil { onAnswer(answer) }
            }
        }
        process.terminationHandler = { process in onExit(process.terminationStatus) }
        try process.run()
    }

    func stop() {
        process.terminationHandler = nil
        if process.isRunning { process.terminate() }
    }
}

/// Asks the system's media service once what plays, through `osascript`, which it answers,
/// and gives the answer in the helper's form, without the picture.
nonisolated enum NowPlayingScript {
    /// How long an answer is waited for.
    static let timeLimit: Duration = .seconds(5)

    static let script = """
        ObjC.import('Foundation');
        $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
        const request = $.NSClassFromString('MRNowPlayingRequest');
        const client = request.localNowPlayingPlayerPath.client;
        const item = request.localNowPlayingItem;
        const info = item.isNil() ? $() : item.nowPlayingInfo;
        const text = (value) => value === undefined || value === null || value === '' || value === 0 ? undefined : String(value);
        const answer = { isPlaying: !!request.localIsPlaying };
        if (!client.isNil()) {
            answer.bundleID = text(ObjC.unwrap(client.bundleIdentifier));
            answer.parentBundleID = text(ObjC.unwrap(client.parentApplicationBundleIdentifier));
        }
        if (!info.isNil()) {
            const get = (key) => ObjC.unwrap(info.objectForKey('kMRMediaRemoteNowPlayingInfo' + key));
            const names = {
                title: 'Title', artist: 'Artist', album: 'Album', genre: 'Genre', mediaType: 'MediaType',
                storeIdentifier: 'iTunesStoreIdentifier', subscriptionIdentifier: 'iTunesStoreSubscriptionAdamIdentifier',
                artistIdentifier: 'ArtistiTunesStoreAdamIdentifier', albumIdentifier: 'AlbumiTunesStoreAdamIdentifier',
                itemIdentifier: 'ContentItemIdentifier',
            };
            for (const name in names) answer[name] = text(get(names[name]));
            const duration = get('Duration');
            if (duration > 0) answer.duration = duration;
            const date = info.objectForKey('kMRMediaRemoteNowPlayingInfoTimestamp');
            if (!date.isNil()) answer.date = date.timeIntervalSince1970;
        }
        JSON.stringify(answer);
        """

    static func ask() async -> NowPlayingAnswer? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let ended = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in ended.continuation.finish() }
        do { try process.run() } catch { return nil }
        let timeLimit = Task {
            try await Task.sleep(for: timeLimit)
            process.terminate()
        }
        // The answer is a few hundred bytes, which the pipe holds until the process ends.
        for await _ in ended.stream {}
        timeLimit.cancel()
        guard process.terminationStatus == 0 else { return nil }
        let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        return NowPlayingAnswer.decoded(data)
    }
}

nonisolated extension NowPlayingSource.Methods {
    /// The Mac itself.
    /// - Parameters:
    ///   - knownPlayers: The apps that this Mac has played from, as the library holds them.
    ///   - privateWindows: Which browsers have a private window open.
    static func real(knownPlayers: @escaping @Sendable () async -> Set<String>, privateWindows: PrivateWindows) -> Self {
        Self(
            startHelper: { NowPlayingHelperProcess.start(onAnswer: $0, onExit: $1) },
            askScript: { await NowPlayingScript.ask() },
            soundPlayers: { Set(AudioProcess.inUse().filter(\.usesOutput).compactMap(\.owner.app?.bundleID)) },
            knownPlayers: knownPlayers,
            hasPrivateWindow: { privateWindows.hasPrivateWindow(bundleID: $0) }
        )
    }
}
