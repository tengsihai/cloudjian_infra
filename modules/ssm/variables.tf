variable "project" {
  type    = string
  default = "cloudjian"
}

variable "region" {
  description = "写入 /cloudjian/region 的值（同时作为参数值，非资源区域）"
  type        = string
  default     = "ap-northeast-1"
}

variable "bucket" {
  description = "数据桶名 → /cloudjian/bucket"
  type        = string
}

variable "artifacts_bucket" {
  description = "制品桶名 → /cloudjian/artifacts-bucket"
  type        = string
}

variable "cdn_domain" {
  description = "CloudFront 域名 → /cloudjian/cdn-domain"
  type        = string
}

variable "cdn_arn" {
  description = "分发 ARN → /cloudjian/cdn-arn"
  type        = string
}

variable "api_url" {
  description = "HTTP API 基址（含 /dev）→ /cloudjian/api-url"
  type        = string
}

variable "user_pool_id" {
  description = "→ /cloudjian/user-pool-id"
  type        = string
}

variable "client_id" {
  description = "App Client ID → /cloudjian/client-id"
  type        = string
}

variable "lambda_exec_role_arn" {
  description = "→ /cloudjian/lambda-exec-role-arn"
  type        = string
}

variable "lambda_alias" {
  description = "→ /cloudjian/lambda-alias（契约固定 live）"
  type        = string
  default     = "live"
}

variable "api_id" {
  description = "→ /cloudjian/api-id（backend add-permission SourceArn）"
  type        = string
}

variable "api_stage" {
  description = "→ /cloudjian/api-stage（backend add-permission SourceArn 收窄到 stage）"
  type        = string
}

variable "jwt_authorizer_id" {
  description = "→ /cloudjian/jwt-authorizer-id（路由校验期望值）"
  type        = string
}

variable "maintenance_role_arn" {
  description = "→ /cloudjian/maintenance-role-arn（maintenance 函数专用执行角色）"
  type        = string
}

variable "pdf_render_role_arn" {
  description = "→ /cloudjian/pdf-render-role-arn（PDF 渲染函数专用最小权限角色）"
  type        = string
}

variable "dynamodb_notes_table" {
  description = "→ /cloudjian/dynamodb-notes-table"
  type        = string
}

variable "dynamodb_dirs_table" {
  description = "→ /cloudjian/dynamodb-dirs-table"
  type        = string
}

variable "dynamodb_shares_table" {
  description = "→ /cloudjian/dynamodb-shares-table"
  type        = string
}

variable "dynamodb_jobs_table" {
  description = "→ /cloudjian/dynamodb-jobs-table"
  type        = string
}

variable "dynamodb_users_table" {
  description = "→ /cloudjian/dynamodb-users-table"
  type        = string
}

variable "storage_mode" {
  description = "→ /cloudjian/storage-mode（s3 / dual / ddb；默认 ddb，与根变量一致）"
  type        = string
  default     = "ddb"

  validation {
    condition     = contains(["s3", "dual", "ddb"], var.storage_mode)
    error_message = "storage_mode 只能是 s3 / dual / ddb。"
  }
}
