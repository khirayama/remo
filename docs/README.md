# Remo ドキュメント

`docs/` は設計・仕様・運用手順を置く場所。各アプリの起動方法やビルド設定は `apps/<app>/README.md` に置く。

## 設計・仕様

- [architecture.md](./architecture.md) — 記録から Timeline までの流れ、データの保存先、同期、プラットフォームごとの記録
- [corrections.md](./corrections.md) — 補正・統合・場所名の規則と同期
- [device-clock.md](./device-clock.md) — 端末の時計がずれたときの記録時刻の求め方
- [mcp.md](./mcp.md) — 外部 API（MCP）、トークン、ツール

## 運用

- [release.md](./release.md) — Web・API・Android・iOS のリリース手順と版ごとの注意
