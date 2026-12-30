# Remo

Remoは、設定した間隔の位置情報と写真・動画を、日付ごとの地図タイムラインにまとめるアプリです。

## 構成

| パス | 内容 |
| --- | --- |
| `apps/api` | Cloudflare Workers + D1 + R2 + Better Auth。記録と縮小写真の同期 |
| `apps/web` | React + Vite + Leaflet。日付切替付きの地図Timeline |
| `apps/android` | Jetpack Compose。Foreground Serviceによる位置記録と写真ライブラリ |
| `apps/ios` | SwiftUI。Core Locationによる位置記録とPhotoKit |
| `shared` | 全プラットフォーム共通のテスト用 fixture（`fixtures/`）とブランド資産（`assets/brand/`） |
| `scripts` | プラットフォーム横断の開発ツール（エクスポートの集計） |
| `docs` | 設計・仕様・運用手順（索引は [docs/README.md](docs/README.md)） |

## 現在の機能

- 移動中は通常10秒間隔、十分な静止判定後は5分間隔で位置情報を取得（Webはタブ表示中のみ）し、時刻・緯度・経度を保存
- 写真・動画ライブラリを読み込み、撮影日時・EXIF位置をTimelineへ追加
- Android・iOSでは、許可するとヘルスコネクト／ヘルスケアの睡眠（就寝・起床の時刻と時間）を起床した日のTimelineに表示。端末には保存せず、表示とJSONエクスポートのたびに読み取る。ログイン中はクラウドへバックアップし、WebのTimelineでも表示する
- Android・iOSの設定画面に位置情報の許可の状態を表示。「常に許可」でない場合と、おおよその位置だけが許可されている場合は注意を表示し、その場から許可を広げられる
- 写真時刻に近い加工済み位置ログからの補正候補表示と、未確定のEXIF写真の地図・Timeline上での自動配置。地図クリック・緯度経度入力による手動補正（元のEXIF位置を保持）にも対応
- 選択した日付の全位置サンプルを地図上の線で表示し、現在地も表示
- 選択した日付の記録を時刻順に表示。滞在の写真は代表の1枚と合計枚数で大きく表示
- 日付の下に1週間を並べ、位置か写真の記録がある日に印を表示。スワイプで前後の週を見て、日を選ぶとその日へ移動
- 選択日内の近い滞在区間を滞在ポイントとしてまとめ、訪問回数ごとのセクションで表示。Android/iOSでは端末の逆ジオコーディングによるプレイス名・住所も表示
- 地図を「すべて」に切り替えると、全期間の滞在場所を訪問回数順に地図と一覧で表示（過去日の滞在判定は端末内にキャッシュ）
- 滞在地点ごとに全期間の訪問履歴（訪問回数・日数・合計時間・日ごとの滞在時刻）を表示し、日付からその日のタイムラインへ移動
- 滞在の行か訪問履歴から場所に名前（「自宅」「職場」など）を付けると、座標や住所の代わりに表示。範囲（半径）の変更や、近くの場所をまとめる統合にも対応。ログイン中は端末間で同期
- 記録を変えずに Timeline を補正: 飛んだ測位の除外、分かれた滞在をつなげる、移動の途中の滞在を取り消す。補正は日ごとに一覧して取り消せ、端末間で同期（[docs/CORRECTIONS.md](docs/CORRECTIONS.md)）
- ログインしていなくても端末を正本として保存し、閲覧・自動記録・JSONエクスポート／インポートを利用可能。ログイン後は記録・写真・動画のサムネイル・睡眠をクラウドへ自動バックアップし、Webや他デバイスから閲覧可能。バックアップ済みの写真・動画は、端末のライブラリから消してもTimelineにサムネイルで残る。他の端末での写真位置の補正や個別の削除も反映
- テーマ（システム・ライト・ダーク）と言語（日本語・English）を設定で選べる。ログイン中は端末間で同期
- 期間を指定したJSONエクスポート（位置・写真メタデータ）と全データ削除
- 設定から発行したトークンを使い、Claude Code などのAIツールからMCPでバックアップの滞在・移動・場所名・写真（縮小版）・動画のコマを読み取り。「編集可」のトークン（Web・Android・iOSで発行できる）なら、AIが補正の候補を探して適用したり、場所名を登録・統合したり、写真の位置を直したり、記録を削除したりできる（[docs/MCP.md](docs/MCP.md)）
- 設定からのメールアドレス変更（確認メールのリンクで完了）とパスワード変更（他の端末はログアウト）
- パスワード確認付きのアカウント削除（クラウドのバックアップも削除し、端末の記録は残す）

位置情報の自動取得は、初回起動時に何を記録するかを説明したうえで権限を確認し、許可後は自動で開始します（設定から停止できます）。ログインは不要です。移動中10秒、十分な静止判定後5分へ自動で切り替えます（Webはタブ表示中のみ）。取得した位置と元写真は端末へ保存します。設定からログインすると、時刻・位置・枚数、再圧縮したサムネイル（動画は最初の1コマと途中の最大6コマ）、睡眠（読み取りを許可している場合）を自動バックアップします。Android・iOSの設定「動画も低解像度でバックアップ」（既定はオフ）をオンにすると、動画の先頭60秒までを低解像度・音声つきでWi-Fi接続時に送ります（[docs/VIDEO-BACKUP.md](docs/VIDEO-BACKUP.md)）。元の写真と動画はアップロードしません。

## ローカル起動

Node.js 24.22.1（`.nvmrc`）と npm 11 または 12、`just` を使用します。nvm を使う場合は最初に `nvm install && nvm use` を実行してください。

```bash
just setup
just dev       # API（http://localhost:8787）と Web（http://localhost:5173）を起動
```

## 主なコマンド

```bash
just                  # recipe の一覧（module ごと）
just dev              # API と Web の開発サーバーを起動（個別は just api dev / just web dev）
just ios              # simulator 向けに build して起動（just android も同様）
just web check        # module ごとのローカル検証（api / ios / android も同じ形）
just check            # API・Web・iOS・Android をすべて検証
just deploy           # Web → API の順に本番へデプロイ
just release          # 検証してから Web・API をデプロイし、iOS を TestFlight・Android を Play のクローズドテストへ配布（docs/RELEASE.md）
```

`just setup` はロックファイルどおりに依存関係をインストールし、API の `.dev.vars` と Web の `.env` をサンプルから作成します。既存の設定ファイルは上書きしません。Web の開発サーバーは `localhost:5173` で起動し、ポート使用中は停止するため、別ポートへ変わって認証の許可オリジンと食い違うのを防ぎます。

`just api check` / `just web check` で型検査、テスト、ビルド（API はデプロイなし、Web は開発・本番の両方）、`just audit` で開発用も含む npm 依存関係の脆弱性監査を実行できます。Android は `just android check`、iOS は `just ios check`、`just check` はこれらをすべて実行します。GitHub Actions では PR・main への push・週次で API・Web・Android を検証し、Dependabot が npm・Gradle・Actions の更新を提案します。

ローカル確認用のタイムラインデータは [`shared/fixtures/timeline/`](shared/fixtures/timeline/) にあります。Web の「設定 → JSONをインポート」から `*.sample.json` をインポートして使用できます。エクスポートは開始日・終了日を指定でき、写真は画像本体ではなく撮影日時・位置・枚数のメタデータとして含まれます。

エクスポートしたJSONは `just export-report <export.json>`（`python3 scripts/analyze-export.py`）で、日ごとの測位数・精度・間隔・記録の欠落を確認できます。Androidのエクスポートには記録の診断ログが含まれ、モード別の時間と電池消費、滞在を終えた合図、測位1件ごとの種類と飛びなども集計します。`just web timeline-report <export.json>` は、同じJSONからTimelineが作る滞在と移動を日ごとに一覧し、日付・時間帯・出力先を付けると、記録した測位と地図に描く線をSVGに重ねて出力します。

AndroidはAndroid Studioで`apps/android`を開き、iOSは`apps/ios/Remo.xcodeproj`を開いて起動します。
