# 外部 API（MCP）

AI ツールから、クラウドにバックアップした記録を読み取り、アプリと同じように編集する（補正・場所名・写真の位置・記録の削除）ための公開 API。MCP（Model Context Protocol）の Streamable HTTP を 1 つのエンドポイントで提供し、REST API は持たない。MCP は JSON-RPC over HTTP なので、MCP クライアント以外のスクリプトからも同じエンドポイントを呼べる。

## エンドポイント

- 本番は `https://remo-web.just-do-it-my-life.workers.dev/api/mcp`。Web の Worker が `/api/*` を Service Binding で API へ中継するため、Web と同じオリジンで受ける（API の `https://remo-api.just-do-it-my-life.workers.dev/api/mcp` でも同じ）。
- 開発は `just api dev` の `http://localhost:8787/api/mcp`。Web の設定画面は `apiOrigin`（`VITE_API_BASE_URL`、空なら Web のオリジン）+ `/api/mcp` を表示する。
- 実装は `apps/api/src/lib/mcp.ts`。stateless で、session（`Mcp-Session-Id`）を持たずリクエストごとに MCP server を作る。2025 年版の stateless 接続と 2026-07-28 版の両方を受け付ける。
- `/api/v1/*` の外に置くため、Cookie 認証用の Origin 検査（`guardCookieWrites`）は通らない。Cookie では認証しない。
- `*.workers.dev` には Browser Integrity Check がかかるため、ライブラリ既定の User-Agent（Python urllib など）からの呼び出しは `403` になることがある。独自ドメインへ移すときは `/api/mcp` の Browser Integrity Check を無効にする。

## 認証

- `Authorization: Bearer <token>` だけを受け付ける。OAuth は提供しないため、Bearer token をヘッダーで渡せるクライアント（Claude Code、Cursor など）が対象で、OAuth 前提のリモートコネクタ（claude.ai のカスタムコネクタなど）は使えない。
- トークンは `rm_` + 32 bytes の乱数の base64url（43 文字）。形式が違うトークンは D1 を読まずに `401`（`WWW-Authenticate: Bearer`）を返す。
- 検証は `api_token` の主キー（`token_hash` = SHA-256 の小文字 hex）の読み取り 1 回で `user_id` を解決する。平文はどこにも保存せず、ログにも出さない。
- 権限（`api_token.scope`）は `read`（バックアップ全体の読み取り）と `write`（読み取りに加えて、補正と場所の作成・変更・削除、写真の位置の変更、写真・位置の記録の 1 件ずつの削除）。発行済みのトークンの権限は変えられないので、`read` のトークンで編集したくなったら `write` で発行し直す。`0021` より前に発行したトークンは `read`。発行から180日で失効し、期限切れは認証で拒否され、一覧取得時と定期メンテナンスで削除される。それより早く失効させる場合はトークンを削除する。アカウント削除で `ON DELETE CASCADE` により消える。「すべての記録を削除」ではトークンは残る。パスワードリセットでは既存セッションを失効させるが、APIトークンは別credentialとして残るため、必要なら一覧から削除する。
- トークンを確かめる前に、接続元 IP ごとに専用の `MCP_AUTH_RATE_LIMITER`（60 秒 3,000 回、キー `mcp-auth:<IP>`）で制限する。NAT の内側で IP を共有するクライアントが、書き込み用の `API_RATE_LIMITER` を使い切らないよう名前空間を分けている。
- 認証後のリクエストはユーザーごとに `API_RATE_LIMITER`（60 秒 600 回、キー `mcp:<userId>`）で制限する。

## トークンの発行と失効

- Web / Android / iOS の設定 →「バックアップ」→「AI ツールとの接続（MCP）」から開く（ログイン中のみ。Web と Android はダイアログ、iOS はシート）。
- 発行・一覧・削除は `/api/v1/api-tokens`（`GET` / `POST {name, scope}` / `DELETE /:id`）。`scope` は `read`（既定）か `write`。一覧は各トークンの `scope` を返す。書き込みできるトークンは、発行のときに「記録の編集を許可」をオンにすると作れる（Web・Android・iOS 共通。既定はオフ）。一覧には「編集可」と表示する。セッション（Cookie またはネイティブの Bearer セッション）で認証し、API トークン自身ではトークンを管理できない。
- 名前は任意で、前後の空白を除いて 50 文字以内。1 ユーザー 20 個まで（期限切れを除く。超えると `409 token_limit`）。上限の確認と挿入は 1 文で行い、同時発行でも超えない。一覧の `expiresAt` は Unix ミリ秒。
- 平文は発行時の応答で 1 回だけ返す。画面は平文・接続先 URL・AI ツールの設定例（Claude Code / Codex / Cursor / VS Code / Gemini CLI。Web `mcp-clients.ts` / Android `McpClientExamples.kt` / iOS `McpClientExamples.swift`）をコピーできる形で表示し、閉じると再表示できない。
- 表示する接続先は、Web が `apiOrigin` + `/api/mcp`、Android / iOS がビルドの API の URL + `/api/mcp`（Android の Debug ビルドはエミュレーター用の `10.0.2.2` を `localhost` に置き換える）。
- 平文のコピーは、Android 13 以降はクリップボードのプレビューに出さない（`EXTRA_IS_SENSITIVE`）、iOS は端末内だけ・10 分で消える（`localOnly` / `expirationDate`）。
- 設定例は 3 プラットフォームで同じ文字列にする。`shared/fixtures/mcp/client-examples.expected.json` を Web の `mcp-clients.test.ts`（`-u` で再生成）が作り、Android `McpClientExamplesTest` と iOS `McpClientExamplesTests` が照合する。

## クライアントの設定

`<endpoint>` は上記のエンドポイント、`rm_...` は発行したトークン。

Claude Code（ターミナル）:

```sh
claude mcp add --transport http remo <endpoint> --header "Authorization: Bearer rm_..."
```

Codex（`~/.codex/config.toml`。トークンを設定ファイルに残したくない場合は `http_headers` の代わりに `bearer_token_env_var = "REMO_API_TOKEN"`）:

```toml
[mcp_servers.remo]
url = "<endpoint>"
http_headers = { "Authorization" = "Bearer rm_..." }
```

Cursor（`~/.cursor/mcp.json`）:

```json
{
  "mcpServers": {
    "remo": {
      "url": "<endpoint>",
      "headers": { "Authorization": "Bearer rm_..." }
    }
  }
}
```

VS Code（「MCP: Open User Configuration」で開く `mcp.json`）:

```json
{
  "servers": {
    "remo": {
      "type": "http",
      "url": "<endpoint>",
      "headers": { "Authorization": "Bearer rm_..." }
    }
  }
}
```

Gemini CLI:

```sh
gemini mcp add --scope user --transport http --header "Authorization: Bearer rm_..." remo <endpoint>
```

MCP クライアントを使わない呼び出し（initialize は不要。`Accept` に `application/json` と `text/event-stream` の両方が必要）:

```sh
curl -sS <endpoint> \
  -H "Authorization: Bearer $REMO_API_TOKEN" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_timeline","arguments":{"date":"2026-10-01","timeZone":"Asia/Tokyo"}}}'
```

応答は SSE の `data:` 行に JSON-RPC の結果が入り、ツールの結果は `result.content[0].text` に JSON 文字列で入る（`get_photo_images` と `get_video_frames` は `content[1]` 以降に画像が続く）。エラーは `result.isError: true` と説明文で返す。

## ツール

読み取りのツールはすべてのトークンで使え（`readOnlyHint`）、書き込みのツールは `write` のトークンにだけ `tools/list` で見える（`read` のトークンには、編集には `write` のトークンが要ることを `instructions` で伝える）。補正と場所の規則は [corrections.md](./CORRECTIONS.md)。

| tool | 内容 |
|---|---|
| `get_timeline` | `date`（`yyyy-MM-dd`）と `timeZone`（IANA）の 1 日の滞在・移動を時刻順に返す。滞在は時刻・滞在時間・座標・場所・写真/動画数・補正で作られた印（`corrected`）、移動は時刻・距離・記録なし時間・写真/動画数。その日の位置サンプル数・写真記録数と、その日に掛かる補正も返す。 |
| `list_stays` | `from`〜`to`（両端を含む最大 31 日）の滞在を日ごとに返す。記録のない日は `recorded: false`。`placeId` でその場所の滞在だけに絞れる（統合で消えた場所の id は統合先として扱う）。 |
| `list_places` | 名前を付けた場所（削除済みを除く）。最初の基準点と半径、追加の基準点（`index` 付き）。 |
| `list_corrections` | 期間（最大 31 日）に掛かる補正。`createdBy` は `app` か `ai`。 |
| `suggest_corrections` | 期間（最大 31 日）の補正の候補。日ごとに `exclude`（飛んだ測位）・`join_stay`（同じ場所の滞在が 45 分以内に続く、または 250m 以内）・`not_stay`（5m/s 以上の移動に挟まれた 15 分以下の名前のない滞在）、期間全体で `name_place`（名前のない場所で 3 回以上か合計 3 時間以上）・`add_place_anchor`（名前付きの場所から 300m 以内だが範囲外で 2 回以上）。 |
| `get_location_samples` | 1 つの現地の日の中で最大 3 時間の生の測位（時刻・座標・精度、除外されたか、滞在の中か、線に描く座標が違えばその座標）。`write` のトークンには `sampleId` も返す。 |
| `list_photos` | 期間（最大 31 日）の写真・動画の記録を時刻順に返す。`photoId`・時刻・種別・枚数（`count`）・座標（不明なら `null`）・位置の由来（`locationSource`、変更済みなら元の座標も）・バックアップ済みの縮小画像の数（`imageCount`）、動画ならコマの数（`frameCount`）。1 回 200 件までで、続きは `nextOffset` を `offset` に渡す。 |
| `get_photo_images` | 1 つの写真記録（`photoId`）の縮小画像を MCP の image（JPEG、base64）で返す。1 回 4 枚までで、続きは `nextOffset` を `offset` に渡す。 |
| `get_video_frames` | 1 つの動画記録（`photoId`）のコマを、動画ごと・時刻順に image で返す。`frames` は画像と同じ順で、どの動画か（`video`、`get_photo_images` の順）と動画の中の位置（`atSeconds`）。1 回 4 枚まで。 |
| `exclude_location_samples`（write） | 範囲（最大 24 時間）の測位を除外する補正を作る。 |
| `join_stays`（write） | 範囲を 1 つの滞在にする補正を作る。 |
| `mark_not_stay`（write） | 範囲の滞在を移動にする補正を作る。 |
| `delete_correction`（write） | 補正を取り消す。 |
| `save_place`（write） | 場所を作る（名前・座標）、または名前・座標・半径を変える。 |
| `add_place_anchor` / `remove_place_anchor`（write） | 基準点を足す・外す（最大 20）。 |
| `merge_places`（write） | 元の場所の全基準点を統合先へ移し、元の場所を削除する（`mergedInto`）。 |
| `delete_place`（write） | 場所を削除する。 |
| `set_photo_location`（write） | 写真・動画の記録（`photoId`）の位置を変える。座標を渡せば `manual`、省けばアプリの候補と同じく前後 15 分以内の位置ログから求めて `inferred`。 |
| `restore_photo_location` / `remove_photo_location`（write） | 撮影時の位置に戻す・位置なしにする。 |
| `delete_photo_record`（write） | 写真・動画の記録を 1 件、縮小画像ごと削除する。元に戻せない。 |
| `delete_location_sample`（write） | 位置の記録（`sampleId`）を 1 件削除し、その日の Timeline を返す。元に戻せない。飛んだ測位には、取り消せる `exclude_location_samples` を使う。 |

- 滞在・移動は Web の Timeline と同じ `buildTimelineSnapshot`（`apps/web/src/timeline-map.ts`）に、その日の補正と場所を渡して求める。API は `@remo/timeline-map` という別名で読み込み（`vite.config.mts` と `vitest.config.ts` の `alias`）、型は `apps/api/src/types/timeline-map.d.ts` の宣言で検査する（Web のソースは DOM 前提・`noUncheckedIndexedAccess` なしのため）。`timeline-map.ts` は `day.ts` と型以外を import しない。返す形を変えたときは宣言も揃える。
- 1 日は `timeZone` の現地 0 時から翌日 0 時まで（DST を考慮）。返す時刻は現地時刻のオフセット付き ISO 8601（秒単位）。書き込みのツールの時刻もオフセット付き ISO 8601 で受け取る。日付・タイムゾーン・時刻は入力検証で拒否する。
- 場所は、滞在の座標がどれかの基準点の半径に入る場所のうち最も近い基準点の場所（アプリの表示と同じ）。
- 補正の書き込みは `source: "mcp"` で保存し、応答に影響した日の Timeline を含める。アプリは補正を同期し、「この日の補正」に「AI」と表示して取り消せる。場所の書き込みは端末の時計より新しい `updatedAt` で保存する（端末の時計が進んでいても上書きされる）。
- 写真の位置の変更は、最初の座標を `original_latitude` / `original_longitude` に残し、保存済みの `client_updated_at` より新しい時刻で書く。1 つの SQL 文で保存済みの行から求めるので、同時に届いたアップロード（枚数の変更など）を戻さない。記録の削除はアプリの削除と同じ経路（`writeEvents`）で墓標を残す。どちらも次の同期で各端末に届く。
- アプリにあって MCP にない操作: 全記録の削除、アカウントとトークンの管理、JSON のインポート・エクスポート、テーマ・言語や位置の記録のオン・オフなど端末の設定。
- 読むのはクラウドのバックアップだけ。未ログインで端末に残っている記録と、元の写真・動画は返さない（クラウドにない）。バックアップした低解像度の動画も返さない（MCP に動画を返す形式がない）。
- 写真は、アプリがバックアップした縮小画像（長辺 640px 以下・160 KB 以下の JPEG、動画は最初の 1 コマ）を返す。動画の途中は `get_video_frames` のコマで見る（[video-backup.md](./VIDEO-BACKUP.md)）。1 つの記録に複数枚あるとき、画像の並びは撮影順ではなく、1 枚ごとの時刻は分からない。1 回 4 枚までなのは、base64 にしても、応答を 1 MB 程度に制限するクライアントで受け取れるようにするため。写真を見るのに `write` は要らず、発行済みの `read` のトークンでも見られる。
- initialize の `instructions` で、Remo が利用者の位置・写真の記録であること（日本語の言い回しを含む）、相対日付と IANA タイムゾーンをクライアント側で解決すること、座標が個人の位置情報であることを伝える。`write` のトークンには、補正は記録を変えず取り消せること、候補を確かめてから適用し、大きな変更や場所の統合・削除、記録の削除の前には利用者に確認することも伝える。

## 1 リクエストあたりの D1 操作

- 認証: 読み取り 1 回。
- `get_timeline`: 位置チャンク（6 時間ごと）約 5 行と写真記録の範囲読み取り、場所名の全件読み取り、補正の範囲読み取り（`started_at` のインデックス）。
- `list_stays` / `suggest_corrections`: 補正は期間分を 1 回で読み、記録は 1 日ずつ順に読む。日をまたぐチャンクは 1 回だけ読み、不要になったら捨てるため、メモリはおよそ 1 日分。
- `list_photos`: 写真記録の範囲読み取り 1 回。1 件ごとに `photo_preview` の主キーの範囲で縮小画像を数える。
- `get_photo_images` / `get_video_frames`: 記録と画像の一覧の読み取りと、返す画像ごとに R2 の get（Class B）1 回。`photo_preview` 導入前の画像だけは、初回に R2 の list で登録する。
- 写真記録の範囲読み取りは、削除されていない写真記録だけの時刻のインデックス（`life_event_photo_time_idx`、migration `0025`）を使う。

## 開発中の確認

- `cd apps/api && npx vitest run test/mcp.test.ts` で、`shared/fixtures/timeline` のサンプルを使ったツールの結果（Web のゴールデンと同じ滞在・移動になること）、トークンの発行・上限・失効、他ユーザーの記録が読めないことを確かめる。
- `just dev`（API と Web）を起動し、Web でログインして設定からトークンを発行すると、ローカル URL の設定例が表示される。

## 配信

- マイグレーション `0020_api_token.sql`・`0021_timeline_corrections.sql` は `npm run deploy:production` が適用する。API を先に配信してから Web / Android / iOS を配布する（アプリだけ先に出すと、トークン画面が `404` になる）。
