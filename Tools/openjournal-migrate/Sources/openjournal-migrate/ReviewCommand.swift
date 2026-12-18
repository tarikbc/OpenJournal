import Foundation
import MediaMatcher
import OpenJournalCore

// openjournal-migrate review: a local, one-click review of the uncertain photo matches and
// the proposed day fixes. Reads the out folder and the export; writes only decisions.json and
// picture caches in the out folder; talks only to the user's own Immich (previews, videos and
// "Show more" day searches).
// Prints counts and the page address only: never titles, text, file names or Immich ids.

enum ReviewCommand {
    @MainActor static func run(_ arguments: [String]) async -> Never {
        let options: ReviewOptions
        let setup: ReviewSetup
        do {
            options = try ReviewOptions.parse(arguments, environment: ProcessInfo.processInfo.environment)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: options.out.path, isDirectory: &isFolder), isFolder.boolValue
            else { throw UsageError("No out folder there. Give the --out folder of a match run.") }
            setup = try ReviewSetup.prepare(options)
        } catch let error as UsageError {
            fail(error.message, code: 2)
        } catch {
            fail(ReviewOptions.usage, code: 2)
        }
        if MatchOptions.looksSynced(options.out) {
            say("Warning: the out folder looks synced. It holds private photos; use a local folder.")
        }
        for note in setup.notes { say(note) }
        // Third-party media are videos only when the probe says so, as in match.
        let state = await setup.probingVideos()

        let counts = state.counts
        guard counts.total > 0 else {
            say("Nothing to review: every match is sure and no day needs a fix.")
            exit(0)
        }

        // An ephemeral session: no URL cache, so previews land only in the out folder.
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 4
        let session = URLSession(configuration: config)
        // The key goes only to the match run's server, under the same rule as match.
        let client = setup.client(apiKey: options.apiKey, session: session)
        if options.apiKey == nil {
            say("No IMMICH_API_KEY: Immich pictures show as small thumbnails.")
        } else if client == nil {
            say(setup.immichProblem ?? "No Immich address: Immich pictures show as small thumbnails.")
        }
        let pictures = ReviewPictures(
            exportRoot: setup.export.root, out: options.out, client: client, session: session)
        // Immich videos stream through their own connections, so a long or paused video never
        // holds back the pictures.
        let videoConfig = URLSessionConfiguration.ephemeral
        videoConfig.urlCache = nil
        videoConfig.timeoutIntervalForRequest = 60
        videoConfig.httpMaximumConnectionsPerHost = 4
        let videoSession = URLSession(configuration: videoConfig)

        let server: ReviewServer
        let url: URL
        do {
            server = try ReviewServer(
                state: state, out: options.out, pictures: pictures, videoSession: videoSession)
            url = try await server.start()
        } catch {
            fail("Cannot start the review page: \(error.localizedDescription)", code: 1)
        }

        say("Review: \(counts.total) items (\(counts.dates) day fixes, \(counts.photos) photos), \(counts.decided) already decided.")
        say("Open this address in your browser (it works on this Mac only):")
        say("  \(url.absoluteString)")
        say("Each click is saved to decisions.json at once. Press Done on the page, or Ctrl-C here, to stop.")
        if options.open {
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = [url.absoluteString]
            try? open.run()
        }

        // Ctrl-C: every choice is already on disk.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler {
            say("Stopped. Your choices are saved in decisions.json; run the same command to continue.")
            exit(0)
        }
        interrupt.resume()

        await server.finished()
        interrupt.cancel()
        let end = await server.counts()
        server.stop()
        if await pictures.keyRefused {
            say("Immich refused the key, so Immich pictures showed as small thumbnails.")
        }
        say("Done: \(end.decided) of \(end.total) decided, \(end.datesLeft + end.photosLeft) left.")
        say("Choices: \(DecisionStore.file(out: options.out).path)")
        exit(0)
    }
}
