variable "project" {
  description = "资源名前缀（命名规范：全小写 + 连字符）"
  type        = string
  default     = "cloudjian"
}

variable "tags" {
  description = "附加标签（provider default_tags 之外）"
  type        = map(string)
  default     = {}
}

variable "deletion_protection" {
  description = "生产表删除保护；演练栈可置 false"
  type        = bool
  default     = true
}

variable "pitr_enabled" {
  description = <<-EOT
    是否开启 point-in-time recovery（35 天）。
    默认关闭：PITR 按表大小计费且不在免费额度内；切换/迁移前用按需备份兜底。
  EOT
  type        = bool
  default     = false
}

variable "read_capacity" {
  description = <<-EOT
    Provisioned 模式下每张表 / 每个 GSI 的 RCU。
    当前 5 张表 + 7 个 GSI = 12 个容量单元；默认 2，总 24 RCU，落在免费额度 25 内。
    调高会超出免费额度并产生按小时计费；调低会更容易限流。
  EOT
  type        = number
  default     = 2

  validation {
    condition     = var.read_capacity >= 1
    error_message = "read_capacity 必须 ≥ 1。"
  }
}

variable "write_capacity" {
  description = "Provisioned 模式下每张表 / 每个 GSI 的 WCU；默认 2，总 24 WCU。"
  type        = number
  default     = 2

  validation {
    condition     = var.write_capacity >= 1
    error_message = "write_capacity 必须 ≥ 1。"
  }
}
