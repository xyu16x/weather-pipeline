# weather-pipeline

![CI](https://github.com/xyu16x/weather-pipeline/actions/workflows/ci.yml/badge.svg)

Open-Meteo の時間別気象データを取得し、BigQuery にロードして dbt で日次・月次マートまで作るデータパイプライン。
GitHub Actions で毎日自動実行し、GCP のリソースは Terraform で管理している。
データエンジニアリングの基本(取得 → 生データ保存 → ロード → 変換 → テスト → 定期実行)を一通り手を動かして学ぶための個人プロジェクトです。

- 開始: 2026年11月
- 目的: ELT の流れと、冪等性・差分取得・データ品質テスト・IaC・定期実行を自分で実装して理解する

## 構成

```
GitHub Actions(毎日 7:00 JST、Workload Identity 連携で GCP に認証)
  └─ fetch.py   Open-Meteo Archive API から取得(リトライ+指数バックオフ)→ data/raw/*.json に生のまま保存
      └─ load.py   取得期間を決定(DB の続きから / 期間指定)→ BigQuery(または DuckDB)の raw.weather_hourly にロード
          └─ dbt   staging(整形) → marts(地点×日、地点×月の集計) + seed で地点名の名寄せ + テスト

Terraform: BigQuery のデータセット・raw テーブル、GitHub Actions 用のサービスアカウント・権限・Workload Identity 連携
```

## 使い方

### 準備

```bash
pip install -r requirements.txt
pip install -e .

cp .env.example .env            # プロジェクトIDを書き換える
set -a && source .env && set +a
gcloud auth application-default login   # 初回のみ
```

### インフラの作成(BigQuery を使う場合は最初に実行)

```bash
cd terraform
terraform init
terraform plan
terraform apply
```

データセット・raw テーブルは Terraform が作る。Python と dbt はテーブルを作らないため、先に `apply` しておく。

### 取得とロード

```bash
# BigQuery
python3 -m pipeline.load --target bigquery --start 2026-11-01 --end 2026-11-15   # 初回: 期間を指定
python3 -m pipeline.load --target bigquery                                       # 2回目以降: 続きから自動で取得

# DuckDB(手元で試す場合)
python3 -m pipeline.load --start 2026-11-01 --end 2026-11-15
python3 -m pipeline.load

# 欠損日の穴埋め(バックフィル)
python3 -m pipeline.load --target bigquery --start 2026-11-05 --end 2026-11-05
```

### 変換とテスト

```bash
# dbt: seed → モデル → テストを依存順に実行
cd dbt_project
export DBT_PROFILES_DIR=.
dbt build --target bq     # BigQuery
dbt build                 # DuckDB(CI はこちら)

# Python 側のテスト(ネットワーク不要)
cd .. && pytest
```

### 日次実行(GitHub Actions)

`.github/workflows/daily.yml` が毎日 UTC 22:00(日本時間 7:00)に「取得 → BigQuery へロード → dbt build」を実行する。
Actions の画面から手動実行もできる。リポジトリの Variables に以下を登録しておく。

| 名前 | 値 |
|---|---|
| `WEATHER_BQ_PROJECT` | GCP のプロジェクトID |
| `GCP_WORKLOAD_IDENTITY_PROVIDER` | `terraform output -raw workload_identity_provider` の値 |
| `GCP_SERVICE_ACCOUNT` | `terraform output -raw service_account_email` の値 |

## 設計メモ

### データの取得とロード

- **冪等性**: 何度実行しても結果が同じになるようにしている。
  DuckDB は `(location, observed_at)` を主キーに INSERT OR REPLACE。
  BigQuery はサンドボックスで DML が使えないため、日付パーティションをロードジョブの WRITE_TRUNCATE で丸ごと置き換える。
  同じ日の3地点はまとめて1回でロードし、期間が重なる raw ファイルによる重複はロード前に除いている。
- **リトライ**: 429 / 5xx / 通信エラーのみ指数バックオフ。400系は即失敗(リトライしても直らないため)。
- **差分取得**: 地点ごとの最新日付のうち最も古い日の翌日から取得する。
  当初は実行日基準で期間を決めていたため、実行間隔が空くと日付が欠損した(11/05, 11/13)。
  最も古い日を起点にすることで、取得に失敗した地点も次回の実行で取り直される。
- **初回とバックフィル**: 初回は `--start/--end` で期間を明示する(取得範囲をプログラムに勝手に決めさせない)。
  DB が空なのに期間指定がなければ `EmptyTableError` で止める。
- **ロード先の切り替え**: `--target duckdb|bigquery`。DB ごとに違うのは最新日付の取得(`latest_date`)とロード処理だけで、
  取得期間の計算(`resolve_range`)は共通。DB に依存しないため、境界値まで DB なしでテストしている。
- **生データ保持**: API レスポンスは加工せず保存。変換は dbt 側で行い、やり直せるようにしている。

### 変換とデータ品質

- **名寄せ**: 地点表記ゆれ(tokyo / 東京 など)は seed `location_aliases.csv` で吸収。未登録の地点が来たら `assert_all_locations_aliased` が失敗する。
- **名寄せは inner join**: 未登録の地点を `left join` でマートに残す案もあるが、location_id が NULL の行が混ざり利用者が混乱するため採用しない。
- **データ品質テスト**: 気温レンジ、地点×日・地点×月の一意性、名寄せ漏れ、not null。
  欠損値(NULL)はそのまま保持し、`temperature_obs_count` で観測数、月次マートの `day_count` で月内のデータ日数を見えるようにしている。
- **テストで下流を止める**: `dbt build` を使い、上流のテストが失敗したら下流のマートを作り直さない(SKIP)。
  「新しいが誤ったデータ」より「古いが正しいデータ」を優先する。
- **dbt の接続先の切り替え**: profiles.yml に dev(DuckDB)と bq(BigQuery)を定義。raw の場所の違いは sources.yml で、
  date_trunc の方言の違いは dbt.date_trunc マクロで吸収し、モデルの SQL は共通にしている。

### インフラと認証

- **Terraform で管理するもの**: BigQuery のデータセット・raw テーブル(スキーマ、パーティション、クラスタリング)、
  GitHub Actions 用のサービスアカウントと権限、Workload Identity 連携、必要な API の有効化。
  既存のデータセットとテーブルは `terraform import` で取り込んだ。
- **器と中身で責任を分ける**: データセットと raw テーブルは Terraform、dbt のテーブルは dbt が作る。
  Python はテーブルを作らず、ロード時の列定義は Terraform が作ったテーブルから読み取る(スキーマの定義を1か所にするため)。
- **サンドボックスの60日設定**: テーブルとパーティションは60日で自動削除される。この設定は実際の状態に合わせて Terraform に明記している。
- **鍵を使わない認証**: GitHub Actions からは Workload Identity 連携で認証し、サービスアカウントの鍵ファイルは作らない。
  このリポジトリ(xyu16x/weather-pipeline)からの実行だけがサービスアカウントになれる。
- **最小権限**: サービスアカウントには、BigQuery のジョブ実行権限と、2つのデータセットの編集権限だけを付与。
  データセットやテーブルの作成は人が Terraform で行うため、日次実行には作成権限を渡していない。
- **設定値の渡し方**: プロジェクトIDなど環境ごとの値はコードに書かず、手元では `.env`、GitHub Actions では Variables から環境変数で渡す。

## パーティションとスキャン量の計測

BigQuery の raw テーブルで、同じ集計を書き方を変えて実行し、処理量(実行前の見積もり)を比較した。

| クエリ | 処理量 | 比較 |
|---|---|---|
| 東京の平均気温(日付で絞らない) | 35.25 KB | 基準 |
| 同上、1日分に絞る(`observed_at` の範囲指定) | 1.66 KB | 約95%減 |
| 同上、1日分に絞る(`date(observed_at) =`) | 1.66 KB | 範囲指定と同じ |
| 全列を取得(`select *`、日付で絞らない) | 167.25 KB | 約4.7倍 |

- 日付で絞るとパーティションプルーニングが効き、対象の区画だけを読む
- BigQuery は列指向のため、`select *` は使わない列まで読む。必要な列だけを指定する
- データ量が小さいため料金差はまだ出ないが、読む量の比率はデータが増えても変わらない

## 動作確認の状況

| 項目 | 状況 |
|---|---|
| pytest(リトライ・冪等・パース・取得期間の決定・行の変換と重複除去) | 実行済み・通過(CI でも自動実行) |
| fixture データでの dbt build(DuckDB) | 実行済み・通過(CI でも自動実行) |
| BigQuery へのロードと dbt build | 確認済み |
| GitHub Actions での日次実行 | 手動実行で確認済み(取得 → ロード → dbt build) |

## 進捗と今後

- [x] 手元で実 API に対して初回実行する
- [x] 取得期間の差分化(前回ロード済みの日付以降のみ取得)
- [x] ロード対象を今回取得したファイルのみにする
- [x] CI(GitHub Actions で pytest / dbt build を自動実行)
- [x] 地点×月の集計マート(mart_monthly_weather)
- [x] BigQuery への移行(raw のロード、差分取得、dbt の実行、パーティションとスキャン量の比較)
- [x] Terraform による GCP リソースの構成管理(データセット、テーブル、サービスアカウントと権限、Workload Identity 連携)
- [x] 日次実行(GitHub Actions の cron で取得 → BigQuery へロード → dbt build)
- [ ] raw を取得日時付きの追記にし、重複除去を dbt の staging(QUALIFY)に移す
- [ ] ruff による静的チェックを CI に追加
- [ ] マートを使った可視化 or 簡単な分析クエリ

## データ出典・利用条件

気象データ: [Open-Meteo.com](https://open-meteo.com/) — [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)。
無料 API は非商用利用向け。本リポジトリは学習目的の個人利用です。