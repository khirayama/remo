# Backlog

改善案と残存課題。仕様変更を伴うものは、実装せずにここへ記録する。

## 仕様の確認が必要

- **全削除後の写真の再取り込み（Android/iOS）。** すべて削除しても、次の前景復帰で写真ライブラリのスキャンが記録を作り直す（`MainActivity.kt` の `refreshPhotos`/`indexPhotos`、`ContentView.swift` の `willEnterForeground`）。ダイアログは「位置と写真の記録をすべて削除」と約束している。削除時刻より前の写真を再取り込みしない印を残すか、文言を変えるかを決める。iOS は実行中の走査を無効化する世代番号も必要。
- **Web の日付選択のアクセシビリティ。** `DayHeader` と `DateField` は 1px の `aria-hidden` な `input[type=date]` を使い、`showPicker` が使えない環境ではキーボードから日付を入力できない（`App.tsx` の該当箇所、`global.css`）。ネイティブの date input を可視かつフォーカス可能にする。
- **自動配置した写真位置の表示。** 写真ビューアは推定座標をそのまま表示する。編集画面は保存済みの記録を使うよう修正済みだが、ビューアにも「位置ログから推定」と添えるか決める。
- **ネイティブの 507 `storage_limit`。** 場所・補正の上限に達すると「オフライン」と表示され、写真プレビューの送信も止まる（`BackupWorker.kt`、`LifeEventSync.swift`）。「保存上限に達しました」として、その種別だけ次回に回す仕様にする。

## 残存するバグ・堅牢性

- **Android/iOS: 拒否された場所・補正の件数が次の同期で消える。** 件数は同期 1 回分だけ数え、次の同期で 0 に戻る（`BackupWorker.kt` の `rejectedExtras`、`LifeEventSync.swift` の `refusedItems`）。Web は拒否された版を記録して、変更されるまで数え続ける（`timeline-db.ts` の `rj`）。ネイティブも同じように保存する。
- **API: R2 と Worker の時計のずれ。** 全削除とプレビュー差し替えの後始末は Worker の時刻（`before_ms`）と R2 の `uploaded` を比べる。削除の直後数ミリ秒以内に再アップロードした画像は消えうる（`photos.ts`）。
- **API: プレビュー差し替えの即時削除の競合（既存）。** 一覧更新の直後にその場で R2 を消すため、同じ digest を並行して再アップロードすると消えうる（`photos.ts`）。

## 未検証

- **Android: 写真ライブラリの再走査を変化時だけにした変更。** 単体テストとビルドは通ったが、エミュレーターで写真を追加して取り込まれるかは確認できていない（`PhotoLibrary.kt` の `librarySignature`/`needsScan`）。
- **iOS: 背景更新でのプレビュー送信、実機のタイムゾーン変更。** シミュレーターと実機での確認が残る。タイムゾーンが変わると `.id(timeRevision)` で画面を作り直すため、スクロール位置が先頭に戻る。
- **Web: 拒否された場所・補正の件数表示。** 単体テストのみ。新しい API と組み合わせた画面上の確認が残る。

## デプロイ時の注意

- マイグレーション `0026_photo_cleanup_scope.sql`（列の追加のみ）を先に適用する。旧 Worker の `photo_cleanup` への書き込みとは互換。
- 新しいレート制限 `MCP_AUTH_RATE_LIMITER`（本番 namespace 1004、3,000 回/分/IP）が必要。本番で binding が無いと MCP は 503 を返す。
