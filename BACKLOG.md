# Backlog

改善案と残存課題。仕様変更を伴うものは、実装せずにここへ記録する。

## 仕様の確認が必要

- **保存上限に達したときの「最終バックアップ」時刻。** Web は更新しないが、Android/iOS は写真待ちと同じく更新する（`App.tsx`、`BackupWorker.kt`、`ContentView.swift`）。どちらかに揃える。

## 残存するバグ・堅牢性

- **Android/iOS: 自動配置した写真の位置補正画面が「撮影時の位置」と出る。** iOS は表示用（自動配置済み）の記録を編集画面に渡し、Android の `locationSourceLabel` は `locationSource` しか見ない（`ContentView.swift` の `onEditPhoto`、`PhotoScreens.kt`）。Web と同じく保存済みの記録を渡す。
- **Android/iOS: 全削除と同時に走る同期で記録が戻りうる。** 削除前に取得したダウンロードのページが削除後に適用されると記録が復活する（`LifeEventSync.swift`、`BackupWorker.kt`）。全削除で同期を止めるか、世代で適用を捨てる。
- **Android: ライブラリ変更後の前景復帰でスキャンが 2 回走る。** ContentObserver の通知で `reportedChanges` が増え、最初のスキャンの印と食い違う（`PhotoLibrary.kt`、`MainActivity.kt`）。
- **API: R2 後始末に残る小さな窓。** 一覧取得後の `photo_preview` 確認から削除までの数 ms に再アップロードが記録されると消える。R2 の `uploaded` が Worker の削除時刻以後になる時計ずれでは、画像が残ったまま後始末が完了する。落とした画像は次の cron（最大約 1 時間）までは digest 指定の GET で本人が取得できる（`photos.ts`）。

## 未検証

- **iOS: 背景更新でのプレビュー送信と、実行中のタイムゾーン変更。** シミュレーターの lldb がアタッチできず（Mac の開発者モードが無効）、確認できていない。実機で確かめる。
- **Android/iOS: 写真の取り込み中に全削除した場合の破棄。** 世代の比較はコード上のみで、競合は再現していない。
- **Web: 日付入力のネイティブのピッカー。** headless Chrome でキーボード入力は確認済み。Safari・Firefox・タッチ端末のピッカー表示は未確認。

## デプロイ時の注意

- マイグレーション `0026_photo_cleanup_scope.sql`（列の追加のみ）を先に適用する。旧 Worker の `photo_cleanup` への書き込みとは互換。
- 新しいレート制限 `MCP_AUTH_RATE_LIMITER`（本番 namespace 1004、3,000 回/分/IP）が必要。本番で binding が無いと MCP は 503 を返す。
- Android は DB を v7、iOS は v5 に上げる（場所・補正の拒否印）。どちらも列の追加のみ。
