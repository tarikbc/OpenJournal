# openjournal-migrate

A Mac command-line tool that reads an Apple Journal export and finds each of its photos and
videos in your Immich library, so a journal can link to the Immich copy instead of keeping a
second one.

It works in this order for each photo or video of an entry:

1. **Time.** The export keeps the capture time of each photo (in the `Resources/*.json` sidecar).
   An Immich asset taken within 2 seconds, of the same type and shape, is the candidate.
   An asset at the same second with another shape or length (a crop, a trimmed video) is never
   matched automatically: it goes to review first, with the note "edited copy?".
   When nothing was taken at that second, the tool also accepts an asset a whole number of
   hours away (1 to 14 hours, earlier or later, within the same 2 seconds): the capture time was
   stored in another time zone, for example on a trip. Such a match is as strong as one at the
   same second and gets the same picture check; the report shows it as "same second, 3 h
   shifted". An asset at the exact second always wins over a shifted one.
   A lone time match (one asset at that second, exact or shifted) is linked automatically only
   when the pictures are close (distance 0.75 or less). From 0.75 to 0.85 it goes to review,
   with that asset already suggested: in a spot check, the only wrong time matches scored 0.81
   and 0.84.
2. **Picture.** When the time is missing or more than one asset fits, the tool compares the
   pictures with Apple's Vision feature prints (the export file against the Immich thumbnail).
   A match by picture alone is automatic only when the pictures are very close (distance 0.50 or
   less); a little further, it goes to review with that candidate already selected.
3. **Review.** Anything it is not sure about goes to review. The `review` command shows only
   those items, one per screen, and you choose each with one click (see "Review" below).

It also proposes **day fixes** for Apple Journal's wrong dates: an entry written after midnight
gets the next day, so one day has two entries and the day before has none. See "Day fixes".

Maps, workout routes, contacts and other non-photo items are listed but not matched.

When the matches and the day fixes are decided, the `import` command stores the journal on your
OpenJournal server (see "Import").
The `places` command adds places from your Google location history to the entries that have
none (see "Places from Google location history").

## Safety

These rules are for `match` and `review`; `import` and `places` have their own (see "Import" and
"Places from Google location history").

- **Immich is only read.** The tool runs day searches (`POST /api/search/metadata`) and
  downloads thumbnails and, in `review`, previews (`GET /api/assets/<id>/thumbnail`). It never
  uploads, edits or deletes.
  An API key with only the `asset.read` and `asset.view` permissions is enough.
- The API key comes only from the `IMMICH_API_KEY` environment variable. It is never printed
  and never written to a file.
- The tool writes only to the `--out` folder. It prints counts only: no titles, text, file names
  or Immich ids (`review` also prints the address of its page).
- `review` sends the key only to the Immich address that `match` recorded in `run.json`, and
  only when it passes the same rule as `--immich` (https, or http to this Mac only). Otherwise
  it shows the small thumbnails and says why.
- The review page is served on `127.0.0.1` only (not to the network), at a random port, under
  a random secret in the address. The server refuses a request without the secret, with another
  `Host`, or a change from another site; the page loads nothing from the internet.
- **The out folder holds private photos** (thumbnails of your journal and of your Immich
  library) and the titles of your entries. The tool makes it readable by you only (permissions
  700). Keep it off shared and synced folders (iCloud Drive, Dropbox, Google Drive, a Desktop or
  Documents folder that iCloud syncs). Delete it when the migration is done.

## Use

Requirements: macOS 15 or later, and Xcode 26 or later (Swift 6.2). The places command uses
MapKit's macOS 26 API; on macOS 15 it uses Core Location.

```sh
# 1. Extract the export (Foundation cannot read zip files; ditto keeps the file names intact).
ditto -x -k AppleJournalEntries.zip ~/JournalExport

# 2. Build.
swift build -c release --package-path Tools/openjournal-migrate

# 3. Keep the API key in the Keychain once (the command asks for it; it never shows on screen
#    or in the shell history).
security add-generic-password -s immich-api-key -a "$USER" -w

# 4. Match. Use a new, local folder for --out.
IMMICH_API_KEY="$(security find-generic-password -s immich-api-key -w)" \
  Tools/openjournal-migrate/.build/release/openjournal-migrate match \
  --export ~/JournalExport \
  --immich https://photos.example.org \
  --out ~/JournalMatch
```

Without the Keychain, type the key at a hidden prompt: `read -rs IMMICH_API_KEY` and
`export IMMICH_API_KEY`, then run the command without the first line. Never type the key
in the command itself: the shell history keeps it.

`--export` is the extracted folder (the one with `Entries/` and `Resources/`, or the folder
that holds `AppleJournalEntries/`). `--immich` is the address you open Immich at; it must use
`https://` (plain `http://` only for `localhost`). Add `--limit 20` to try the first 20 entries.

A full journal can take hours. While the tool runs, the Mac does not go to idle sleep (keep a
laptop open and plugged in). The tool saves its results after each group of about 40 entries.
Press Ctrl-C to stop; run the same command again to continue where it stopped. Downloads and
feature prints from earlier runs are always reused, so a rerun is much faster.

What a rerun keeps:

- `matched` and `review` results are kept when the matcher version and the thresholds are the
  same as in the run that made them (both are recorded in `matches.json` and `run.json`).
- `unmatched` items are always matched again: Immich may have the photo now.
- Items that failed for a passing reason are matched again (see below).
- When the matcher version or a threshold changed, no earlier result is kept: everything is
  matched again, and the summary says so.

At the end it prints a summary, the path of the report page and the `review` command. When the summary says that
items failed temporarily (for example the network or Immich was away for a moment), run the
same command again to retry them. Items that could not be compared because Immich has no
thumbnail for a candidate are counted on their own line; a rerun cannot fix those.

When Immich refuses the key (HTTP 401 or 403) during a run, the tool stops and prints "Immich
refused the key. Check the key and run again." The finished groups stay saved.

An out folder belongs to one Immich server: the first run writes the server address (never
the key) to `run.json`, and a run with another address is refused. `run.json` also keeps the
export folder of the last run, for `review`.

## Review

After `match`, review the uncertain items with one click each:

```sh
IMMICH_API_KEY="$(security find-generic-password -s immich-api-key -w)" \
  Tools/openjournal-migrate/.build/release/openjournal-migrate review --out ~/JournalMatch
```

It opens a page in your browser. The page works on this Mac only and loads nothing from the
internet. It shows only:

1. **Day fixes** (first, there are few): "Move to Monday, Mar 2" or "Keep Tuesday, Mar 3",
   or "Which entry belongs to Monday, Mar 2?" (click the entry, or "Keep all").
2. **Photos the matcher was not sure about**, sorted by day: the journal photo on the left,
   the Immich candidates on the right, best first; the suggested one has a colored outline.
   **Click the same photo**: it is chosen and the next item shows. Or "Not in Immich" (the
   import uploads it) or "Leave out" (the import neither links nor uploads it).

Keys: `1`–`5` pick a candidate, `Enter` picks the suggested one (or moves the day), `N` not in
Immich, `L` leave out, `M` show more, `K` keep the day, `S` or `→` skip, `←` back (to change a
choice). Hold a photo to see it large next to the journal photo. The bar at the top shows how
many are done and how many day fixes and photos are left.

**Videos play**: press ▶ on the journal video, or on a candidate video to play it large next to
the journal video. **Show more from Immich** loads more Immich photos (or videos, for a video) taken
near the journal photo, 20 at a time: first within 3 hours, then the whole day ±1 day. Click one
to pick it. Immich videos and "Show more" need `IMMICH_API_KEY`; the journal video does not.

**Every click is saved at once** to `decisions.json` in the out folder: nothing to download or
move. Press **Done** (or Ctrl-C in Terminal) to stop. Run the same command again to continue
where you stopped. Skipped items stay open.

The API key is optional here: it fetches the large Immich previews (cached in
`cache/preview/`). Without it, or when Immich is away, the page shows the small thumbnails of
the match run. `--export <folder>` gives the export folder when `run.json` has none;
`--immich <url>` must be the address you gave to `match`; `--no-open` prints the address
without opening the browser.

`review` needs a `matches.json` from this version of the tool (matcher version 4, which keeps
the photo days). With an older one it asks you to run `match` again (downloads are reused, so a
rerun is much faster). After a new `match` run, a photo choice is kept only when its item asks
the same question (the same status, the same candidates, the same match); day questions are
asked again. The old `decisions.json` is kept as `decisions-<date>-<time>.json`. To compare,
`review` keeps a copy of each `matches.json` it reads in `cache/review/`.

## Day fixes

The day of an entry is the date in its page header (`Friday, 20 June 2025`), which is the date
Apple Journal shows. The file name day (when it was written) is the fallback when the header is
missing or unreadable.

The day of a photo is its day in Immich (`localDateTime`, the photo's own time zone). An
entry's photo day is the day most of its photos were taken; photos that are not linked use
their export capture time in the time zone of the entry's linked photos.

- **Move**: the photo day is the day before or after the entry's day, and that day has no
  entry. It is marked "Likely" when the entry's own day has two or more entries. Never more than
  one day, and never onto a day that has an entry.
- **Which one**: a day with two or more entries next to a day without one, when the photos do
  not settle it (not every entry has photos from its own day). The day before is asked first;
  each empty day is asked once. Two entries whose photos point to the same empty day are also
  asked this way.

A day fix is a proposal: the entry moves only when you choose it.

## Import

`import` turns the export into OpenJournal entries, with the choices of `review`, and stores
them on your OpenJournal server. It runs in two steps: a **dry run** (the default), which sends
nothing and shows what would happen, and a **commit run** (`--commit`), which stores the entries.

### The procedure

1. **Decide the open items.** Run `review` until it says nothing is left, or decide to import
   the open items without a link (add `--allow-undecided`; each one is listed in the report).
2. **Dry run.** It contacts no OpenJournal server and sends nothing to Immich:

   ```sh
   IMMICH_API_KEY="$(security find-generic-password -s immich-api-key -w)" \
     Tools/openjournal-migrate/.build/release/openjournal-migrate import --out ~/JournalMatch
   ```

   It prints counts only and writes `import-report.json` in the out folder: the outcome of
   every entry and a line for each item it cannot carry in full. Read the counts. If the import
   cannot run, it says why (for example items still to decide, or a `decisions.json` made for
   another `matches.json`) and what to do; it then contacts nothing.
   `IMMICH_API_KEY` is needed only when you picked photos with "Show more from Immich": the
   import checks that each one is still in Immich (`GET /api/assets/<id>`, read only).
3. **Set up the journal in the app first** (the app makes the journal key and shows the recovery
   key). Then, **make the invite right before the commit run**: `openjournal invite` (in the
   server container). An invite works once and for 24 hours, and the command line with it goes
   to your shell history.
4. **Commit.** The same command, plus `--commit`, the server address and the invite:

   ```sh
   IMMICH_API_KEY="$(security find-generic-password -s immich-api-key -w)" \
     Tools/openjournal-migrate/.build/release/openjournal-migrate import --out ~/JournalMatch \
     --commit --server https://journal.example.org --invite <code>
   ```

   Run it in Terminal: it asks for the **recovery key at a hidden prompt** (what you type does
   not show). It tries again after a typo, at most 3 times. The first commit run pairs this Mac
   with the server as the device **"Mac import"** and keeps the device token in the login
   Keychain (service `OpenJournal import device`), so a rerun needs no invite. It prints a
   count-only line every 50 entries (`Imported 150 of 845`) and every 10 uploads.
5. **Check the journal in the app.**
6. **Clean up, in this order.** First read the last two lines of the commit run.
   - **Only when it says to delete the export folder and the out folder**, delete them: the
     export is your whole journal in plain text and pictures, and the out folder holds the
     titles of your entries. Then revoke **every** device named "Mac import" on the server
     (`openjournal devices`, then `openjournal revoke <id>` for each; the commit run prints the
     id, and a pairing whose answer was lost, for example in a network drop, can leave an extra
     one), and delete the device token
     (`security delete-generic-password -s "OpenJournal import device"`).
   - When it says instead
     `Keep the export folder: N items are stored nowhere else (see import-report.json)`, some
     items of the export are not on the server or in Immich: the items `notInImmich`,
     `duplicateInTrash` (also in the Locked Folder), `undecided`, `attachmentTooLarge` and
     `unknownKind`, and the entries `tooLarge`, `conflict` and `cannotOpen`. Keep the export
     folder, the out folder, and **the device and the token for the next run**: that rerun then
     needs no new invite and makes no new "Mac import" device. Deal with the items (see
     "Uploads"), then run the import again.

Options:

- `--export <folder>`: the extracted export, when `run.json` has none (or another one).
- `--time-zone <IANA id>`: the time zone of the entries (default `America/Sao_Paulo`). An entry
  without a dated photo gets 21:00 of its day in this zone.
- `--immich <url>`: must be the address you gave to `match`. Without it, the address in
  `run.json` is used. The read key goes only to that address, under the same rule as `match`.
- `--upload-unmatched`: upload to Immich the photos and videos it does not have (the "Not in
  Immich" choices and the unmatched items), then link them. A dry run with it counts them.
  See "Uploads".
- `--retry-hidden-duplicates` (with `--commit --upload-unmatched`): see "Uploads".
- `--allow-content-change`: see "Reruns".
- `--accept-restored-server`: see "After a server restore".

The command refuses any other option: no key is ever an option, and nothing secret goes in the
command line or the environment except the read key `IMMICH_API_KEY`, as for `match`. It also
refuses an `--invite` that is not an invite code (8 letters and digits; it never shows the value)
and an `--upload-key-item` that names the device token's item.

### Safety

- A dry run makes no OpenJournal call and no Immich write. Without `--commit` nothing is sent
  anywhere; without `--commit --upload-unmatched` nothing is written to Immich (Immich is only
  read, to check the picks from "Show more from Immich").
- The recovery key, the journal key, the device token and the upload key are never in the
  command line, the environment, a file or the console. The recovery key is typed at a hidden
  prompt (the terminal only, never from a pipe). The read key comes from `IMMICH_API_KEY`, as
  for `match`.
- The device token is kept only in the **login Keychain**. On macOS that is a file-based
  keychain: the item is not synced to iCloud, it is readable while the login keychain is
  unlocked (by this tool, and by apps you allow), and it moves with the keychain file (backups,
  Migration Assistant). Delete it when the import is done (step 6).
- The server address must use `https://` (plain `http://` only for `localhost`, `127.0.0.1` or
  `::1`), as `--immich`. Keys go only to the addresses they belong to.
- `import-report.json` and `import-state.json` are written only to the out folder (folder 700,
  files 600, each write atomic). Only one run at a time can use an out folder: a second run
  refuses while the first holds the lock (`import.lock`).

### What a commit run does

1. It checks everything it can before it contacts the server: the plan, the out folder, that
   the import state (`import-state.json`) belongs to this server, that the export did not change
   (see "Reruns"), and an upload key in the Keychain (`--upload-key-item`). These refusals come
   before pairing, so they spend no invite. A refusal after pairing (no keyring yet, a wrong
   recovery key) keeps the device token in the Keychain, so the rerun needs no new invite.
2. It pairs (first run only), reads the keyring and opens it with the recovery key. A server
   without a keyring gives "Set up the journal in the app first." A revoked device makes it
   delete the token from the Keychain and ask for a new invite.
3. It reads the whole change feed once, then decides each entry:

   | Outcome | When | What is sent |
   |---|---|---|
   | `created` | the server has no entry with its id | the entry (and its audio) |
   | `updated` | the server copy is the import's last version and the input changed | a new revision |
   | `unchanged` | the server copy equals what the import would store | nothing |
   | `uploadedAgain` | the server lost an entry the import stored (for example a restore) | the entry again |
   | `changedInApp` | the server copy was edited in the app (or `import-state.json` was lost: see "Reruns") | nothing: the app's version stays |
   | `deletedInApp` | the entry was deleted in the app | nothing: it stays deleted |
   | `cannotOpen` | the server copy does not open with the journal key | nothing |
   | `conflict` | the server refused the revision, or an audio id holds another file | nothing; run again later |
   | `tooLarge` | the sealed entry is over 1 MiB | nothing |

4. It saves `import-state.json` after every upload and every entry. A rerun (after a network
   error, Ctrl-C or a crash) continues safely: it never stores an entry twice and never
   overwrites an entry you changed in the app. It does not upload again a file that the state
   records. A file can still be sent to Immich again: after a crash between its upload and the
   state save, for a duplicate in the Locked Folder (see "Uploads"), and for a duplicate purged
   from the trash. Immich deduplicates, so it never stores a file twice: the second upload gets
   the asset of the first.

The report lists the items that are not carried in full:

| Item | Meaning |
|---|---|
| `undecided` | A review item without a choice (with `--allow-undecided`): imported without a link. |
| `notInImmich` | Not in Immich and not uploaded: imported without a link (see "Uploads"). |
| `uploaded` | Uploaded by the import, then linked. |
| `duplicateInTrash` | Immich has it in its trash or Locked Folder: not linked (see "Uploads"). |
| `omitted` | Left out by your choice. |
| `duplicateLink`, `duplicateAssetId` | A second link to one Immich asset, or a second item with one id, in one entry: left out. |
| `mapWithoutPlaces`, `badCoordinates` | A map without a usable place. |
| `noDetails` | A workout, activity, music, contact or mood without readable details: no extra. |
| `unknownKind` | An item the import cannot carry (for example a link). |
| `missingFile`, `attachmentTooLarge`, `attachmentChanged` | An audio item that is not stored. |

**Do not edit imported entries in the app while an import runs.** An edit made during the run
can come back as a conflict copy. After the run, edit freely: a rerun keeps the app's version.

The console shows counts and fixed messages only: never titles, text, file names, Immich ids,
server addresses, tokens or keys. The details are in `import-report.json`, in the out folder
only (permissions 600).

### Reruns

A rerun is safe when it reads the same inputs as the run before it:

- **Import from one export only.** Every run must read the same extracted export. A new Apple
  Journal export can name the entry files differently, and a new name gives a new entry id: the
  entries would be imported a second time, next to the first ones (duplicates).
- **Give the same `--server` address on every rerun.** The import state belongs to that address;
  a run with another one (also another name for the same server) refuses.
- **Never rerun the import after the journal key changed** (a keyring reset and a new journal in
  the app). The ids come from the journal key: a rerun would store every entry again under new
  ids, next to the old entries, which no longer open.
- **Never delete `import-state.json`** while the import is not done. Without it, the import
  cannot tell its own version of an entry with uploaded links from an app edit: such entries
  show `changedInApp` on every rerun and are never updated again (nothing is overwritten). The
  summary says it: `changedInApp` "may also mean the state file was lost".
- **A plain rerun must show `updated: 0` in its dry run.** A plain rerun has the same export,
  `matches.json`, `decisions.json` and time zone as the last commit run. The import checks it:
  when an entry would change although these are the inputs of its last import, or when the
  export has more parse issues than at the last commit run (for example a missing media file),
  the run refuses (the dry run too) and lists `contentChanged` or `exportIssuesGrew`. It means
  that the export is not the complete one of the last run: give that one (`--export`). Only when
  the change is wanted (for example a new version of the tool), add `--allow-content-change`.
  After a changed choice in `review`, another `--time-zone`, or new uploads, `updated` is
  expected and the run does not refuse.

### Ids and the `source` mark

Each imported entry has `source` `apple-journal:<entry file>` (for example
`apple-journal:Entries/2026-03-02_River_walk.html`); the app shows it as Imported. Entry and
attachment ids are not random: they are derived from the journal key and the entry file (and
the asset id, for an attachment), with HMAC-SHA256 under a key that HKDF derives from the journal
key (see "Imported entries" in `spec/FORMAT.md`). So the same entry always gets the same id: a
lost `import-state.json` or a crash can never make a duplicate, and the server cannot guess an
id from a date.

Photos and videos are links to Immich (no copy). Maps become places, workouts, activities,
music, contacts and states of mind become extras (one line of text), audio becomes an encrypted
attachment. Every entry and attachment is encrypted on this Mac before it is sent.

### Uploads

`--commit --upload-unmatched` uploads the media Immich does not have, then links them. It is
the only Immich write of the tool. The upload key needs the **`asset.upload` and `asset.read`**
permissions (`asset.read` to check a duplicate), and it must belong to the **same Immich user**
as the key the app uses: an asset of another user does not open in the app. Give it at the
hidden prompt, or keep it in the Keychain and name the item (read before pairing):

```sh
security add-generic-password -s immich-upload-key -a "$USER" -w
... import ... --commit --server <url> --upload-unmatched --upload-key-item immich-upload-key
```

Each upload sends the export file under its own file name (a UUID), with the capture date and no
device fields. The request's User-Agent is the macOS default, which names the tool
(`openjournal-migrate`); Immich does not store it. Before it is sent, the file is copied into
the temp folder (mode 600) and the copy is removed right after: keep **free space for one copy of
the largest video**. Copies that a killed run left there are removed at the start of the next
commit run.

Immich answers a file it already has with that asset (a duplicate): the entry links it, and
Immich keeps one copy. When that asset is **in the Immich trash or Locked Folder**, it is not
linked (and not restored or moved); the report lists it as `duplicateInTrash`. Restore it from
the trash, or move it out of the Locked Folder, then run the import again with
`--upload-unmatched` to link it. (If you empty the trash instead, the rerun uploads the file
again.) A duplicate in the Locked Folder is only looked up on a rerun, never uploaded again. If
you deleted it there and emptied the trash, the lookup cannot tell: run once with
`--retry-hidden-duplicates` (and `--commit --upload-unmatched`). The import then uploads the
file again and links the new asset (or notes it again, when Immich still has it in the Locked
Folder).

Until then, **keep the export folder**: for `notInImmich` and `duplicateInTrash` items, the
export holds the only copy that the journal can reach. The commit run's last line says how many
items are stored nowhere else.

### After a server restore

The import notes the server's feed id. If the server was restored from a backup (or reset)
since the last commit run, a commit run stops before any write: an app that has not yet synced
with the restored server may hold edits or deletions the server does not have, and a write now
could bring a deleted entry back or turn an edit into a conflict copy. Open the app on **every**
device and let it sync. **Only after every app has synced with the restored server**, run again
with `--accept-restored-server`.

### Exit codes

0: done. 2: a usage problem (an option, or no terminal for the hidden prompt). 1: anything
else, with a fixed message; a rerun is safe.

## Places from Google location history

`places` adds places to the journal entries that have none, from the visits of your Google Maps
Timeline (your location history). It runs in two steps, as `import` does: a **dry run** (the
default), which changes nothing and only counts, and a **commit run** (`--commit`), which adds the
places. Both steps read the journal, so both need this Mac paired with the server (the first run
pairs it) and ask for the recovery key.

### Export the Timeline from Google Maps

Google Maps keeps the Timeline on the phone, so Google Takeout does not have it. Export it from the
Google Maps app on the phone that records it (Google Maps Help, "Export your Timeline data"):

- **iPhone:** in Google Maps, tap your profile picture, then **Settings** → **Location &
  Privacy** → **Export Timeline data**. In the share sheet, tap **Save to Files**, choose a
  folder, and tap **Save**. (Some versions of the app have it under **Settings** →
  **Personal content**.)
- **Android:** open the **Settings** app (not Google Maps), then **Location** → **Location
  services** → **Timeline** → **Export Timeline data**. Tap **Continue**, choose a folder, and
  tap **Save**.

The file is a JSON file (for example `location-history.json`; the name can differ). Move it to
this Mac (for example with AirDrop) into a local folder, not a synced one: **the file can hold
years of your locations**. Both formats (iPhone and Android) are read. Give `--timeline` once per
file, for example one export from each phone; a visit that is in two files counts once. Delete
the files when you are done: the tool never does.

### The procedure

1. **Build:** `swift build -c release --package-path Tools/openjournal-migrate`.
2. **Make an invite** right before the first run: `openjournal invite` (in the server
   container). An invite works once and for 24 hours.
3. **Dry run.** Run it in Terminal:

   ```sh
   Tools/openjournal-migrate/.build/release/openjournal-migrate places \
     --timeline ~/Timeline/location-history.json \
     --server https://journal.example.org --invite <code>
   ```

   It pairs this Mac with the server as the device **"Mac places"** (first run only) and keeps
   the device token in the login Keychain (service `OpenJournal places device`), so the commit
   run needs no invite. Then it asks for the **recovery key at a hidden prompt** (what you type
   does not show; at most 3 tries).
4. **Read the counts.** The Timeline line counts the visits it keeps and the ones it drops. The
   journal lines count the entries that have places (they stay as they are), the entries to
   change and the places to add, the entries with no visit on their day, and the names: how many
   come from your journal and how many need Apple (and how many requests that makes).
5. **Commit.** The same command, plus `--commit` (the `--invite` is not needed again):

   ```sh
   Tools/openjournal-migrate/.build/release/openjournal-migrate places \
     --timeline ~/Timeline/location-history.json \
     --server https://journal.example.org --commit
   ```

   It asks Apple for the names, at most 1 request a second, so a long history can take some
   minutes; it prints a count every 50 places (`Named 150 of 420 places`). Then it adds the
   places and prints what happened to each entry.
6. **Check the places in the app.**
7. **Clean up.** A commit run that ends well ends with "Check the places in the app. Then
   revoke…". Only after a commit run that ends with that line, clean up: revoke the device
   "Mac places" on the server (`openjournal devices`, then `openjournal revoke <id>`; the first
   run prints the id) and delete the device token:
   `security delete-generic-password -s "OpenJournal places device"`.
   Any other last line means a rerun: keep the device and the token, and see "Reruns and
   conflict copies".

The command refuses any other option: no key is ever an option, and nothing secret goes in the
command line or the environment. It also refuses an `--invite` that is not an invite code (8
letters and digits; it never shows the value).

### What it changes

- **The visits.** A visit counts when it is at least 20 minutes long and has a probability of
  0.5 or more (the visit's own probability; without one, its top candidate's; without both, it
  does not count). Other Timeline items (routes, activities) are not used.
- **The day.** An entry's journal day runs from 05:00 to 05:00 the next day, in the entry's time
  zone. A visit belongs to the day when it overlaps that window; the
  overlap can be shorter than 20 minutes. A visit across 05:00 belongs to both days.
- **Only entries without places change, and only their places.** An entry that has at least one
  place stays as it is. The text, the title, the photos and videos,
  the day, the time zone, `createdAt` and `source` stay the same; `updatedAt` becomes the time of
  the change, as for any edit. A day with no visit gets no place.
- **The places.** Visits within 150 m of each other become one place. An entry gets at most 5
  places: the 5 where you spent the most time that day, in time order. Each place has the
  visit's coordinates and the source `migration`.
- **The names**, first match wins: (1) the name and address of a named place of your journal
  within 150 m (your own names; "Place" and "Visited place" do not count); (2) Apple reverse
  geocoding on this Mac, at most 1 request a second (a point within 150 m of a point already
  looked up in the run takes that answer); (3) "Home" or "Work" when Google labels the place so;
  (4) "Visited place".
- **Apple not answering.** A failed request is tried again after 10 s, 60 s and 5 minutes. When
  it still fails, the run stops before any change and sends nothing: no place ever gets a
  fallback name because of the network.
- **Edits in the app during the run.** Right before the changes, the command reads the journal
  again. An entry that got places in the app meanwhile, moved to another day or time zone, or
  was deleted, is left alone. An entry this journal key cannot open (or whose newer version it
  cannot open) is left alone too.

### Safety

- The Timeline files are only read: never written, copied or sent anywhere. Their content stays
  in memory. The tool never changes, moves or deletes the Timeline files.
- The coordinates of a place go only to Apple's reverse geocoder (as for the map tiles of the
  app), only with `--commit`, and only for places without a name from your journal. A dry run
  sends nothing to Apple. The OpenJournal server gets only the encrypted entries.
- The recovery key, the journal key and the device token are never in the command line, the
  environment, a file or the console. The recovery key is typed at a hidden prompt (the terminal
  only, never from a pipe).
- The device token is kept only in the login Keychain, as for `import` (see "Import", Safety):
  not synced to iCloud, readable while the login keychain is unlocked, and it moves with the
  keychain file. Delete it when you are done (step 7).
- The server address must use `https://` (plain `http://` only for `localhost`, `127.0.0.1` or
  `::1`).
- The only files the command writes are in the folder `openjournal-places` in the temporary
  folder of this Mac (folder 700): the lock `places.lock` (one run at a time; a second run
  refuses) and Core's sealed store, which holds only encrypted entries, as on the phone. The
  store is deleted at the end of every run, and at the start of the next run after a run that
  was killed.
- A dry run's pull goes through a read-only connection: it cannot write to the server.
- The console shows counts and fixed messages only: never titles, text, days, coordinates, place
  names or addresses, place ids, file paths, tokens or keys. Only the device id that the server
  gives at pairing is shown.

### Reruns and conflict copies

- **A rerun is safe.** It skips every entry that has places, so it adds places only to the
  entries that still have none. Give the same `--server` address on every run: the device token
  belongs to that address.
- **Conflict copies.** When the app saves an entry while the command sends its new places, the
  server keeps the app's version, and the places go to a conflict copy: a second entry with the
  entry's earlier text and the new places. Delete that extra copy (the one with the new places) in the app,
  then run the same command again: the entry gets its places.
- **The last line** says what to do. "Check the places in the app. Then revoke…" comes only
  after a commit run that ended well: the run is done, clean up (step 7). "N entries did not get
  their places" means some entries were left alone (see the counts above it): keep the device
  and the token, and run again.
- **After an error or a restore, the device and the token stay for the rerun.** A run that stops
  with an error after pairing (for example a wrong recovery key, or Apple or the network not
  answering before the push) ends with "The device token stays in the Keychain … for a rerun." A
  push that stops part way ends with "N entries did not get their places" and "The push stopped:
  …": keep the device and the token, and run again. When the server was restored from a backup
  during a commit run, the run says so ("… then run the same command again"), and its last line
  is "The device token stays in the Keychain … for a rerun." That line also says how to clean up
  if you stop instead (revoke the device and delete the token); a run after that needs a new
  invite.

### Exit codes

0: the run ended (also when some entries were left alone: the last line says so). 2: a usage
problem (an option, or no terminal for the hidden prompt). 1: anything else, with a fixed
message; a rerun is safe.

## Output

In the `--out` folder:

| File | What it is |
|---|---|
| `report.html` | An overview of every match. Open it in a browser; it loads nothing from the network. |
| `matches.json` | One result per journal asset, with the matcher version and thresholds of the run (see below). |
| `decisions.json` | Your choices. `review` writes it at every click; from `report.html`, the browser saves it to your downloads and you move it here. |
| `parse-issues.json` | Problems found while reading the export, for example an asset without an id (`emptyAssetId`) or two assets with the same id in one entry (`duplicateAssetId`; only the first is matched). |
| `run.json` | The Immich server address this folder belongs to (no key), the matcher version and thresholds of the last run, and its export folder. |
| `thumbs/` | Small pictures for `report.html`. |
| `cache/` | Immich thumbnails and Vision feature prints, so a rerun downloads nothing twice. `cache/missing.json` lists assets whose thumbnail Immich does not have; delete it to ask again. `cache/review/` (journal photos, at most 1200 px) and `cache/preview/` (Immich previews) hold the pictures of `review`. |
| `import-report.json` | The last `import` run: the outcome of every entry, the items it could not carry in full, and counts (mode 600). |
| `import-state.json` | What commit runs stored: entry ids, revisions and change hashes, the Immich ids of uploads, and the inputs of the last run (mode 600). Never delete it while the import is not done (see "Reruns"). |
| `import.lock` | An empty file: the lock that keeps a second import run out of the folder while one runs. |

`matches.json` looks like this (values shortened):

```json
{
  "schema": 1,
  "matcherVersion": 4,
  "config": { "acceptDistance": 0.62, "reviewDistance": 0.85, "pictureReviewAbove": 0.5,
              "loneTimeAcceptDistance": 0.75, "timeTolerance": 2, "aspectTolerance": 0.03,
              "dayRadius": 1 },
  "reportId": "…",
  "results": [
    { "entryFile": "Entries/…", "assetId": "…", "file": "Resources/….heic",
      "status": "matched", "immichAssetId": "…", "method": "time", "distance": 0.41,
      "timeDiff": 0, "candidates": [], "retry": false,
      "immichLocalDateTime": "2026-03-02T23:40:12.000Z" }
  ]
}
```

`status` is `matched`, `review`, `unmatched` or `skipped`. `method` is `time`,
`timeAndPicture`, `timeShifted`, `timeShiftedAndPicture` (the same at a whole-hour time zone
shift) or `picture`; the import treats every `matched` result the same, whatever the method. `candidates` holds up to 5 Immich ids: the choices of a review
item, or the other assets a match could be corrected to. `distance` and `timeDiff` (seconds
between the two capture times) belong to the matched asset, or to the first candidate of a
review item. `suggested` is the candidate the review page selects first. `immichLocalDateTime`
is the Immich local time of the matched or suggested asset (its first 10 characters are the
photo's day). `retry` is true when a rerun may change the result. `reportId` is set when the
report is built.

On `report.html`, an overview of every item (for the uncertain ones alone, use `review`):

- **Check** lists the automatic matches most worth a look: matches by picture alone, and time
  matches (exact or shifted) whose pictures differ more than usual.
- **Review only** lists the items to decide: pick the matching picture, "Not in Immich", or
  "Leave out". An item with a suggestion starts with it selected.
- An automatic match that is wrong can be corrected: open **Wrong match or leave out** under it.
- Every item can be left out: the import then neither links nor uploads it.

The page keeps your choices in the browser as you make them, so closing it loses nothing.
Press **Save decisions** when you are done: the browser downloads `decisions.json` (schema 1).
**Move it next to `matches.json`** in the out folder; `review` and the import step read it there.

`review` writes schema 2, which adds the days:

```json
{
  "schema": 2,
  "matches": "<SHA-256 of matches.json>",
  "media": [
    { "kind": "review", "assetId": "…", "entryFile": "Entries/…", "immichAssetId": "…" },
    { "kind": "review", "assetId": "…", "entryFile": "Entries/…", "immichAssetId": null },
    { "kind": "omit", "assetId": "…", "entryFile": "Entries/…", "immichAssetId": null }
  ],
  "days": [
    { "entryFile": "Entries/2026-03-03_….html", "from": "2026-03-03", "to": "2026-03-02" },
    { "entryFile": "Entries/2026-03-05_….html", "from": "2026-03-05", "to": "2026-03-05" }
  ]
}
```

`kind` is `review` for a review item, `override` for a corrected match (from the report) and
`omit` for an item left out. `immichAssetId` is `null` for "Not in Immich" (and for `omit`).
A pick from "Show more from Immich" also has `"picked": "search"` (other choices leave it out):
its `immichAssetId` is not among the result's `candidates`, and the import (plan 3b) must link it
all the same. After a new `match` run it is kept while the item is still in review.
A day with `to` equal to `from` is "Keep". Schema 1 (from the report) has `decisions` instead of
`media`, and no days. `matches` ties the file to the `matches.json` the choices were made for.

Each run builds a new page with a new report id, and the choices kept in the browser belong to
one page. Before you run the tool again, save your decisions; then press **Load decisions** on
the new page and pick the saved file. The page applies the choices that still fit and says
when the file came from another report.

## Limits

- Built for and tuned on one real journal; other exports may need changes.
- A photo that was edited, cropped or screenshotted may look different enough to go to review.
- The picture thresholds (`MatcherConfig`: accept 0.62, review 0.85, picture-only review above
  0.50, lone time match 0.75) were tuned on one journal; check a run's report (start with
  **Check**) before you trust the automatic matches.
- Day fixes use the days as they are before any fix: a move that only becomes possible after
  another entry moves is not proposed.

## License

MIT, like the rest of OpenJournal. See `LICENSE` at the top of the repository.
