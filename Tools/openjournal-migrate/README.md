# openjournal-migrate

A Mac command-line tool that reads an Apple Journal export and finds each of its photos and
videos in your Immich library, so a journal can link to the Immich copy instead of keeping a
second one.

It works in this order for each photo or video of an entry:

1. **Time.** The export keeps the capture time of each photo (in the `Resources/*.json` sidecar).
   An Immich asset taken within 2 seconds, of the same type and shape, is the candidate.
2. **Picture.** When the time is missing or more than one asset fits, the tool compares the
   pictures with Apple's Vision feature prints (the export file against the Immich thumbnail).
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

# 3. Match. Use a new, local folder for --out.
IMMICH_API_KEY=… Tools/openjournal-migrate/.build/release/openjournal-migrate match \
  --export ~/JournalExport \
  --immich https://photos.example.org \
  --out ~/JournalMatch
```

`--export` is the extracted folder (the one with `Entries/` and `Resources/`, or the folder
that holds `AppleJournalEntries/`). `--immich` is the address you open Immich at; it must use
`https://` (plain `http://` only for `localhost`). Add `--limit 20` to try the first 20 entries.

A full journal can take hours. While the tool runs, the Mac does not go to idle sleep (keep a
laptop open and plugged in). The tool saves its results after each group of about 40 entries.
Press Ctrl-C to stop; run the same command again to continue where it stopped. Results and
downloads from earlier runs are reused, and failed comparisons are tried again.

At the end it prints a summary and the path of the review page. When the summary says that
items failed temporarily (for example the network or Immich was away for a moment), run the
same command again to retry them. Missing Immich thumbnails are also counted; a rerun cannot
fix those.

An out folder belongs to one Immich server: the first run writes the server address (never
the key) to `run.json`, and a run with another address is refused.

## Output

In the `--out` folder:

| File | What it is |
|---|---|
| `report.html` | The review page. Open it in a browser; it loads nothing from the network. |
| `matches.json` | One result per journal asset: `matched` (with the Immich id, the method, the picture distance and up to 5 other candidates), `review` (with up to 5 candidates), `unmatched` or `skipped`. |
| `parse-issues.json` | Problems found while reading the export. |
| `run.json` | The Immich server address this folder belongs to (no key). |
| `thumbs/` | Small pictures for the review page. |
| `cache/` | Immich thumbnails and Vision feature prints, so a rerun downloads nothing twice. `cache/missing.json` lists assets whose thumbnail Immich does not have; delete it to ask again. |

On the review page, filter to the review items, pick the matching picture (or "Not in
Immich") for each one, and press **Save decisions**. An automatic match that is wrong can be
corrected too: open **Wrong match** under it and pick another candidate or "Not in Immich".
The browser downloads `decisions.json`:

```json
[
  { "kind": "review", "assetId": "…", "entryFile": "Entries/…", "immichAssetId": "…" },
  { "kind": "override", "assetId": "…", "entryFile": "Entries/…", "immichAssetId": null }
]
```

`kind` is `review` for a review item and `override` for a corrected match. `immichAssetId` is
`null` for "Not in Immich". The import step reads this file next to `matches.json`.

## Limits

- Built for and tuned on one real journal; other exports may need changes.
- A photo that was edited, cropped or screenshotted may look different enough to go to review.
- The picture thresholds (`MatcherConfig`: accept 0.62, review 0.85) were tuned on one journal;
  check a run's report before you trust the automatic matches.

## License

MIT, like the rest of OpenJournal. See `LICENSE` at the top of the repository.
