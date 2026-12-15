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

