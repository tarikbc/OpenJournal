# OpenJournal

OpenJournal is an end-to-end encrypted journal. A Go server stores only encrypted data, and a Swift package provides the client side that encrypts and decrypts entries on the device. The project is a work in progress.

## Parts

- `server/` — the Go server (stores encrypted entries only).
- `Packages/OpenJournalCore/` — the Swift package: model, encryption, sync, and the Immich and server clients.
- `App/` — the iPhone app (iOS 26+). Build it yourself in Xcode; see `App/Config/Local.xcconfig.example` for your team ID.
- `Tools/openjournal-migrate/` — a Mac tool for moving from Apple Journal. It matches the photos and videos of an Apple Journal export to your Immich library, lets you review the matches, imports the entries to your server, and adds places from Google location history. See its [README](Tools/openjournal-migrate/README.md).
