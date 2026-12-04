# Backlog

改善案と残存課題。仕様変更を伴うものは、実装せずにここへ記録する。

## 仕様の確認が必要

- **全削除後の写真の再取り込み（Android/iOS）。** すべて削除しても、次の前景復帰で写真ライブラリのスキャンが記録を作り直す（`MainActivity.kt` の `refreshPhotos`/`indexPhotos`、`ContentView.swift` の `willEnterForeground`）。ダイアログは「位置と写真の記録をすべて削除」と約束している。削除時刻より前の写真を再取り込みしない印を残すか、文言を変えるかを決める。iOS は実行中の走査を無効化する世代番号も必要。
- **Web の日付選択のアクセシビリティ。** `DayHeader` と `DateField` は 1px の `aria-hidden` な `input[type=date]` を使い、`showPicker` が使えない環境ではキーボードから日付を入力できない（`App.tsx` の該当箇所、`global.css`）。ネイティブの date input を可視かつフォーカス可能にする。
- **自動配置した写真位置の表示。** 写真ビューアは推定座標をそのまま表示する。編集画面は保存済みの記録を使うよう修正済みだが、ビューアにも「位置ログから推定」と添えるか決める。
- **ネイティブの 507 `storage_limit`。** 場所・補正の上限に達すると「オフライン」と表示され、写真プレビューの送信も止まる（`BackupWorker.kt`、`LifeEventSync.swift`）。「保存上限に達しました」として、その種別だけ次回に回す仕様にする。

## 残存するバグ・堅牢性

- **API: 不正な場所・補正が無言で捨てられる。** `PUT /places` と `PUT /corrections` は `accepted` だけを返し、クライアントは送った全件を同期済みにする（`places.ts`、`corrections.ts`、`life-api.ts`）。`/events/batch` と同じ per-item `rejected` を返す。
- **API: R2 の孤児オブジェクト。** プレビュー一覧の更新は D1 の行を先に消してから R2 を消すため、R2 の失敗で画像が到達不能に残る（`photos.ts`）。削除対象を `photo_cleanup` に入れて cron で再試行する。
- **API: 全削除の R2 クリーンアップが遅い。** 写真記録ごとに 1 prefix を積み、cron は毎時 100 件だけ処理する。最大 2 万件で 8 日以上残る（`photos.ts`）。ユーザー単位の prefix と削除時刻でまとめる。
- **API: プレビュー上限の check-then-act。** アップロードと旧データの backfill が上限を原子的に検査していない（`photos.ts`）。件数の増加を条件付き SQL にする。
- **API: 場所の tombstone が無制限。** 生存場所だけを上限に数え、tombstone は 400 日残る。一覧も 4,000 行で切られる（`places.ts`）。
- **API: MCP の場所更新が同一ミリ秒で競合。** `nextUpdatedAt` が同じ値になると、後の書き込みが黙って捨てられる（`mcp.ts`、`places.ts`）。単調な値をサーバー側で決める。
- **API: 全同期のページが上限を超えうる。** chunk 24 行をまとめて返すため、1 ページが 5,000 件を大きく超える（`life-events.ts`）。
- **API: MCP の事前レート制限が NAT を共有する。** 認証前の制限に書込み用の 600 回/分を IP 単位で使う（`mcp.ts`）。同じ回線の複数利用者で予算を分け合うため、MCP 専用の limiter を検討する。
- **Web: 行カードの入れ子の操作要素。** `role="button"` の行の中に写真ボタンと補正ボタンがある（`App.tsx`）。選択用のボタンと入れ子の操作を分ける。
- **Web: 折りたたんだシートの不可視行にフォーカスできる。** モバイル幅でシートを閉じても下の行がタブ順に残る（`App.tsx`、`global.css`）。`inert` を使う。
- **Android: DB 例外でアプリが落ちる。** `reload`、`rejectedCount`、場所・補正の書き込みが例外を握っていない（`MainActivity.kt`、`LogStore.kt`）。iOS の `storageAvailable` と同じ表示に寄せる。
- **iOS: タイムゾーンが起動時のまま。** `RemoFormat.calendar` と各 `DateFormatter` が `TimeZone.current` を固定する（`RemoStyle.swift`）。`autoupdatingCurrent` と変更通知に追従する。Android の `dayRange` も同じ（`MainActivity.kt`）。
- **iOS: バックグラウンドで写真プレビューを送らない。** `RemoApp.swift` の `runBackup` はイベントだけ同期する。前景と同じ `PhotoBackup.uploadPending` を呼ぶ。
- **iOS: クラウドのプレビュー ID を毎回問い合わせる。** `PhotoBackup.remoteThumbnail` が毎回 `remoteIDs` を読む（Android は `digestLists` をキャッシュしている）。端末ごとの上限付きキャッシュを持つ。
- **Android/iOS: 前景復帰のたびに写真ライブラリを二重に走査する。** 変更監視があるのに毎回全件を読み直す（`MainActivity.kt`、`ContentView.swift`、`PhotoTimelineIndexer.swift`）。
