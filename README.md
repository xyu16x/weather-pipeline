# weather-pipeline

![CI](https://github.com/xyu16x/weather-pipeline/actions/workflows/ci.yml/badge.svg)

Open-Meteo の時間別気象データを取得し、DuckDB に載せて dbt で日次マートまで作る小さなデータパイプライン。
データエンジニアリングの基本(取得 → 生データ保存 → ロード → 変換 → テスト)を一通り手を動かして学ぶための個人プロジェクトです。

- 開始: 2026年11月
- 目的: ELT の流れと、冪等性・リトライ・データ品質テストを自分で実装して理解する

## 構成

```
Open-Meteo Archive API
  └─ fetch.py   取得(リトライ+指数バックオフ)→ data/raw/*.json に生のまま保存
      └─ load.py   取得期間を決定(DB の続きから / 期間指定)→ DuckDB raw.weather_hourly へ INSERT OR REPLACE(冪等)
          └─ dbt   staging(整形) → marts(地点×日、地点×月の集計) + seed で地点名の名寄せ + テスト
```

## 使い方

```bash
pip install -r requirements.txt
pip install -e .
```

### DuckDB(手元)

```bash
# 初回: 期間を指定して取得 + ロード
python3 -m pipeline.load --start 2026-11-01 --end 2026-11-15

# 2回目以降: DB の続きから自動で取得(確定値が出るまで約5日遅らせる)
python3 -m pipeline.load

# 欠損日の穴埋め(バックフィル)
python3 -m pipeline.load --start 2026-11-05 --end 2026-11-05
```

### BigQuery

```bash
gcloud auth application-default login                  # 初回のみ
export WEATHER_BQ_TABLE=<project>.weather_raw.weather_hourly

# 初回: 期間を指定して取得 + ロード
python3 -m pipeline.load --target bigquery --start 2026-11-01 --end 2026-11-15

# 2回目以降: BigQuery の続きから自動で取得
python3 -m pipeline.load --target bigquery
```

### 変換とテスト

```bash
# dbt: seed → モデル → テストを依存順に実行
cd dbt_project
export DBT_PROFILES_DIR=.
dbt build                                   # DuckDB(CI もこちら)

export WEATHER_BQ_PROJECT=<project>
dbt build --target bq                       # BigQuery の weather データセットに作成

# Python 側のテスト(ネットワーク不要)
cd .. && pytest
```

## 設計メモ

- **冪等性**: `(location, observed_at)` を主キーに INSERT OR REPLACE。再実行しても行は増えない(テスト済み)。
- **リトライ**: 429 / 5xx / 通信エラーのみ指数バックオフ。400系は即失敗(リトライしても直らないため)。
- **差分取得**: 地点ごとの最新日付のうち最も古い日の翌日から取得する。
  当初は実行日基準で期間を決めていたため、実行間隔が空くと日付が欠損した(11/05, 11/13)。
  最も古い日を起点にすることで、取得に失敗した地点も次回の実行で取り直される。
  他の地点は再取得になるが、INSERT OR REPLACE で重複しない。
- **初回とバックフィル**: 初回は `--start/--end` で期間を明示する(取得範囲をプログラムに勝手に決めさせない)。
  DB が空なのに期間指定がなければ `EmptyTableError` で止める。同じオプションで欠損日の穴埋めもできる。
- **生データ保持**: API レスポンスは加工せず保存。変換は dbt 側で行い、やり直せるようにしている。
- **名寄せ**: 地点表記ゆれ(tokyo / 東京 など)は seed `location_aliases.csv` で吸収。未登録の地点が来たら `assert_all_locations_aliased` が失敗する。
- **データ品質テスト**: 気温レンジ、地点×日・地点×月の一意性、名寄せ漏れ、not null。
- 欠損値(NULL)はそのまま保持し、`temperature_obs_count` で観測数を見えるようにしている。
  月次マートでは `day_count` で月内のデータ日数を出し、日付の欠損に気づけるようにしている。
- **テストで下流を止める**: `dbt run` → `dbt test` ではなく `dbt build` を使う。
  上流のテストが失敗すると下流のマートは作り直されない(SKIP)ため、
  名寄せ漏れなどの不正なデータがマートまで流れない。マートは前回成功時の状態のまま残る
  (「新しいが誤ったデータ」より「古いが正しいデータ」を優先する)。
- **名寄せは inner join**: 未登録の地点を `left join` でマートに残す案もあるが、
  location_id が NULL の行が混ざり利用者が混乱するため採用しない。
  未登録の地点は `assert_all_locations_aliased` で検知し、`dbt build` で下流を止める。
- **ロード先の切り替え**: `--target duckdb|bigquery`。DB ごとに違うのは最新日付の取得(`latest_date`)とロード処理だけで、
  取得期間の計算(`resolve_range`)は共通。BigQuery はサンドボックスで DML が使えないため、
  日付パーティションを WRITE_TRUNCATE で置き換え、ロード前に (location, observed_at) の重複を除いている。
- **dbt の接続先の切り替え**: profiles.yml に dev(DuckDB)と bq(BigQuery)を定義。raw の場所の違いは sources.yml で、
  date_trunc の方言の違いは dbt.date_trunc マクロで吸収し、モデルの SQL は共通にしている。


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
| pytest(リトライ・冪等・パース・取得期間の決定) | 実行済み・通過 |
| fixture データでの dbt build(seed / run / test) | 実行済み・通過(CI でも自動実行) |
| 実 API からの取得 | 確認済み(WSL 環境で実行) |

## 進捗と今後

- [x] 手元で実 API に対して初回実行する
- [x] 取得期間の差分化(前回ロード済みの日付以降のみ取得)
- [x] ロード対象を今回取得したファイルのみにする(以前は data/raw/ を毎回全件ロードしていた)
- [x] CI(GitHub Actions で pytest / dbt build を自動実行)
- [x] 地点×月の集計マート(mart_monthly_weather)
- [x] BigQuery への移行(raw のロード、差分取得、dbt の実行、パーティションとスキャン量の比較)
- [ ] Terraform による GCP リソースの構成管理(データセット、GitHub Actions 用のサービスアカウントと権限)
- [ ] 日次実行(GitHub Actions の cron で取得 → BigQuery へロード → dbt build。認証は Terraform で作成したサービスアカウントを使う)
- [ ] マートを使った可視化 or 簡単な分析クエリ

## データ出典・利用条件

気象データ: [Open-Meteo.com](https://open-meteo.com/) — [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)。
無料 API は非商用利用向け。本リポジトリは学習目的の個人利用です。
