# Timeline fixtures

ローカル開発・判定ロジックの回帰テスト用データです。本番データや端末の保存先からは参照しません。

サンプルは、東京駅の周辺を舞台に `generate.mjs` が作る**架空の 5 日間**です。実在の人の記録ではありません。変えるときは `generate.mjs` を編集し、`node shared/fixtures/timeline/generate.mjs` で作り直してから、下の期待値を再生成してください（乱数の種を固定しているので、同じ内容が再現されます）。

**アプリからエクスポートした JSON を、ここやテストに置かないでください。** 自宅の場所や外出の時間が分かるうえ、このリポジトリは公開されています。

- `remo-timeline-2026-09-01.sample.json`: ほぼ家にいる日。屋内で散らばる測位、2 点を行き来する測位、短い外出、間隔の空いた記録
- `remo-timeline-2026-10-01.sample.json`: 8 時間の記録の欠落と、その間に撮った写真（「記録なし」の移動）。大きさの違う逆戻りを含む徒歩
- `remo-timeline-2026-10-02.sample.json`: 徒歩中に少し前の場所へ飛ぶ古い測位、家からの短い外出、到着前の接近
- `remo-timeline-2026-10-11.sample.json`: 家から約 190m の場所での滞在（家の滞在にまとめない）、歩行の途中の短い立ち寄り、徒歩中の 40〜50m の逆戻り
- `remo-timeline-2026-10-13.sample.json`: 小さな公園を 1 周する散歩（滞在にしない）、帰宅直後に約 190m 手前へ飛び戻る測位（家の滞在に含める）
- `remo-timeline-<日付>.expected.json`: 各サンプルから作られる滞在・移動（開始・終了時刻、滞在の座標、移動の記録なし時間、写真数）。Web（`apps/web/src/golden.test.ts`）・Android（`SharedTimelineFixtureTest`）・iOS（`SharedTimelineFixtureTests`）が同じ結果になることを確認します。判定ロジックを意図して変更したときは `cd apps/web && npx vitest run src/golden.test.ts -u` で再生成し、Android/iOSの実装を合わせてください

- `corrections.cases.json` / `corrections.expected.json`: 上のサンプルに補正（測位の除外・滞在をつなげる・滞在ではない）と名前付きの場所（基準点）を重ねたケースと、その結果（活動・外れ値の候補・すべての滞在のまとめ）。Web（`apps/web/src/corrections-golden.test.ts`）・Android・iOS が同じ結果になることを確認します。再生成は `cd apps/web && npx vitest run src/corrections-golden.test.ts -u`（[docs/corrections.md](../../../docs/corrections.md)）

Web で確認する場合は、開発サーバーを起動して「設定 → JSONをインポート」から JSON を読み込んでください。インポート後は現在のユーザーのローカルデータへ追加されます。
