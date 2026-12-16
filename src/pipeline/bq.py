"""BigQuery へのロード。サンドボックス(DML 不可)前提で、日付パーティションの上書きで冪等性を保つ。"""

import json
from collections import defaultdict
from datetime import date, datetime
from pathlib import Path

from google.cloud import bigquery

from . import load


def read_rows(files) -> list[tuple]:
    rows = []

    for f in files:
        payload = json.loads(f.read_text(encoding="utf-8"))
        file_rows = load.parse_rows(payload, f.name)
        rows.extend(file_rows)

    return rows


def dedupe_rows(rows: list[tuple]) -> list[tuple]:
    """(location, observed_at) が同じ行は、後から来たものだけを残す。"""

    latest = {}
    for row in rows:
        location, observed_at, *_ = row
        key = (location, observed_at)
        latest[key] = row
    return list(latest.values())


def group_rows_by_date(rows) -> dict[date, list[tuple]]:
    by_date = defaultdict(list)
    for row in rows:
        d = datetime.fromisoformat(row[1]).date()
        by_date[d].append(row)

    return by_date


def row_to_record(row: tuple) -> dict:
    """1行のタプルを、BigQuery にロードできる辞書にする。"""

    location, observed_at, temperature, precipitation, wind_speed, source_file = row

    return {
        "location": location,
        "observed_at": datetime.fromisoformat(observed_at).isoformat(),
        "temperature_2m": temperature,
        "precipitation": precipitation,
        "wind_speed_10m": wind_speed,
        "source_file": source_file,
    }


def load_partition(
    client: bigquery.Client,
    table_id: str,
    d: date,
    records: list[dict],
    schema: list[bigquery.SchemaField],
) -> None:
    """1日分のレコードで、その日のパーティションを丸ごと置き換える。"""
    job_config = bigquery.LoadJobConfig(
        schema=schema,
        write_disposition=bigquery.WriteDisposition.WRITE_TRUNCATE,
    )
    partition = f"{table_id}${d.strftime('%Y%m%d')}"
    job = client.load_table_from_json(records, partition, job_config=job_config)
    job.result()


def load_files_to_bq(client: bigquery.Client, table_id: str, files: list[Path]) -> int:
    """ファイルを読み、日付ごとにパーティションを上書きロードする。ロードした行数を返す。"""

    rows = read_rows(files)
    rows = dedupe_rows(rows)
    by_date = group_rows_by_date(rows)

    schema = client.get_table(table_id).schema

    total = 0
    for d, day_rows in by_date.items():
        records = []
        for day_row in day_rows:
            record = row_to_record(day_row)
            records.append(record)

        load_partition(client, table_id, d, records, schema)
        total += len(records)

    return total


def latest_date(client: bigquery.Client, table_id: str) -> date | None:
    """地点ごとの最新日付のうち、最も古い日を返す。データがなければ None。"""

    sql = f"""
        select min(max_d) from (
            select max(date(observed_at)) as max_d
            from `{table_id}`
            group by location
        )
    """
    return list(client.query(sql).result())[0][0]
