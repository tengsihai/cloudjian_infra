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
  description = "是否开启 point-in-time recovery（35 天）"
  type        = bool
  default     = true
}
