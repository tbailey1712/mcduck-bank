output "deployer_email" {
  description = "GitHub environment variable GCP_DEPLOYER_EMAIL (service account the workflow impersonates)."
  value       = google_service_account.deployer.email
}

output "workload_identity_provider" {
  description = "GitHub environment variable GCP_WORKLOAD_IDENTITY_PROVIDER (full provider resource name)."
  value       = google_iam_workload_identity_pool_provider.github.name
}
