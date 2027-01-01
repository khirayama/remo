# リリース手順

Web・API・Android・iOS をそろえて出すときの手順。版ごとの注意は `CHANGELOG.md` の「デプロイ時の注意」と、この文書の版ごとの節に書く。

## 共通の流れ

`just release` が検証から配布までを行う。iOS は TestFlight、Android は Google Play のクローズドテストに出る（App Store・Play の製品版への公開は、各コンソールで TestFlight・クローズドテストのビルドを昇格させる）。

1. **版を上げる**: `CHANGELOG.md` の `[Unreleased]` を `[x.y.z] - YYYY-MM-DD` にし、末尾の比較リンクを足す。アプリの版番号は `just release` がこの見出しから取る（`apps/ios/project.yml` や Gradle を書き換える必要はない）。
2. **バックアップ**（D1 の表を書き換えるマイグレーションがある版だけ）: `just api backup remo-db-backup-<日付>.sql`
3. **配布**
   ```bash
   just release              # CHANGELOG.md の最新の版。just release 0.2.0 のように版を渡すこともできる
   ```
   作業ツリーの内容をそのまま出す。未コミットの変更があっても止まらず、含めて配布する（開始時に `with uncommitted changes` と表示する）。次の順に進み、どこかで失敗すればそこで止まる。
   1. `v<版>` のタグがまだ無く、iOS・Android の配布用の認証（[apps/ios/README.md](../apps/ios/README.md#testflight-への配布)・[apps/android/README.md](../apps/android/README.md#google-play-のクローズドテストへの配布)）がそろっていることを確かめる。App Store Connect と Google Play には実際に接続し、アプリ・グループ・トラックの有無まで見る。
   2. `just check`（API・Web の型検査・テスト・ビルド、iOS・Android のテスト・ビルド）。
   3. iOS の IPA と Android の App Bundle を配布用の署名で作り、署名を確かめる。ビルド番号（iOS の `CFBundleVersion`・Android の `versionCode`）は UTC の日時から `YYDDDHHMM`（年・年内の通し日・時刻）で作る。署名やビルドの失敗は、本番に触れる前にここで分かる。
   4. **Web → API の順にデプロイ**（`just deploy`。Web の Worker が `/api/*` を中継し、API は同一サイトの Cookie を前提とするため。API は未適用の D1 マイグレーションを当ててからデプロイする）。
   5. Android を Play のクローズドテストへ、iOS を App Store Connect へアップロードする。iOS は処理の完了を待って TestFlight のグループへ配るため、最後に行う。アプリは新しいアプリが送るものを受け取れる API の後に出す。
4. **途中で失敗したとき**: 失敗した段から先だけを個別に実行する。Web・API は `just web deploy`・`just api deploy`、アプリは直前のビルドを `just ios upload`・`just android upload` で出し直す。iOS のアップロードは済んで配布だけが失敗したときは `just ios testflight`。作り直すときは `just ios archive <版> <ビルド番号>`・`just android bundle <版> <ビルド番号>` で、ビルド番号は前回より大きくする（`just release` をやり直してもよい。ビルド番号は新しくなる）。
5. **確認**: 本番の Web にログインして記録が表示されること、TestFlight・Play のテスト版から入れた各アプリで「今すぐ同期」が成功することを確かめる。
6. **タグ**: 未コミットの変更を含めて出したときは、先にその内容をコミットする。`git tag vx.y.z && git push origin vx.y.z`

本番の地図タイルは環境変数 `REMO_MAP_TILE_URL`・`REMO_MAP_TILE_ATTRIBUTION` で渡す（`just web deploy` の `tiles=`・`attribution=` の既定値になる）。

## 端末の時計の補正（0.2.0）

設計は [device-clock.md](./DEVICE-CLOCK.md)。

### 変わるもの

| 対象 | 変更 | 互換性 |
|---|---|---|
| API | すべての応答に `X-Remo-Server-Time`。位置サンプルが任意の `deviceStartedAt` を持てる（`location_chunk` の配列の 8 番目） | D1 マイグレーションなし。古いアプリは `deviceStartedAt` を送らず、受け取っても無視する |
| Web | `deviceStartedAt` を保持し、エクスポート・インポートに含める | 表示は変わらない |
| Android | DB v8（列と表の追加）。記録時と同期前に時刻を補正する | アプリを前の版に戻すと DB を開けない（再インストールが必要） |
| iOS | DB v6（列と表の追加）。同上。時計を戻すと記録が止まる不具合の修正 | 同上 |

### 順番

1. 共通の流れの 1〜2。`just release` も次の 2 と 4 をこの順に行う（3 の確認は自動では行わないので、アップロードの後に確かめる）。
2. **Web と API を先に出す。** アプリが送る `deviceStartedAt` を API が保存できるように、アプリより先にデプロイする（API が古いままでも同期は失敗しないが、元の時刻が保存されない）。Web は API と同時か先に出す。古い Web は `deviceStartedAt` を落とすため、古い Web で「このアカウントにも保存する」を選ぶと、その分の元の時刻がクラウドから消える。
3. デプロイ後、ヘッダーが付いていることを確かめる:
   ```bash
   curl -sI https://<本番API>/api/v1/events/head | grep -i x-remo-server-time
   ```
   （未ログインで 401 でも、ヘッダーは付く）
4. Android・iOS を配布する。

### 出す前の手動確認（時計を変える）

自動テスト（`shared/fixtures/clock` を 3 実装で照合）に加えて、実機かエミュレーターで次を確かめる。

- **Android（エミュレーター）**
  ```bash
  adb root
  adb shell settings put global auto_time 0
  adb shell date 0101000027.00          # 時計を大きくずらす（MMDDhhmmYY.ss）
  # 数分記録してから
  adb shell settings put global auto_time 1   # 時計を戻す
  ```
  オンラインのまま行い、ずらしていた間の記録が正しい時刻に並ぶこと、JSON エクスポートでそれらの記録に `deviceStartedAt`（ずれた時刻）が付いていること、`capture-diagnostics.jsonl` に `clock_corrected` が出ることを確かめる。機内モードで同じことをすると、基準点なしの推定（長く続いた方の時計を正しいとみなす）になる。
- **iOS（実機）**: シミュレーターは Mac の時計を使うため、時計を変える確認は実機で行う。設定 → 一般 → 日付と時刻 →「自動設定」をオフにして 1 時間戻し、数分歩いて記録が止まらないこと、自動設定に戻して同期した後、その間の記録が正しい時刻に並ぶことを確かめる。

### 戻すとき

- API・Web は前の版をデプロイし直せばよい（保存済みの `deviceStartedAt` は古い API では読まれないだけで、害はない）。
- アプリは DB の版が上がっているため、前の版に戻すには再インストールが必要（未バックアップの記録は失われる）。戻す前に同期を済ませる。
