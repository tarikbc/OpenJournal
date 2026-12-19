<p align="center">
  <img src="docs/images/icon.png" alt="OpenJournal icon" width="120" height="120">
</p>

<h1 align="center">OpenJournal</h1>

<p align="center">
  <b>An end-to-end encrypted journal for iPhone that links your Immich photos instead of copying them.</b>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-5B4BDB.svg" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/iOS-26%2B-1C1F27?logo=apple&logoColor=white" alt="iOS 26+">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/Go-1.27-00ADD8?logo=go&logoColor=white" alt="Go 1.27">
  <img src="https://img.shields.io/badge/server-Docker-2496ED?logo=docker&logoColor=white" alt="Server: Docker">
</p>

OpenJournal is a daily journal for people who already keep their photos in
[Immich](https://immich.app). You write on your iPhone, the app encrypts every entry before it
leaves the phone, and a small Go server that you run yourself stores the ciphertext. Photos and
videos stay in Immich: an entry only holds a link to them, so your journal never becomes a second
photo library.

<p align="center">
  <b><a href="#how-it-works">How it works</a> &nbsp;·&nbsp; <a href="#set-up-the-server">Set up the server</a> &nbsp;·&nbsp; <a href="#build-the-app">Build the app</a> &nbsp;·&nbsp; <a href="#move-from-apple-journal">Move from Apple Journal</a></b>
</p>

<p align="center">
  <img src="docs/images/timeline.png" alt="The timeline: entry cards with photo collages and small maps" width="200">
  &nbsp;
  <img src="docs/images/entry.png" alt="An entry in the reading view, with its photos, text, bullets and places" width="200">
  &nbsp;
  <img src="docs/images/editor.png" alt="The editor, with photos, places and a bulleted list" width="200">
  &nbsp;
  <img src="docs/images/today-photos.png" alt="Today's photos: the day's photos from Immich and from the iPhone" width="200">
</p>

<p align="center"><sub>All screenshots show the app's built-in demo journal. Its photos are drawn by the app.</sub></p>

## Why OpenJournal

A journal is the most private thing on a phone, and the photos of a day are a big part of it.
Most journal apps make you choose: keep your entries in someone else's cloud, or keep a second
copy of every photo inside the journal. OpenJournal does neither.

- **Your server, and it cannot read your journal.** The server only ever sees encrypted blobs.
  The key that opens them lives on your iPhone, behind Face ID.
- **Your photos stay where they are.** If Immich already backs up your camera roll, an entry
  points at the photos of that day. Nothing is uploaded and nothing is duplicated.
- **Open and documented.** The [data format](spec/FORMAT.md) is written down, with test
  vectors, and you can export the whole journal as plain Markdown at any time.

## Features

**Writing**
- A rich text editor with bullets, bold and italic, stored as plain Markdown
- A new entry starts with a bullet, so a quick list of the day's topics is ready to type
- Templates for new entries, edited in Settings, kept encrypted on this iPhone only
- Add photos and videos from Immich or from the iPhone, drag them into order, and add places
- Each entry belongs to a journal day: until 5 a.m., a new entry still counts for the evening before
- A **Your day** card in the editor shows the entry's day: sleep, a stress estimate, mood, movement
  and workouts (with their distance) from Apple Health, the day's calendar events, and the places of
  the day's photos, with up to three questions to start from. Tap an item to add it to the entry, or
  a question to put it in the text. Nothing is added by itself, and Settings can turn the card off
- The **stress estimate** compares the day's heart rate variability, resting heart rate, sleep,
  wrist temperature and breathing rate from an Apple Watch with your own usual values from the 30
  days before, as Low, Normal, Elevated or High. Tap its tile to see the reasons; "Add to entry"
  adds it. It needs 14 days of HRV first, and it is an estimate for your journal, not a medical
  value
- A **mood check-in** from the editor's toolbar, as in the Health app: how the day felt, the words
  for the feeling, and what had the biggest impact. It goes into the entry (Stats counts it), and to
  Apple Health as State of Mind only if you turn on "Save moods to Apple Health" in Settings
- Dictate an entry: speech is turned into text on the iPhone, the audio is never saved, and each
  pause becomes a new bullet in a list
- Edits are saved and encrypted on the iPhone first, and sync when the server can be reached

**Photos from Immich**
- **Today's photos** shows the day's photos and videos from Immich next to the ones still on the
  iPhone, with the places where they were taken
- A photo that Immich has not backed up yet is linked as "still on iPhone". After the Immich app
  uploads it, OpenJournal finds it (by checksum, or by capture time and size) and links the Immich copy
- Timeline cards show a photo collage with a small map. The reading view opens photos full screen,
  with swipe, pinch to zoom and video playback

**Days and habits**
- A calendar with your current and longest streak, and a month grid of the days with entries
- **Days to fill** lists the empty days since your habit start. A tap starts an entry on that day,
  and an empty day next to a day with two entries links to them, in case one of them belongs there
- A bedtime check through Shortcuts: the "Check today's journal" action, run by a Sleep Focus (or
  charger) automation, reminds you only when today has no entry
- An optional daily reminder at a time you choose. Reminders show the date, never your text
- Widgets: **Today** (Home Screen, small) shows whether today has an entry and your streak, **Last 7
  days** (medium) shows the last seven journal days, and **Streak** sits on the Lock Screen. A tap
  opens today's entry, or a new one, after Face ID. Widgets never show your text

**Places**
- Add a place by Apple Maps search, by your current location (asked only when you tap it), or from
  where the entry's photos were taken
- An entry map with each of its places and an "Open in Maps" button
- A **Places** page with every entry on one map, filtered by year, including places from photos

**Looking back**
- On-device search across titles, text and places. Accents and capitals do not matter, and chips
  filter for entries with photos, entries with places, or a year
- A **Stats** page: entries and journaled days, streaks, a 12-month heat map, days by month and by
  weekday, when you usually write, words, photos and videos, places, moods, and "On this day"
- Entries imported from Apple Journal keep their mood, music, workout and activity details
- Mood suggestions from Apple's on-device model: for past entries (most saved, the unclear ones for
  you to check) and while you write
- On Sundays the calendar shows the week in review and starts a review entry with the week's facts

**Security and sync**
- Face ID to open the journal, and an automatic lock after a time you choose
- A recovery key that you save at setup, and a check in Settings that it still opens the journal
- Settings shows the sync status of the server and of Immich, and whether each one is on its home
  or away address
- Sync never overwrites an edit silently: when two devices change the same entry, both versions
  stay and one is marked as a conflict copy
- **Pair again** when the server no longer accepts this iPhone, with the entries on it kept safe
- **Export as Markdown**: one file per entry in a zip, with links to the photos in Immich
- Light and dark mode, with Liquid Glass on iOS 26

## Screenshots

<table>
  <tr>
    <td align="center"><img src="docs/images/calendar.png" alt="The calendar with streaks and days to fill" width="180"><br><sub>Calendar and streaks</sub></td>
    <td align="center"><img src="docs/images/stats.png" alt="The Stats page with the summary and a heat map" width="180"><br><sub>Stats</sub></td>
    <td align="center"><img src="docs/images/stats-writing.png" alt="The Stats page with writing time and words" width="180"><br><sub>Writing time and words</sub></td>
    <td align="center"><img src="docs/images/places.png" alt="The Places page with every entry on one map" width="180"><br><sub>Places</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/images/search.png" alt="Search results with filter chips" width="180"><br><sub>Search, on the iPhone only</sub></td>
    <td align="center"><img src="docs/images/settings.png" alt="Settings with the sync status and security options" width="180"><br><sub>Settings</sub></td>
    <td align="center"><img src="docs/images/timeline-dark.png" alt="The timeline in dark mode" width="180"><br><sub>Timeline, dark mode</sub></td>
    <td align="center"><img src="docs/images/entry-dark.png" alt="An entry in the reading view in dark mode" width="180"><br><sub>Reading view, dark mode</sub></td>
  </tr>
</table>

## How it works

```
 iPhone (OpenJournal app)              Your server (Docker)
 ┌───────────────────────────┐  HTTPS  ┌──────────────────────────┐
 │ journal key, Face ID      │ ──────► │ encrypted entries only   │
 │ encrypts and decrypts     │ ◄────── │ daily snapshots          │
 └─────────────┬─────────────┘         └──────────────────────────┘
               │ read-only API key
               ▼
 ┌───────────────────────────┐
 │ Immich: your photos       │
 └───────────────────────────┘
```

**End-to-end encryption.** When you create a journal, the iPhone makes a random 256-bit journal
key. Every entry is sealed with AES-256-GCM on the iPhone, and the server stores only the sealed
blob. It never sees a title, a word of text, a place, a photo link or the day of an entry. The
exact byte layout is in [spec/FORMAT.md](spec/FORMAT.md).

**The journal key opens with Face ID.** The key is kept in the iPhone's Keychain, bound to the
current Face ID enrollment and to this device only, so it is never synced to iCloud.

**The recovery key is the only way back.** At setup the app shows a recovery key and asks you to
save it, for example in your password manager. The server keeps a copy of the journal key that
only the recovery key can unwrap. With it you can set up a new iPhone, or the same iPhone after
Face ID changes. Without Face ID on your iPhone and this key, nobody can open the journal: not the
server, not the developer, and not you.

**Media are Immich links, never copies.** An entry holds the Immich asset id of each photo or
video. The app loads thumbnails and previews straight from your Immich server, with an API key
that only needs `asset.read` and `asset.view`. OpenJournal never uploads, edits or deletes
anything in Immich.

**Home and away addresses.** The server and Immich each have an away address (HTTPS, reachable
from anywhere) and an optional home address on your local network. The app uses the home address
when it answers, and the away address everywhere else. A plain-HTTP home address is allowed only
for local hosts, and the app sends its token there only after the server proves that it already
knows that token, so another device on the network cannot pose as your server.

**Pairing and sync.** Each device pairs with the server once, with a one-time invite code from the
server, and gets its own token that you can list and revoke. The app keeps a local copy of the
encrypted entries, so the journal opens and saves offline. A sync pulls the server's changes, then
pushes your edits. If the server is restored from an older snapshot, the app notices and sends back
what the snapshot is missing.

## Requirements

- An **Immich 3 or 4** server, and an Immich API key with the `asset.read` and `asset.view` permissions
- A machine that runs **Docker** for the OpenJournal server (it is small: the example compose file
  limits it to 128 MB of memory), and a TLS reverse proxy, such as Caddy or nginx, for the away address
- An **iPhone with iOS 26** or later, with a passcode and Face ID turned on
- A **Mac with Xcode 26** or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen) to build the app
- An **Apple developer team** to sign the app for your iPhone

## Set up the server

The server is one Go binary in a distroless image. It keeps everything in one data folder.

**1. Get the image.** It is published for amd64 and arm64 at
[`ghcr.io/tarikbc/openjournal-server`](https://github.com/tarikbc/OpenJournal/pkgs/container/openjournal-server),
and the example compose file uses it, so `docker compose` pulls it for you. To build it yourself instead:

```sh
git clone https://github.com/tarikbc/OpenJournal.git
cd OpenJournal/server
docker build -t ghcr.io/tarikbc/openjournal-server:0.2.0 .
```

**2. Start it.** Copy [`server/compose.example.yml`](server/compose.example.yml) to a folder on
your server and read its comments: they explain each port.

```sh
mkdir -p ~/openjournal
curl -fsSL -o ~/openjournal/compose.yml \
  https://raw.githubusercontent.com/tarikbc/OpenJournal/main/server/compose.example.yml
cd ~/openjournal
mkdir -p data && sudo chown 65532:65532 data   # the image runs as uid 65532
# Edit compose.yml: set TZ to your time zone.
docker compose up -d
curl http://127.0.0.1:8096/v1/health           # {"ok":true,"version":"0.2.0"}
```

**3. Give it an away address.** The server speaks plain HTTP on `127.0.0.1:8096`. Put a TLS
reverse proxy in front of it. With Caddy, for example:

```
journal.example.org {
    reverse_proxy 127.0.0.1:8096
}
```

**4. Optional: a home address.** To skip the proxy on your home network, uncomment the
`<LAN-IP>:8097:8097` port and `OPENJOURNAL_HOME_LISTEN` in `compose.yml`, then give the app a home
address such as `http://homeserver.local:8097`. Only this listener answers the home proof. Never
publish port 8097 on the internet, and never point the away proxy at it.

**5. Make an invite** for each device you pair. A code works once, for 24 hours.

```sh
docker compose exec openjournal /openjournal invite
```

Other commands, run the same way:

| Command | What it does |
| --- | --- |
| `openjournal devices` | Lists the paired devices and when each was last seen |
| `openjournal revoke <id>` | Revokes a device: its token stops working at once |
| `openjournal keyring-reset` | Deletes the stored key copy, only while the server holds no entries and no attachments (for a new journal whose recovery key was never saved) |

**Pair again.** A pairing that stops before its end (Cancel, or the app leaves) can leave a device
on the server that no app uses. In `openjournal devices` it has the same name as your iPhone, and
its last-seen time stays at the time of that pairing. Revoke it with `openjournal revoke <id>`. If
Pair again says "This server holds another journal" for your own server, the iPhone keeps an old
copy of the journal key. Delete the app, install it again and set it up with your recovery key. A
new install starts empty, so first use Export as Markdown (Settings) to keep the entries that this
iPhone has not sent.

**Backups.** Every day at `OPENJOURNAL_SNAPSHOT_HOUR` (default 3, in the `TZ` zone) the server
writes a snapshot of its database to `data/snapshots` and keeps the last 7. Back up the `data`
folder. The journal in it is encrypted, so the backup can go to another disk or service.

## Build the app

OpenJournal is not on the App Store. You build it in Xcode and install it on your own iPhone.

**1. Set your team and bundle id.**

```sh
cp App/Config/Local.xcconfig.example App/Config/Local.xcconfig
```

```
DEVELOPMENT_TEAM = ABCDE12345
OJ_BUNDLE_ID = org.example.openjournal
```

`Local.xcconfig` is git-ignored. Use your own team id and a bundle id that your team can sign.
The app and its widgets share the App Group `group.<your bundle id>`; Xcode registers it for your
team when it signs the app (automatic signing). Automatic signing also registers the HealthKit
capability for your team, which the "Your day" card needs to read Apple Health.

**2. Generate the project and run.**

```sh
brew install xcodegen
cd App
xcodegen generate
open OpenJournal.xcodeproj
```

Select your iPhone and press Run.

**3. Set up the app.** On the first launch the app asks for:

1. **Your server:** the away address (`https://journal.example.org`), an optional home address,
   and an invite code from `openjournal invite`
2. **Immich:** its address, an optional home address, and the API key
3. **Your journal:** create a new journal and save the recovery key, or restore an existing journal
   with its recovery key

## Move from Apple Journal

[`Tools/openjournal-migrate`](Tools/openjournal-migrate/README.md) is a Mac command-line tool that
brings an Apple Journal export into OpenJournal. It finds each photo and video of the export in your
Immich library (by capture time, then by comparing the pictures), so the imported entries link to
Immich instead of carrying copies. Anything it is not sure about goes to a review page on your Mac,
one click per item. It also proposes fixes for entries that Apple Journal put on the wrong day,
imports with a dry run first, and can add places to old entries from a Google Maps Timeline export.

Its [README](Tools/openjournal-migrate/README.md) has the full procedure and its safety rules.

## Privacy

- **On your server:** the encrypted entries and attachments, the encrypted copy of the journal key,
  the names of the paired devices, and hashes of their tokens and of invite codes. The server can
  see how many entries there are, their sizes and when they change, but not what they say.
- **On your iPhone:** the journal key in the Keychain (Face ID, this device only), the encrypted
  entries, the templates file, and a cache of Immich thumbnails. The templates file is sealed with
  the journal key and stays on this iPhone only: it is never synced. Decrypted entries and
  templates, the search index and map pictures are kept in memory only, and the lock drops them.
  Of the templates, UserDefaults holds only the default template's id. One small file is not
  encrypted, so that the bedtime check and the widgets work while the journal is locked: which of
  the last seven journal days have an entry, the day of the last reminder, and your current streak
  (one number). It holds no text, titles, places or photos, and the widgets show nothing else.
- **To Immich:** day searches, checksum searches for photos still on the iPhone, and requests for
  thumbnails, previews and photo locations. All of them only read.
- **To Apple Maps:** the words of a place search, the points that need a place name or a map
  picture, and the map tiles of the maps on screen. These include the maps around the places where
  your photos were taken. Apple says that Maps does not link these requests to your Apple Account.
- **Your day:** the editor's card reads Apple Health (sleep, heart rate variability, resting heart
  rate, wrist temperature during sleep, breathing rate, steps, exercise minutes, workouts, distance,
  time in daylight and State of Mind) and your calendars. It asks for access only from the card,
  after you tap "Show my day" or turn the card on in Settings, and it never writes to Health or the
  calendars. On Sundays the calendar's Week in review also reads the week's sleep and workouts, only
  while the card is on, and never asks for access. What it reads stays on the iPhone, in memory
  only, and so does the stress estimate made from it: they are not sent, stored or logged, and the
  lock clears them. Only what you tap goes into an entry, which is end-to-end encrypted like every
  entry.
- **Mood check-in:** a mood you check in goes into the entry, encrypted. It goes to Apple Health as
  State of Mind only when "Save moods to Apple Health" is on in Settings › Your day (off by default;
  turning it on asks Health first), and only when you finish the entry with Done (or Keep changes
  after Cancel): Discard never writes. Words that are not Apple's stay in the entry only. Moods are
  not stored anywhere else or logged.
- **Mood suggestions:** entry text is read only by Apple's on-device model on this iPhone; nothing
  is sent anywhere to suggest a mood. While you write, the model also reads the day's stress level
  from the Your day card, when it has one; "Suggest moods" does not. "Suggest moods" saves most
  suggestions into their entries without a tap, and lists the unclear ones for you to check; tap a row to
  read its entry first. Under "Saved automatically" it lists the moods it saved by itself, to Keep,
  Change or Undo (Undo takes away only that mood). A suggestion that is saved goes into the entry,
  encrypted like the rest. Moods saved by "Suggest moods" or by
  "Add" after Done are never written to Apple Health. A suggestion that you save in the mood sheet
  is your own check-in, as above. While the "Suggest moods" page shows a run, the screen stays on.
  Suggestions that are not saved are not stored or logged, and the lock clears them.
- **Dictation:** the microphone is on only while you dictate in the editor, and the permission is
  asked at the first tap on the microphone button. Speech is turned into text on the iPhone. The
  audio is not saved, sent or logged, and only the finished text goes into the entry, encrypted like
  all of it. The first use of a language can download its speech model from Apple; that download
  sends no audio.
- **Nothing else:** no account, no analytics, no crash reporting and no third-party code in the
  app. Search runs on the iPhone, and nothing goes to Spotlight. A Markdown export is plain text:
  the app deletes its own copy when the share sheet closes, so keep yours somewhere safe.

## Status

OpenJournal is a personal project, and its author uses it every day. It is still a work in
progress: there is no App Store or TestFlight build, the app is for iPhone only, and you have to
build and run everything yourself. The data format is versioned (version 1), and readers refuse a
version they do not know.

## Repository layout

| Folder | What it holds |
| --- | --- |
| [`App/`](App) | The iPhone app (SwiftUI, iOS 26+), with unit and UI tests |
| [`Packages/OpenJournalCore/`](Packages/OpenJournalCore) | The Swift package: model, encryption, sync, Immich and server clients, search, stats and map logic |
| [`server/`](server) | The Go server and its Dockerfile |
| [`Tools/openjournal-migrate/`](Tools/openjournal-migrate) | The Mac tool that moves an Apple Journal export into OpenJournal |
| [`spec/`](spec) | The data format and its test vectors |
| [`scripts/`](scripts) | The end-to-end test: the real server with the Swift client |

## Contributing

Issues and pull requests are welcome.

- [Open an issue](https://github.com/tarikbc/OpenJournal/issues) for a bug or an idea.
- Run the tests before you send a change:

  ```sh
  swift test --package-path Packages/OpenJournalCore   # the Swift package
  (cd server && go test ./...)                         # the server
  scripts/e2e.sh                                       # the server and the Swift client together
  ```

- To try the app without a server or Immich, run a Debug build in the simulator with the launch
  arguments `-uitest-memory -uitest-demo-journal`. It opens a made-up journal in memory, the one in
  the screenshots. Add `-uitest-habit-journal` for three years of entries in the calendar and Stats.

Changes to what is stored or sent must follow [spec/FORMAT.md](spec/FORMAT.md) and keep its test
vectors passing. Never log entry text, keys, tokens, places or Immich ids.

## License

[MIT](LICENSE). © 2026 Tarik Caramanico.
