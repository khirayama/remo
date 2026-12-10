# Remo feature map

One file per user-facing feature of the web app. Each answers four things: what the feature is, how a user reaches it, how to drive it with `helpers/drive.mjs`, and what observable end state proves it works.

| Feature | File | Proves |
| --- | --- | --- |
| 1日のタイムラインと地図 | [day-timeline.md](day-timeline.md) | A day's records render as map line + ordered rows with the expected summary |
| 滞在した場所・訪問履歴・場所名 | [stays-and-places.md](stays-and-places.md) | Stays group into places, history opens, a place can be named |
| JSONインポート・エクスポート | [json-import-export.md](json-import-export.md) | A fixture lands in IndexedDB and the export dialog counts it |
| 補正（除外・つなげる・滞在ではない） | [corrections.md](corrections.md) | A correction changes the timeline and can be undone |

Seed data: `shared/fixtures/timeline/*.sample.json`, imported through the app's own UI. Expected timelines are the matching `*.expected.json` files; the web, Android and iOS implementations must agree with them. Never weaken a journey to make it pass — if a fixture lacks a precondition, record the failure and the reason here.

A proof that drives one convenient entry point is incomplete when this map lists others. Start with the feature the change touches, then cover the ones that share its data path.
