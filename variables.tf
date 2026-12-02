variable "region" {
  description = "AWS 区域（固定东京）"
  type        = string
  default     = "ap-northeast-1"
}

variable "project" {
  description = "资源名前缀（命名规范：全小写 + 连字符）"
  type        = string
  default     = "cloudjian"
}

variable "enable_vpc" {
  description = <<-EOT
    是否部署 VPC 网络资源。决策：**不建 VPC**，恒为 false。
    置 true 也不会部署任何网络资源——network 模块只保留空模块与接线说明，
    演进时需按 modules/network/README.md 补齐子网/NAT/S3 Endpoint 后再打开。
  EOT
  type        = bool
  default     = false
}

variable "budget_monthly_usd" {
  description = "AWS Budgets 月度阈值（USD），固定 $5"
  type        = number
  default     = 5
}

variable "budget_alert_emails" {
  description = "预算告警收件人（80% / 100% 触发）；空列表则只建预算不订阅"
  type        = list(string)
  default     = []
}

variable "storage_mode" {
  description = <<-EOT
    后端存储读写开关，写入 SSM /cloudjian/storage-mode：
    - s3   ：现状，读 S3；DynamoDB 仅影子写（迁移期）
    - dual ：写 S3 + DynamoDB，读 S3
    - ddb  ：读 DynamoDB，写 DynamoDB（笔记正文仍先写 S3）
    切换只改参数并重发布，不改代码。
  EOT
  type        = string
  default     = "s3"

  validation {
    condition     = contains(["s3", "dual", "ddb"], var.storage_mode)
    error_message = "storage_mode 只能是 s3 / dual / ddb。"
  }
}
