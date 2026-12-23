# Changelog

このファイルは [Keep a Changelog](https://keepachangelog.com/ja/1.1.0/) の形式に従い、版番号は [Semantic Versioning](https://semver.org/lang/ja/) に従う。

## [Unreleased]

### 追加

- **端末の時計のずれの補正（Android・iOS）:** 端末の時計を手で戻す・進めても、位置の記録には概ね正しい時刻が入る。起動からの経過時間と、API の応答に付くサーバー時刻（`X-Remo-Server-Time`）から時刻を求め、端末の時計が示した元の時刻は `deviceStartedAt` に残す（[docs/device-clock.md](docs/device-clock.md)）。
- **滞在から直接、場所に名前を付ける（Web・Android・iOS）:** 名前のない滞在を選ぶと「名前を付ける」が出る。Android・iOS は、住所と重ならない場所名が分かれば入力欄に入れておく。
- **週の帯（Web・Android・iOS）:** 日付の下に日曜始まりの 7 日を並べ、位置か写真の記録がある日に印を付ける。スワイプで前後の週を見られる。

### 変更

- 滞在の写真を、小さなサムネイルの列から、代表の 1 枚と合計枚数の大きな表示に変えた（Web・Android・iOS）。代表は最も早い写真で、写真がなければ最も早い動画。

### 修正

- iOS で端末の時計を戻すと、戻した時間が過ぎるまで位置の記録が止まっていた。

### デプロイ時の注意

- 手順は [docs/release.md](docs/release.md) の「端末の時計の補正（0.2.0）」を参照。D1 マイグレーションは無い。
- Android の DB は v8、iOS の DB は v6 に上がる（列と表の追加のみ。アプリを前の版へ戻しても DB は下げられない）。

## [0.1.0] - 2026-12-04

初回リリース。Web・API・Android・iOS の 4 つを 1 つの記録（位置・写真・睡眠）と Timeline に統合する。

### 追加

- **Timeline:** 位置サンプルから滞在と移動を組み立て、補正（測位の除外・滞在のつなげ・滞在ではない）と場所（名前・基準点による統合）で直せる。
- **睡眠の記録:** 睡眠セッションを API に保存し、Web・Android・iOS で同期する。
- **写真:** 端末のライブラリから写真を取り込み、撮影時刻・推定位置をもとに Timeline へ配置する。プレビューは R2 に保存し、不要になったものは後始末する。
- **MCP:** API トークン（180 日で失効）で認証する MCP エンドポイントを追加し、Web から接続設定を案内する。
- **オフライン記録:** オフラインでも記録を続け、再接続後に場所名の取得を再試行する。

### 変更

- 写真の取り込みは基準日以前の写真を対象外にし、種類ごとに保存上限を設ける。
- 記録できなかった場所・補正は API が理由つきで返し、クライアントが拒否分として保持する。
- 時刻帯（タイムゾーン）の変更を Android・iOS が追従する。ライブラリ変更時は変わった部分だけ再スキャンする。
- iOS の背景更新でプレビューを送信する。

### 修正

- API 書き込みを原子的にし、プレビュー上限の超過で不整合が起きないようにした。
- R2 の後始末を耐久的にし、途中で失敗しても残りを次回に回す。
- 削除済みの写真が再び取り込まれないようにした（Android・iOS）。
- Zod など依存関係の脆弱性を更新した。

### デプロイ時の注意

- D1 マイグレーション `0026_photo_cleanup_scope.sql`（列の追加のみ）を、API を更新する前に適用する。
- レート制限 `MCP_AUTH_RATE_LIMITER`（本番 namespace 1004、3,000 回/分/IP）の binding が必要。無いと MCP は 503 を返す。
- Android の DB は v7、iOS の DB は v5 に上がる（列の追加のみ）。
- Web を先に、API を後にデプロイする（Web の Worker が `/api/*` を中継し、API は同一サイト（SameSite=Lax）の Cookie を前提とする）。

[Unreleased]: https://github.com/khirayama/remo/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/khirayama/remo/releases/tag/v0.1.0
