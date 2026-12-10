# JSONインポート・エクスポート

## Sub-features

- インポート: 端末・他アプリが書き出した JSON（位置・写真メタデータ・補正・場所名）を今のローカルデータへ追加
- エクスポート: 開始日・終了日を指定し、位置と写真のメタデータを JSON で書き出す（画像本体は含まない）
- インポート後の状態表示: `N件の記録を読み込みました`、最新日へ移動
- ログイン不要で動作（オフライン優先）

## How to get to it (user POV)

歯車 → `設定` → 「データ」→ `JSONをインポート`（ファイル選択）／`JSONをエクスポート`（期間ダイアログ → `書き出す`）。

## Driving it with drive.mjs

Import（隠し input なので `upload` で直接渡す）:

```bash
D=.claude/skills/verify-remo/helpers/drive
$D click '[aria-label="設定"]'
$D wait-for '.settings-screen'
$D upload 'input[aria-label="JSONをインポート"]' shared/fixtures/timeline/remo-timeline-2026-10-13.sample.json
$D wait-text '件の記録を読み込みました'
$D count remo-timeline events          # フィクスチャの位置サンプル数（10-13 は 434）
```

Export（ダイアログの件数が証明）:

```bash
$D click '[aria-label="設定"]'
$D wait-for '.settings-screen'
$D click-text 'JSONをエクスポート'
$D eval '[...document.querySelectorAll("[role=\"dialog\"]")].at(-1).innerText'
# "JSONをエクスポート\n開始日\n…\n位置 621件 · 写真と動画 4件\n…"
```

期間は既定で選択日（1日）。`開始日` / `終了日` の日付フィールドは日付表示に重ねた `input[type="date"]`（キーボードのときだけ見える）を React が制御しているので、値の書き換えは `.day-title input`/`.date-field input` にネイティブ setter で値を入れ `input` イベントを送るか、`前の日`/`次の日` で日付を動かしてから開く。

## Gotchas

- **ダウンロードは CDP ヘルパーが取得しない**。`書き出す` の成果物を証明するには、ダイアログの `位置 N件 · 写真と動画 M件` を使う。ファイル自体が必要なら `drive.mjs` に `Browser.setDownloadBehavior` を足す。
- ダイアログは設定画面（これも `role="dialog"`）の上に重なる。最後の `[role="dialog"]` を読む。
- インポートは追加であって置換ではない。同じファイルを二度入れると重複する。きれいな基準が要るときはスタックを再起動する。
- インポート中は設定画面が閉じ、トーストで件数が出る。`wait-text` はこの文言を待つのが確実。
- インポートは最新日へ移動する。エクスポートの既定期間もその日になる。
