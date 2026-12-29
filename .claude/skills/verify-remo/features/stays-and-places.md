# 滞在した場所・訪問履歴・場所名

## Sub-features

- 1日の「滞在した場所」: その日の滞在を 100m 以内でまとめ、訪問回数順に並べる
- 「すべて」モード: 全期間の滞在場所を地図と一覧で表示。期間タブ（`全期間` / `1年` / `30日`）で絞る
- 訪問履歴: 場所ごとの訪問回数・日数・合計時間と、日ごとの滞在時刻。日付を選ぶとその日のタイムラインへ移動
- 場所に名前を付ける（例「自宅」）と座標の代わりに表示。範囲（50/100/200/300m）の変更
- 近くの場所をまとめる（統合）。名前のない場所は基準点として追加、名前のある場所は統合して非表示

## How to get to it (user POV)

地図上の `日ごと` / `すべて` で切り替え、`すべて` ではシートに「滞在した場所」が並ぶ。行をタップすると「訪問履歴」が開き、右上の鉛筆（`場所に名前を付ける`）から名前を付けられる。1日のシート下部の「滞在した場所」を開いても同じ履歴へ行ける。

## Driving it with drive.mjs

10-13 のフィクスチャを入れた状態から:

```bash
D=.claude/skills/verify-remo/helpers/drive
$D click-text 'すべて'
$D wait-for '.stay-place-row'
$D eval 'document.querySelector("section.timeline-sheet").getAttribute("aria-label")'  # "滞在した場所"
$D eval 'document.querySelectorAll(".stay-place-row").length'                          # 1
$D click '.stay-place-row'
$D wait-for '[aria-label="訪問履歴"]'
$D eval 'document.querySelector("[aria-label=\"訪問履歴\"]").innerText'
# "…2回\n1日\n合計1時間13分…"
$D click '[aria-label="場所に名前を付ける"]'
$D wait-for '.text-field input'
$D type '.text-field input' '自宅'
$D click-text '保存'
$D eval 'document.querySelector(".stay-place-row").innerText'    # 先頭に「自宅」
```

期間の絞り込みは `[aria-label="期間"] [role="radio"]` の `全期間` / `1年` / `30日`。

## Gotchas

- `すべて` の集計は背景で進む。`.stay-place-row` が出るまで待つ（集計中は `過去の記録を集計しています…`）。
- 名前を付けるとグループ id が `place:` から `named:` に変わる。開いていた履歴は座標で追随するが、行のハンドルを取り直すこと。
- 名前を付けた後、鉛筆の aria-label は `場所の名前を変更` に変わる。
- 統合は `近くの場所をまとめる` から。1km 以内の候補だけが出る。
- 未ログインでも名前・履歴は IndexedDB に保存される（クラウド同期はログイン時のみ）。
