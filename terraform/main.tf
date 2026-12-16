terraform {
  required_version = ">= 1.5"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = "asia-northeast1"
}

variable "project_id" {
  type        = string
  description = "GCP のプロジェクトID"
}

locals {
  # サンドボックスでは、テーブルとパーティションは60日で自動削除される
  sandbox_expiration_ms = 60 * 24 * 60 * 60 * 1000 # 60日
}

resource "google_bigquery_dataset" "raw" {
  dataset_id = "weather_raw"
  location   = "asia-northeast1"

  default_table_expiration_ms     = local.sandbox_expiration_ms
  default_partition_expiration_ms = local.sandbox_expiration_ms
}

resource "google_bigquery_dataset" "dbt" {
  dataset_id = "weather"
  location   = "asia-northeast1"

  default_table_expiration_ms     = local.sandbox_expiration_ms
  default_partition_expiration_ms = local.sandbox_expiration_ms
}

resource "google_service_account" "github_actions" {
  account_id   = "github-actions-pipeline"
  display_name = "GithubActions日次実行（weather-pipeline）"
}

resource "google_project_iam_member" "github_actions_job_user" {
  project = var.project_id
  role    = "roles/bigquery.jobUser"
  member  = google_service_account.github_actions.member
}

resource "google_bigquery_dataset_iam_member" "github_actions_raw_editor" {
  dataset_id = google_bigquery_dataset.raw.dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = google_service_account.github_actions.member
}

resource "google_bigquery_dataset_iam_member" "github_actions_dbt_editor" {
  dataset_id = google_bigquery_dataset.dbt.dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = google_service_account.github_actions.member
}

resource "google_bigquery_table" "weather_hourly" {
  dataset_id = google_bigquery_dataset.raw.dataset_id
  table_id   = "weather_hourly"

  time_partitioning {
    type  = "DAY"
    field = "observed_at"
  }

  clustering = ["location"]

  schema = jsonencode([
    { name = "location", type = "STRING", mode = "REQUIRED" },
    { name = "observed_at", type = "DATETIME", mode = "REQUIRED" },
    { name = "temperature_2m", type = "FLOAT64", },
    { name = "precipitation", type = "FLOAT64", },
    { name = "wind_speed_10m", type = "FLOAT64", },
    { name = "source_file", type = "STRING", },
  ])
}