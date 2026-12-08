# リリース手順

Web・API・Android・iOS をそろえて出すときの手順。版ごとの注意は `CHANGELOG.md` の「デプロイ時の注意」と、この文書の版ごとの節に書く。

## 共通の流れ

1. **検証**（すべて通ってから先へ進む）
   ```bash
   just check           # API・Web の型検査・テスト・ビルド
   just android-check   # Android のテスト・ビルド
   just ios-check       # iOS のテスト・ビルド
   ```
2. **版を上げる**
   - `CHANGELOG.md` の `[Unreleased]` を `[x.y.z] - YYYY-MM-DD` にし、末尾の比較リンクを足す。
   - iOS: `apps/ios/project.yml` の `MARKETING_VERSION`（x.y.z）と `CURRENT_PROJECT_VERSION`（ストアへ出すたびに +1）を上げる（`apps/ios` のビルド用レシピが `xcodegen generate` で `Remo.xcodeproj` を作り直す）。
   - Android: ビルド時に `-PversionCode=<n> -PversionName=<x.y.z>` を渡す（`versionCode` はストアへ出すたびに +1）。
3. **バックアップ**（D1 の表を書き換えるマイグレーションがある版だけ）: `just api-backup remo-db-backup-<日付>.sql`
4. **Web → API の順にデプロイ**（Web の Worker が `/api/*` を中継し、API は同一サイトの Cookie を前提とするため）
   ```bash
   just web-deploy      # 本番の地図タイルを使うなら tiles= と attribution= を渡す
   just api-deploy      # 未適用の D1 マイグレーションを当ててからデプロイする
   ```
5. **アプリのビルドと配布**
   ```bash
   cd apps/android && ./gradlew assembleRelease -PapiBaseUrl=<本番API> -PversionCode=<n> -PversionName=<x.y.z>
   cd apps/ios && just build-release   # 配布用の署名とアーカイブは Xcode の Organizer で行う
   ```
6. **確認**: 本番の Web にログインして記録が表示されること、各アプリで「今すぐ同期」が成功することを確かめる。
7. **タグ**: `git tag vx.y.z && git push origin vx.y.z`

## 端末の時計の補正（0.2.0）

設計は [DEVICE-CLOCK.md](./DEVICE-CLOCK.md)。

### 変わるもの

| 対象 | 変更 | 互換性 |
|---|---|---|
| API | すべての応答に `X-Remo-Server-Time`。位置サンプルが任意の `deviceStartedAt` を持てる（`location_chunk` の配列の 8 番目） | D1 マイグレーションなし。古いアプリは `deviceStartedAt` を送らず、受け取っても無視する |
| Web | `deviceStartedAt` を保持し、エクスポート・インポートに含める | 表示は変わらない |
| Android | DB v8（列と表の追加）。記録時と同期前に時刻を補正する | アプリを前の版に戻すと DB を開けない（再インストールが必要） |
| iOS | DB v6（列と表の追加）。同上。時計を戻すと記録が止まる不具合の修正 | 同上 |

### 順番

1. 共通の流れの 1〜2。
2. **Web と API を先に出す。** アプリが送る `deviceStartedAt` を API が保存できるように、アプリより先にデプロイする（API が古いままでも同期は失敗しないが、元の時刻が保存されない）。Web は API と同時か先に出す。古い Web は `deviceStartedAt` を落とすため、古い Web で「このアカウントにも保存する」を選ぶと、その分の元の時刻がクラウドから消える。
3. デプロイ後、ヘッダーが付いていることを確かめる:
   ```bash
   curl -sI https://<本番API>/api/v1/events/head | grep -i x-remo-server-time
   ```
   （未ログインで 401 でも、ヘッダーは付く）
4. Android・iOS を配布する。

### 出す前の手動確認（時計を変える）

自動テスト（`fixtures/clock` を 3 実装で照合）に加えて、実機かエミュレーターで次を確かめる。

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
