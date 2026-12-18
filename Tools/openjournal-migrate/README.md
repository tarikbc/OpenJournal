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

## Safety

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

Requirements: macOS 15 or later, and Xcode 16 or later (Swift 6).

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
