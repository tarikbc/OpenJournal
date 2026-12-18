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
2. **Picture.** When the time is missing or more than one asset fits, the tool compares the
   pictures with Apple's Vision feature prints (the export file against the Immich thumbnail).
   A match by picture alone is automatic only when the pictures are very close (distance 0.50 or
   less); a little further, it goes to review with that candidate already selected.
3. **Review.** Anything it is not sure about goes to a review page, where you choose.

Maps, workout routes, contacts and other non-photo items are listed but not matched.

## Safety

- **Immich is only read.** The tool runs day searches (`POST /api/search/metadata`) and
  downloads thumbnails (`GET /api/assets/<id>/thumbnail`). It never uploads, edits or deletes.
  An API key with only the `asset.read` and `asset.view` permissions is enough.
- The API key comes only from the `IMMICH_API_KEY` environment variable. It is never printed
  and never written to a file.
- The tool writes only to the `--out` folder. It prints counts only: no titles, text, file names
  or Immich ids.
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

At the end it prints a summary and the path of the review page. When the summary says that
items failed temporarily (for example the network or Immich was away for a moment), run the
same command again to retry them. Items that could not be compared because Immich has no
thumbnail for a candidate are counted on their own line; a rerun cannot fix those.

When Immich refuses the key (HTTP 401 or 403) during a run, the tool stops and prints "Immich
refused the key. Check the key and run again." The finished groups stay saved.

An out folder belongs to one Immich server: the first run writes the server address (never
the key) to `run.json`, and a run with another address is refused.

## Output

In the `--out` folder:

| File | What it is |
|---|---|
| `report.html` | The review page. Open it in a browser; it loads nothing from the network. |
| `matches.json` | One result per journal asset, with the matcher version and thresholds of the run (see below). |
| `decisions.json` | Your choices from the review page. The browser saves it to your downloads; move it here. |
| `parse-issues.json` | Problems found while reading the export, for example an asset without an id (`emptyAssetId`) or two assets with the same id in one entry (`duplicateAssetId`; only the first is matched). |
| `run.json` | The Immich server address this folder belongs to (no key), and the matcher version and thresholds of the last run. |
| `thumbs/` | Small pictures for the review page. |
| `cache/` | Immich thumbnails and Vision feature prints, so a rerun downloads nothing twice. `cache/missing.json` lists assets whose thumbnail Immich does not have; delete it to ask again. |

`matches.json` looks like this (values shortened):

```json
{
  "schema": 1,
  "matcherVersion": 3,
  "config": { "acceptDistance": 0.62, "reviewDistance": 0.85, "pictureReviewAbove": 0.5,
              "timeTolerance": 2, "aspectTolerance": 0.03, "dayRadius": 1 },
  "reportId": "…",
  "results": [
    { "entryFile": "Entries/…", "assetId": "…", "file": "Resources/….heic",
      "status": "matched", "immichAssetId": "…", "method": "time", "distance": 0.41,
      "timeDiff": 0, "candidates": [], "retry": false }
  ]
}
```

`status` is `matched`, `review`, `unmatched` or `skipped`. `method` is `time`,
`timeAndPicture`, `timeShifted`, `timeShiftedAndPicture` (the same at a whole-hour time zone
shift) or `picture`; the import treats every `matched` result the same, whatever the method. `candidates` holds up to 5 Immich ids: the choices of a review
item, or the other assets a match could be corrected to. `distance` and `timeDiff` (seconds
between the two capture times) belong to the matched asset, or to the first candidate of a
review item. `suggested` is the candidate the review page selects first. `retry` is true when
a rerun may change the result. `reportId` is set when the review page is built.

On the review page:

- **Check** lists the automatic matches most worth a look: matches by picture alone, and time
  matches (exact or shifted) whose pictures differ more than usual.
- **Review only** lists the items to decide: pick the matching picture, "Not in Immich", or
  "Leave out". An item with a suggestion starts with it selected.
- An automatic match that is wrong can be corrected: open **Wrong match or leave out** under it.
- Every item can be left out: the import then neither links nor uploads it.

The page keeps your choices in the browser as you make them, so closing it loses nothing.
Press **Save decisions** when you are done: the browser downloads `decisions.json`. **Move it
next to `matches.json`** in the out folder; the import step reads it there.

```json
{
  "schema": 1,
  "matches": "<SHA-256 of matches.json>",
  "decisions": [
    { "kind": "review", "assetId": "…", "entryFile": "Entries/…", "immichAssetId": "…" },
    { "kind": "override", "assetId": "…", "entryFile": "Entries/…", "immichAssetId": null },
    { "kind": "omit", "assetId": "…", "entryFile": "Entries/…", "immichAssetId": null }
  ]
}
```

`kind` is `review` for a review item, `override` for a corrected match and `omit` for an item
left out. `immichAssetId` is `null` for "Not in Immich" (and for `omit`). `matches` ties the file
to the `matches.json` the page was built from.

Each run builds a new page with a new report id, and the choices kept in the browser belong to
one page. Before you run the tool again, save your decisions; then press **Load decisions** on
the new page and pick the saved file. The page applies the choices that still fit and says
when the file came from another report.

## Limits

- Built for and tuned on one real journal; other exports may need changes.
- A photo that was edited, cropped or screenshotted may look different enough to go to review.
- The picture thresholds (`MatcherConfig`: accept 0.62, review 0.85, picture-only review above
  0.50) were tuned on one journal; check a run's report (start with **Check**) before you trust
  the automatic matches.

## License

MIT, like the rest of OpenJournal. See `LICENSE` at the top of the repository.
