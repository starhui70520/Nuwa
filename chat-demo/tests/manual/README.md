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
