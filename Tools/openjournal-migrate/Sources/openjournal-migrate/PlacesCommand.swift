import Foundation
import JournalImport
import MediaMatcher
import TimelinePlaces

// openjournal-migrate places: adds the places of a Google Maps Timeline export to the journal
// entries that have no places (a dry run unless --commit). See PlacesRunner for the order of the
// steps.
// The Timeline files are only read. Coordinates go only to Apple's reverse geocoder, only with
// --commit, only for places without a name in the journal.
// Secrets: the recovery key comes only from a hidden prompt at the terminal, the device token only
// from the Keychain.
// Prints counts and fixed messages only: never titles, text, days, coordinates, place names,
// file paths, tokens or keys.

enum PlacesCommand {
    @MainActor static func run(_ arguments: [String]) async -> Never {
        let options: PlacesOptions
        do {
            options = try PlacesOptions.parse(arguments)
        } catch let error as UsageError {
            fail(error.message, code: 2)
        } catch {
            fail(PlacesOptions.usage, code: 2)
        }
        // Checked before any step: both modes pair, then ask for the recovery key.
        if !HiddenPrompt.hasTerminal {
            fail(PlacesMessages.message(for: HiddenPromptError.noTerminal), code: 2)
        }

        // An ephemeral session: no URL cache, no cookies kept on disk.
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        let runner = PlacesRunner(options: options, dependencies: .live(session: session))

        if options.commit {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Adding places to journal entries")
        }
        do {
            _ = try await runner.run()
        } catch let error as HiddenPromptError {
            stop(error, runner: runner, code: 2)
        } catch {
            stop(error, runner: runner, code: 1)
        }
        endActivity()
        exit(0)
    }

    /// The error's fixed message, then (once this Mac has a device token for the server) the
    /// cleanup line, so the output ends with it.
    @MainActor private static func stop(_ error: any Error, runner: PlacesRunner, code: Int32) -> Never {
        endActivity()
        FileHandle.standardError.write(Data((PlacesMessages.message(for: error) + "\n").utf8))
        if let line = runner.closingLine(after: error) { say(line) }
        exit(code)
    }
}
