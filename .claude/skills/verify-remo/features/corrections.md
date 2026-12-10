# 補正（記録は変えずにタイムラインを直す）

## Sub-features

- `除外`: 飛んだ測位を線と滞在から外す（元のサンプルは残る）
- `滞在ではない`: 移動の途中に入った滞在を移動へ戻す
- `滞在をつなげる`: 分かれた滞在を 1 つにする
- その日の補正一覧と `取り消す`（削除フラグ。記録自体は消さない）
- 補正は MCP からも追加でき、ログイン中は端末間で同期する

補正のデータモデルと当てはめ順は [docs/corrections.md](../../../../docs/corrections.md) が正本。

## How to get to it (user POV)

タイムラインの行（滞在）をタップすると、その場に `この場所の訪問履歴` / `前の滞在とつなげる` / `滞在ではない` が出る。適用するとシート下部に「この日の補正」が現れ、`取り消す` で戻せる。飛んだ測位がある日は「飛んだ測位 Nか所」と `除外する` が出る。

## Driving it with drive.mjs

```bash
D=.claude/skills/verify-remo/helpers/drive
# 10-02 を入れて、その日を開いた状態から
$D click '.timeline-list li .row-card-select'   # 行をフォーカス（アクションが出る）
$D wait-for '.row-card-actions'
$D click-text '滞在ではない'
$D wait-text 'この日の補正'
$D eval 'document.querySelector(".day-corrections").innerText'
# "この日の補正\n1件\n滞在ではない\n08:30–08:38\n取り消す"
$D count remo-timeline corrections               # 1
$D screenshot .verification/evidence/<run>/correction.png
$D click-text '取り消す'
$D eval 'document.querySelector(".day-corrections")?.innerText ?? "no corrections"'   # "no corrections"
```

## Gotchas

- アクションは行が選択中のときだけ描画される。先に `.row-card-select` をクリックする。
- `前の滞在とつなげる` は、その日により前の滞在があり、24 時間以内のときだけ出る。最初の滞在行では出ない。
- `除外する` は `.day-corrections .outlier` がある日だけ。フィクスチャによっては飛び測位が検出されない（10-02 では検出されなかった）ので、無いことを失敗と決めつけない。
- 取り消しは削除フラグを立てるだけで、IndexedDB からレコードは消えない。`count remo-timeline corrections` は取り消し後も減らないことがある。UI の消滅を証明に使う。
- 補正は日単位で一覧される。別の日を開くとその日の補正だけが見える。
