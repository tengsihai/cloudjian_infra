# DynamoDB 元数据表
# - 按域拆表：notes / dirs / shares / jobs / users
# - Provisioned：默认每表/每个 GSI 2 WCU + 2 RCU；notes 主表 WCU=3、notes.ByOwner RCU=3
#   （容量调高会超出免费额度并产生按小时计费；调低更容易限流）
# - PITR；SSE；TTL（shares 撤销、jobs/锁）
# - 表结构见 docs/backend/共同设计/05-DynamoDB设计.md
# - 搜索倒排仍留 S3 Parquet（方案 A），本模块不建 search 表

locals {
  name = var.project
  tags = merge(var.tags, {
    Component = "dynamodb"
  })
}

# ————————————————————————————— 笔记列表索引 —————————————————————————————
# PK=NOTE#{note_id} / SK=META；GSI 覆盖本人、笔记本、公开三种列表。

resource "aws_dynamodb_table" "notes" {
  name           = "${local.name}-notes"
  billing_mode   = "PROVISIONED"
  read_capacity  = var.read_capacity
  write_capacity = var.notes_write_capacity
  hash_key       = "pk"
  range_key      = "sk"

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  attribute {
    name = "gsi_owner_pk"
    type = "S"
  }

  attribute {
    name = "gsi_owner_sk"
    type = "S"
  }

  attribute {
    name = "gsi_category_pk"
    type = "S"
  }

  attribute {
    name = "gsi_category_sk"
    type = "S"
  }

  attribute {
    name = "gsi_public_pk"
    type = "S"
  }

  attribute {
    name = "gsi_public_sk"
    type = "S"
  }

  global_secondary_index {
    name            = "ByOwner"
    hash_key        = "gsi_owner_pk"
    range_key       = "gsi_owner_sk"
    read_capacity   = var.notes_by_owner_read_capacity
    write_capacity  = var.write_capacity
    projection_type = "ALL"
  }

  global_secondary_index {
    name            = "ByCategory"
    hash_key        = "gsi_category_pk"
    range_key       = "gsi_category_sk"
    read_capacity   = var.read_capacity
    write_capacity  = var.write_capacity
    projection_type = "ALL"
  }

  global_secondary_index {
    name            = "ByPublic"
    hash_key        = "gsi_public_pk"
    range_key       = "gsi_public_sk"
    read_capacity   = var.read_capacity
    write_capacity  = var.write_capacity
    projection_type = "ALL"
  }

  point_in_time_recovery {
    enabled = var.pitr_enabled
  }

  server_side_encryption {
    enabled = true
  }

  deletion_protection_enabled = var.deletion_protection

  tags = local.tags
}

# ————————————————————————————— 笔记本元数据 —————————————————————————————
# PK=DIR#{owner_uuid}#{category_path} / SK=META；空笔记本靠表项存在。

resource "aws_dynamodb_table" "dirs" {
  name           = "${local.name}-dirs"
  billing_mode   = "PROVISIONED"
  read_capacity  = var.read_capacity
  write_capacity = var.write_capacity
  hash_key       = "pk"
  range_key      = "sk"

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  attribute {
    name = "gsi_parent_pk"
    type = "S"
  }

  attribute {
    name = "gsi_parent_sk"
    type = "S"
  }

  attribute {
    name = "gsi_trash_pk"
    type = "S"
  }

  attribute {
    name = "gsi_trash_sk"
    type = "S"
  }

  global_secondary_index {
    name            = "ByParent"
    hash_key        = "gsi_parent_pk"
    range_key       = "gsi_parent_sk"
    read_capacity   = var.read_capacity
    write_capacity  = var.write_capacity
    projection_type = "ALL"
  }

  global_secondary_index {
    name            = "ByTrash"
    hash_key        = "gsi_trash_pk"
    range_key       = "gsi_trash_sk"
    read_capacity   = var.read_capacity
    write_capacity  = var.write_capacity
    projection_type = "ALL"
  }

  point_in_time_recovery {
    enabled = var.pitr_enabled
  }

  server_side_encryption {
    enabled = true
  }

  deletion_protection_enabled = var.deletion_protection

  tags = local.tags
}

# ————————————————————————————— 共享关系 —————————————————————————————
# PK=SHARE#{share_id} / SK=META；ByOwner / ByGrantee 两个方向。
# 撤销后写 ttl，30 天后 TTL 清理。

resource "aws_dynamodb_table" "shares" {
  name           = "${local.name}-shares"
  billing_mode   = "PROVISIONED"
  read_capacity  = var.read_capacity
  write_capacity = var.write_capacity
  hash_key       = "pk"
  range_key      = "sk"

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  attribute {
    name = "gsi_owner_pk"
    type = "S"
  }

  attribute {
    name = "gsi_owner_sk"
    type = "S"
  }

  attribute {
    name = "gsi_grantee_pk"
    type = "S"
  }

  attribute {
    name = "gsi_grantee_sk"
    type = "S"
  }

  global_secondary_index {
    name            = "ByOwner"
    hash_key        = "gsi_owner_pk"
    range_key       = "gsi_owner_sk"
    read_capacity   = var.read_capacity
    write_capacity  = var.write_capacity
    projection_type = "ALL"
  }

  global_secondary_index {
    name            = "ByGrantee"
    hash_key        = "gsi_grantee_pk"
    range_key       = "gsi_grantee_sk"
    read_capacity   = var.read_capacity
    write_capacity  = var.write_capacity
    projection_type = "ALL"
  }

  ttl {
    attribute_name = "ttl"
    enabled        = true
  }

  point_in_time_recovery {
    enabled = var.pitr_enabled
  }

  server_side_encryption {
    enabled = true
  }

  deletion_protection_enabled = var.deletion_protection

  tags = local.tags
}

# ————————————————————————————— 任务与锁 —————————————————————————————
# PK=JOB#{job_id} 或 LOCK#{lock_key} / SK=META；ttl 属性兜底清理。

resource "aws_dynamodb_table" "jobs" {
  name           = "${local.name}-jobs"
  billing_mode   = "PROVISIONED"
  read_capacity  = var.read_capacity
  write_capacity = var.write_capacity
  hash_key       = "pk"
  range_key      = "sk"

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  ttl {
    attribute_name = "ttl"
    enabled        = true
  }

  point_in_time_recovery {
    enabled = var.pitr_enabled
  }

  server_side_encryption {
    enabled = true
  }

  deletion_protection_enabled = var.deletion_protection

  tags = local.tags
}

# ————————————————————————————— 用户 / 偏好 / 团队配置 —————————————————————————————
# PK=USER#{uuid} + SK=REGISTRY|PROFILE；PK=TEAM#CONFIG；PK=USERNAME#{lower}。
# ≤100 人，管理员列表用 Scan 过滤 SK=REGISTRY，不建 GSI。

resource "aws_dynamodb_table" "users" {
  name           = "${local.name}-users"
  billing_mode   = "PROVISIONED"
  read_capacity  = var.read_capacity
  write_capacity = var.write_capacity
  hash_key       = "pk"
  range_key      = "sk"

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  point_in_time_recovery {
    enabled = var.pitr_enabled
  }

  server_side_encryption {
    enabled = true
  }

  deletion_protection_enabled = var.deletion_protection

  tags = local.tags
}
