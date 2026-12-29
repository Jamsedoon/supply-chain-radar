variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

# Where /api/* requests go: the backend's load balancer.
# "" = snapshot mode (no /api route); the backend was torn down in Dec 2026.
# After rebuilding infra/main, pass its new load balancer address:
#   terraform apply -var="api_origin_domain=$(terraform -chdir=../main output -raw alb_dns_name)"
variable "api_origin_domain" {
  description = "Load balancer address for /api/*, or empty for snapshot mode"
  type        = string
  default     = ""
}