import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore

// openjournal-migrate import: stores the journal entries of the export on the OpenJournal server
// (a dry run unless --commit). See ImportRunner for the order of the steps.
// Secrets: the recovery key and the upload key come only from a hidden prompt at the terminal (or
// the upload key from a Keychain item), the device token only from the Keychain.
// Prints counts and fixed messages only: never titles, text, file names, Immich ids or keys.

enum ImportCommand {
    @MainActor static func run(_ arguments: [String]) async -> Never {
        let options: ImportOptions
        do {
            options = try ImportOptions.parse(arguments, environment: ProcessInfo.processInfo.environment)
        } catch let error as UsageError {
            fail(error.message, code: 2)
        } catch {
            fail(ImportOptions.usage, code: 2)
        }
        // Checked before any step: a commit without a terminal would pair, then fail at the prompt.
        if options.commit, !HiddenPrompt.hasTerminal {
            fail(ImportMessages.message(for: HiddenPromptError.noTerminal), code: 2)
        }

        // An ephemeral session: no URL cache, no cookies kept on disk.
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpMaximumConnectionsPerHost = 4
        let session = URLSession(configuration: config)
        let runner = ImportRunner(options: options, dependencies: .live(session: session))

        if options.commit {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Importing journal entries")
        }
        do {
            _ = try await runner.run()
        } catch let error as UsageError {
            fail(error.message, code: 2)
        } catch let error as HiddenPromptError {
            fail(ImportMessages.message(for: error), code: 2)
        } catch {
            fail(ImportMessages.message(for: error), code: 1)
        }
        endActivity()
        exit(0)
    }
}
