# Remo API

Cloudflare Workers + D1で認証とTimeline recordの同期を提供します。recordはユーザーIDで分離され、クライアント生成IDによるlocal-first同期に対応します。

APIは時刻・緯度経度・写真枚数・取得元と、写真位置の補正メタデータをD1へ保存します。ログインした端末から160 KB以下の再圧縮JPEGを受け取り、非公開R2バケットへ保存します。動画は、途中のコマ（JPEG）と、設定をオンにした端末からの低解像度のMP4も受け取ります。元の写真と動画は受信しません。補正時は元のEXIF座標も保持し、元のEXIFへ戻した写真の自動表示配置を無効化する状態も同期します。

## Setup

```bash
nvm use # リポジトリルートの .nvmrc（Node.js 24.22.1）を使用
npm ci
cp .dev.vars.example .dev.vars
npm run db:migrate:local
npm run dev
```

リポジトリルートの `just setup` でもセットアップできます。`npm run check` は型検査とテスト、`npm run build` は本番 Worker のビルドのみを実行します（デプロイ・リモート DB の変更は行いません）。

## Endpoints

- `GET /api/v1/health`
- `GET /api/v1/me`（認証必須。`settings` に `theme`（`system` / `light` / `dark`）と `language`（`ja` / `en`）を返す。まだ選んでいない項目は `null`）
- `PUT /api/v1/account/settings`（`{ theme?, language? }`: 送った項目だけを保存する）
- `POST /api/v1/account/email`（`{ newEmail, password }`: 新しいアドレスへ確認メールを、今のアドレスへお知らせを送る。リンクを開くと変更が完了し、Webの `/?email-change=done` へ戻る。すでに使われているアドレスでも、同じ応答を返して登録の有無を知らせない）
- `POST /api/v1/account/password`（`{ currentPassword, newPassword }`: 変更すると他のセッションをすべて失効させる）
- `POST /api/v1/account/delete`（`{ password }`: アカウントとクラウドのバックアップを削除する）
- `GET /api/v1/events/head`（ユーザーの同期連番だけを読む軽量な同期前チェック）
- `GET /api/v1/events`（カーソルなしは全件。写真記録・削除記録→位置チャンクの順に主キーでページングし、`meta.nextPage` を次の `?page=` に渡して続きを取得する。最後の `meta.cursor` を以後の `?cursor=` に使う。`?cursor=` 指定時はそれ以降の差分を返し、続きがあれば `meta.nextCursorToken` を返す。`meta.deletions` は他の端末で1件ずつ削除された記録（`id` と `deletedAt`）で、受け取った端末は自分のコピーも削除する）
- `POST /api/v1/events/batch`（`events` の作成・更新と `deletions` の削除を合計最大500件まで一括処理。`deletions` は `startedAt`・`source` を添えると保存先を検索せずに済む。不正な項目があっても他の項目は処理し、不正な項目は `data.rejected` で返すので、1件の不正データで端末の送信キューが止まらない。リクエスト全体の形式が不正な場合だけ400。同じ時間帯への同時書き込みに負け続けた場合は503を返し、クライアントは同じbatchを再送する）
- `DELETE /api/v1/data`（認証ユーザーの全recordを物理削除）
- `GET /api/v1/places` / `PUT /api/v1/places`（ユーザーが付けた場所名。新しい`updatedAt`が勝つ）
- `GET /api/v1/sleep?from=<ms>&to=<ms>`（その区間に起床した睡眠を返す。`from`と`to`は両方指定するか両方省略する。並びは就寝時刻順）
- `POST /api/v1/sleep/batch`（`sessions` を最大500件まで一括upsert。新しい`updatedAt`が勝つ。不正な項目は他の項目を止めず `data.rejected` で返す）
- `GET /api/v1/photos/:eventId`（写真イベントのサムネイルID一覧。D1の `photo_preview` から読む）
- `GET /api/v1/photos/:eventId/:digest`（認証済みユーザーのJPEGを取得）
- `PUT /api/v1/photos/:eventId/:digest`（160 KB以下のJPEGを保存。digestはSHA-256。同じ範囲の不要な画像を削除している間は `503 cleanup_running` と `Retry-After` を返す）
- `PUT /api/v1/photos/:eventId`（`{ digests }`: その記録に今も含まれるプレビューの一覧。一覧にないプレビューを削除する）
- `GET /api/v1/photos/:eventId/videos`、`PUT`・`GET /api/v1/photos/:eventId/:poster/frames/:positionMs/:digest`、`PUT`・`GET /api/v1/photos/:eventId/:poster/clip/:digest`（動画のコマと低解像度の動画。[docs/VIDEO-BACKUP.md](../../docs/VIDEO-BACKUP.md)）
- `/api/auth/*`（Better AuthのEmail/Password認証）

同期時はrecordの`updatedAt`（端末時計）で競合を解決し、古い更新で新しい内容を上書きしません。削除の`deletedAt`も同じ端末時計で比較するため、削除と他端末の編集は新しい方が勝ちます。時計が進んだ端末が以後の競合で勝ち続けないよう、`updatedAt`・`deletedAt`はサーバー時刻+5分を上限にします。`startedAt`は1900年以降かつサーバー時刻+1日以内だけ受け付けます。

すべての応答に`X-Remo-Server-Time`（サーバー時刻のUTCミリ秒）を付けます。端末の時計がずれていた位置サンプルは、補正した`startedAt`に加えて端末の時計が示した時刻`deviceStartedAt`（任意、UTCミリ秒。1900年〜2200年で、未来の上限は適用しない。`startedAt`と同じなら保存しない）を持てます（[docs/DEVICE-CLOCK.md](../../docs/DEVICE-CLOCK.md)）。写真記録では保存しません。

Cookie認証（Web）の書き込みは、`CORS_ALLOWED_ORIGINS` に含まれる `Origin` と `Content-Type: application/json`（JSON本文のエンドポイント）を必須にします。Bearerトークン（ネイティブアプリ）は対象外です。本番のWebはWeb側Workerの `/api/*` プロキシ経由で同一オリジンから呼び出すため、セッションCookieは `SameSite=Lax` です。デプロイ時は、Web（プロキシ）を先に、APIを後に反映してください。`CORS_ALLOWED_ORIGINS` と `BETTER_AUTH_TRUSTED_ORIGINS` には、このプロジェクトが実際に配信しているオリジンだけを書いてください（Better Authはパスワード再設定のリンクを信頼済みオリジンへリダイレクトします）。

R2には`remo-photo-previews-dev`と`remo-photo-previews`のプライベートバケットを使います。レコード削除・全データ削除・アカウント削除では画像を直ちに参照不可にし、毎時のCronがR2オブジェクトを順次削除します（1回あたり100件の削除予約。削除予約は写真の一覧の更新と、バックアップの上限で断った画像にも作ります）。元写真の復元には利用できません。

## 保存形式とD1の読み書きコスト

位置サンプルは `location_chunk`（ユーザーごと・6時間ごとに1行、サンプルはJSON配列）に、写真記録と削除記録は `life_event`（1記録1行）に保存します。位置サンプルは1日に千〜数千件増えますが変更されないため、1件1行で持つと、復元のたびに全行を読み、1件の書き込みごとに2行を書くことになります。チャンクにすると次のようになります。

- 端末からの1リクエスト（最大500件）は、通常1〜2チャンクの読み書き（＋連番の1行）で済みます。内容が変わらない再送は読み取りだけで、書き込みません。
- 全件の復元は、位置について1日あたり4行を読みます。
- 差分同期は `(user_id, updated_at)` インデックスの範囲読みで、変更されたチャンクだけを読み、そのうちカーソル以降に書かれたサンプルだけを返します。
- 「すべて削除」は行の物理削除で、行ごとの書き換えはしません。

書き込む行はすべて `user_sync_state.seq`（ユーザー単位の連番）から `updated_at` を取ります。連番は書き込みと同じトランザクション内でD1の時計から採番し、必ず増えるので、同じミリ秒の書き込みや時計の逆行があっても差分同期で取りこぼしません。同じチャンクへの同時書き込みは「読んだ版のままなら書く」条件付き更新で検出し、負けた側が読み直してマージし直します。

そのほか:

- `life_event` は `PRIMARY KEY (user_id, id)` の `WITHOUT ROWID` テーブルです。内容が同じレコードのアップサートは書き込みを行いません。
- 認証は署名付き `session_data` cookie（5分）で session/user の読み取りを省略します。
- 写真のサムネイルID一覧は `photo_preview(user_id, event_id, digest)` の範囲読みです。R2のlistは、テーブル導入前の画像を初回に登録するときだけ使います。
- 期限切れのsession/verificationの削除は `expires_at` インデックスを使います。

### 上限とレート制限

| 対象 | 上限 |
| --- | --- |
| 認証系とアカウント（メールアドレス・パスワードの変更、削除）のPOST（IPごと） | 60秒10回 |
| ログイン後の書き込み（アカウントごと） | 60秒600回 |
| ログイン後の読み取り（GET、アカウントごと。同期のページ・写真プレビューなど） | 60秒3,000回 |
| MCP の認証前（IPごと） | 60秒3,000回 |
| API・認証リクエスト本文 | 2 MiB、低解像度の動画は12 MB（超えると `413 payload_too_large`） |
| 位置チャンク1行 | 1.5 MB（超える分のサンプルは `rejected`） |
| 位置チャンク数（アカウントごと） | 40,000（約27年分） |
| 写真記録（アカウントごと） | 20,000件 |
| プレビュー | 1記録1,000枚、1アカウント100,000枚 |
| 動画のコマ | 1本6枚 |
| 低解像度の動画 | 1アカウント合計10 GB |
| 場所名 | 2,000件（削除された場所名は別に2,000件まで保持し、超えると古いものから消す） |
| 睡眠 | 20,000セッション |
| MCP APIトークン | 1ユーザー20個、発行から180日で失効 |

`REQUIRE_EMAIL_VERIFICATION=true` を設定すると、メールアドレスを確認するまでログインできなくなります（確認メールの送信に `RESEND_API_KEY` と `MAIL_FROM` が必要。`WEB_APP_URL` は確認後の戻り先）。有効にすると既存のアカウントも次回ログイン時に確認が必要になるため、既定はオフです。

アカウントの変更と削除は、どれも今のパスワードを確認します。違うときは、ネイティブアプリがログアウトしないように401ではなく `400 invalid_password` を返します。Better Auth標準の `change-email`・`change-password`・`delete-user` は塞いでいます。メールの言語は、アカウントの `language`、なければリクエストの `Accept-Language` で決めます。メール送信を設定していない開発環境では、メールの内容をログに出します。

`DISABLE_SIGNUP=true` を設定すると、新しいメール/パスワードアカウントの作成だけを停止します（既存アカウントのログインは継続）。非公開の個人運用向けです。パスワードリセット時は、そのアカウントの既存セッションをすべて失効させます（APIトークンは残るため、必要に応じてMCPのトークン一覧から削除してください）。本番で `AUTH_RATE_LIMITER`・`API_RATE_LIMITER`・`API_READ_RATE_LIMITER`・`MCP_AUTH_RATE_LIMITER` のいずれかが欠けている場合、APIはレート制限なしで通さず `503` を返します。期限切れのAPIトークンは毎時のメンテナンスでも削除されます。

## 運用

- **デプロイ**: `npm run deploy:production`（または `just api deploy`）は、未適用のD1マイグレーションを本番DBへ適用し、Workerをデプロイしてから `scripts/post-deploy.sql` を流します。マイグレーションだけを先に適用する場合は `npm run db:migrate:remote`。
- **テーブルを作り直すマイグレーションの前**（`0019_location_chunks.sql` など）は、`just api backup` で本番DBをSQLに書き出しておいてください（`cf` にはD1の書き出しが無いので、`scripts/backup.ts` が全テーブルを読んで作り、復元できることまで確かめます。約1分）。同じDBを元に戻すだけなら、最後に表示されるTime Travelのコマンド（30日以内）が早いです。`0019` は位置の行をチャンクへコピーし、`life_event` を残す行だけで作り直して旧テーブルを破棄します（行ごとの削除はしないので、書き込み行数は位置の行数に比例しません）。
- **`0023_timeline_hardening.sql` は位置チャンク全体を走査して検索インデックスを作り直します。** 本番では履歴量に応じて時間と書き込みがかかるため、先に `just api backup` を実行し、アクセスが少ない時間帯に `npm run db:migrate:remote` を単独で流してください。`0024_api_token_expiry.sql` は既存トークンへ180日の期限を付与します。マイグレーションからWorkerのデプロイまでの間に旧Workerが書いた位置チャンクと発行したトークンは、`deploy:production` の最後に流れる `scripts/post-deploy.sql`（`npm run db:post-deploy:remote`）が索引付け・期限付与します。マイグレーションだけを先に適用した場合も、Workerのデプロイ後にこれを実行してください（何度実行しても安全です）。
- **新旧クライアントの混在**: APIの形は旧クライアントとも互換ですが、旧クライアントは「すべて削除」の後に全件同期（カーソルが無い状態でのログイン）をすると、端末に残っている古い記録を再アップロードします。3クライアントを更新してからAPIをデプロイするのが安全です。
- **ログ**: 未処理の例外とCronの失敗は1行のJSON（`level`, `event`, `message`）で出力します。Workers Logs（`observability.enabled`）で `level:"error"` を条件に通知を設定してください。
- **ステージング**: `cloudflare.config.ts` には `development`（ローカル）と `production` だけがあります。本番データを使わずに確認したい場合は、D1・R2・レート制限のnamespaceを別に作り、`mode` が `staging` のときの設定を追加し、`cf deploy --mode staging` で反映してください。
