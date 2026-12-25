terraform {
  required_version = ">= 1.7"

  # Partial configuration: the bucket is passed at init time with
  # -backend-config="bucket=<state-bucket>" (see README).
  backend "gcs" {
    prefix = "mcduck-bank/server"
  }

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.12.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = "us-central1"

  # Bill API quota to the project being managed, not the operator's default.
  user_project_override = true
  billing_project       = var.project_id
}
