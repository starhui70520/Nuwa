# Offline browser search stress test

Build the production Web app into `chat-demo/dist` and use a local Chromium installation and an existing `playwright-core` package. Run from `chat-demo` with Node.js.

```sh
node tests/manual/search-browser.cjs
```

The test opens a new temporary Chromium profile, intercepts browser requests locally, and seeds the app's IndexedDB directly in small transactions. It closes the browser and compares every stored row with its synthetic source after reopening. Each of 300,000 conversations contains a question and an answer. This tests search and persistence independently of archive import.

The output reports title lookups, first visible results, opening each conversation, total scan time, sampled JS heap use, and rapid query changes. A common body match must appear before the full scan finishes. The test checks the first result's identity across the scan and fails on visible stale matches or a premature empty state. Heap measurements are Chromium sampling estimates. Timings vary with hardware and browser cache.

| Optional environment variable | Purpose |
| --- | --- |
| `PLAYWRIGHT_CORE` | Path to a local Playwright Core package if Node cannot resolve it by name |
| `CHAT_BROWSER` | Path to a local Chromium executable if Playwright has no installed browser |
| `CHAT_DIST` | Directory containing the production `index.html` and assets |
| `CHAT_TEMP` | Existing directory for the new, isolated profile |
| `CHAT_SESSIONS` | Conversation count from 5000 to 999999, for example 12000 for a quicker check |
| `CHAT_LOW=1` | Exercise the low performance tier with reported 2 GiB device memory, four cores and a constrained V8 heap |

The script prints its new temporary profile path and leaves that profile in place for inspection. It never selects an existing profile. The ordinary `pnpm test` suite does not run this manual stress test.

## Offline archive import and export

Use a production build and a generated 300,000-conversation fixture. The checker understands the Android `android-pairs300k.zip` and `android-archive300k.zip` layouts from `LargeHistoryDeviceTest.kt` and the Swift `swift300k.zip` test layout with titles `Swift 0` through `Swift 299999`. No private chat data or credentials are needed. Large input files are external to this repository.

```sh
node tests/manual/archive-browser.cjs /path/to/android-pairs300k.zip
```

The runner uses the same Chromium, dist, Playwright and temporary directory settings as the search test. It creates a fresh isolated profile and drives the production Settings UI. After import it reopens the profile, compares every IndexedDB session and summary with the fixture, checks that staging is empty and opens a rare body match at the end of the data set. Both the profile and any exported file remain in the new temporary directory. Allow space for that profile and a full download.

| Optional variable | Effect |
| --- | --- |
| `CHAT_SHAPE` | Select `android-pairs`, `android-archive` or `swift` when testing a renamed fixture or a Web round trip |
| `CHAT_LOW=1` | Report two cores and 2 GiB device memory, with a 96 MiB V8 old generation and a 2 MiB semi-space |
| `CHAT_HEAP_MB` | Override the low-tier old generation with 96, 128, 160, 192 or 256 MiB |
| `CHAT_CANCEL=read` or `CHAT_CANCEL=merge` | Close and reopen Settings during import, cancel, check all four tables and retry the same input |
| `CHAT_REPEAT=1` | Require a second import to add zero conversations |
| `CHAT_EXPORT=1` | Save through the download dialog, verify the ZIP64 count, end records and locator, then stream the SHA-256 digest |
| `CHAT_EXPECT_SHA256` | With `CHAT_EXPORT=1`, require the download to match an independently verified Web export of the same fixture |

Reported times are milliseconds and heap samples are bytes. The low tier tests browser code paths and V8 memory pressure on the host. The process can also use native allocations, external buffers, browser Blob storage and disk space.
