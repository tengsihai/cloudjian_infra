variable "project" {
  type    = string
  default = "cloudjian"
}

variable "region" {
  type    = string
  default = "ap-northeast-1"
}

variable "data_bucket_arn" {
  description = "数据桶 ARN（storage 模块输出）"
  type        = string
}

variable "artifacts_bucket_arn" {
  description = "制品桶 ARN（backend CI/CD SAM 产物）"
  type        = string
}

variable "cdn_distribution_arn" {
  description = "CloudFront 分发 ARN（invalidation 限定）"
  type        = string
}

variable "cognito_user_pool_arn" {
  description = "用户池 ARN（lambda Cognito 动作限定）"
  type        = string
}

variable "api_id" {
  description = "HTTP API ID（backend 角色注册路由的授权范围）"
  type        = string
}

variable "dynamodb_table_arns" {
  description = "DynamoDB 表 ARN 列表（dynamodb 模块输出）；空列表时不挂 DynamoDB 策略"
  type        = list(string)
  default     = []
}

variable "notes_table_arn" {
  description = "cloudjian-notes 表 ARN（维护角色最小权限）"
  type        = string
}

variable "shares_table_arn" {
  description = "cloudjian-shares 表 ARN（维护角色最小权限）"
  type        = string
}

variable "jobs_table_arn" {
  description = "cloudjian-jobs 表 ARN（维护角色最小权限）"
  type        = string
}

variable "users_table_arn" {
  description = "cloudjian-users 表 ARN（维护角色最小权限）"
  type        = string
}
