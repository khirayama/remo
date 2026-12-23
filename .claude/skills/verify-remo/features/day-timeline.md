# 1日のタイムラインと地図

## Sub-features

- 日付の切り替え: 日付タイトル（カレンダー）、`前の日` / `次の日` / `今日`、週の帯（`.week-day`、記録のある日に印）
- 地図: その日の位置サンプルを結ぶ線、滞在の円、現在地。行を選ぶとその範囲へフォーカス
- タイムライン: 時刻順の滞在・移動・写真/動画グループ・睡眠（ログイン中にクラウドから読む）
- 日サマリー: 移動距離、滞在数、写真/動画数、睡眠時間
- 記録のない日: 「この日の記録はありません」と、記録をオンにする案内

## How to get to it (user POV)

アプリを開くと今日の日付で地図とシートが出る。左上の日付（例「10月13日（火）」）をタップ、または `前の日` / `次の日` で移動する。記録は下端（デスクトップでは右側）のシートに時刻順で並ぶ。

## Driving it with drive.mjs

```bash
D=.claude/skills/verify-remo/helpers/drive
$D goto http://localhost:5173
$D click-text 'あとで' || true          # 初回だけ出る記録の案内
$D wait-for '.map-controls'
$D click '[aria-label="設定"]'
$D wait-for '.settings-screen'
$D upload 'input[aria-label="JSONをインポート"]' shared/fixtures/timeline/remo-timeline-2026-10-13.sample.json
$D wait-text '件の記録を読み込みました'
```

インポートはファイル内の最新日を選ぶので、そのまま 10月13日 になる。証明する状態:

```bash
$D eval 'document.querySelector(".day-title strong").textContent'        # "10月13日（火）"
$D eval 'document.querySelectorAll(".timeline-list li").length'          # 3
$D eval 'document.querySelector(".day-summary").innerText'               # "3.3 km\n滞在 2"
$D eval '[...document.querySelectorAll(".timeline-list li .row-title strong")].map(e => e.textContent)'
# ["滞在","移動","滞在"]
$D count remo-timeline events                                            # 452
$D screenshot .verification/evidence/<run>/day-timeline.png
```

`shared/fixtures/timeline/remo-timeline-2026-10-13.expected.json` は 3 活動（滞在 2・移動 1）を期待する。行をクリックすると `.row-card-actions` が出て、地図がその活動へ寄る。

## Gotchas

- 初回起動の `位置情報を記録しますか？` はモーダルで操作を止める。`あとで`（または `記録を始める`）で閉じる。ボタンが無い場合に失敗してもよいので `|| true` を付ける。
- インポート後にさらに別の fixture を入れると、選択日は新しく入れた最新日へ移る。1 回の証明は 1 フィクスチャで。
- 日付はブラウザのタイムゾーンで決まる。`start.sh` は `TZ=Asia/Tokyo` で Chrome を起動する（変えるときは `VERIFY_TZ`）。
- 地図タイルはネットワークから取る。タイルが読めなくても行は描画されるが、スクリーンショットの証明力は落ちる。
- 睡眠行はログイン中にクラウドから読むため、未ログインでは出ない。
