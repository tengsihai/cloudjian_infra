# EventBridge Scheduler
# 只建调度；目标为可推导 ARN 字符串，不校验函数存在、不建函数（硬性约束 5）。
# maintenance 不挂 API GW，仅 IAM 直调。

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  # 别名固定 live；函数名随 project（线上 cloudjian-maintenance-api）
  maintenance_alias_arn = "arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:${var.project}-maintenance-api:live"

  # 三类调度：task 名由 backend maintenance 解释；调度名随 project，演练栈不碰线上
  schedules = {
    "${var.project}-daily-reconcile" = {
      expr = "cron(0 1 * * ? *)" # 每日 01:00 JST 共享统计 + 过期回收站清理
      task = "daily_reconcile"
      desc = "共享关系统计 + 排队过期回收站清理任务"
    }
    "${var.project}-weekly-contract" = {
      expr = "cron(0 4 ? * MON *)" # 每周一 04:00 JST 契约校验
      task = "weekly_contract"
      desc = "函数版本/别名/Layer ARN 契约校验"
    }
    "${var.project}-daily-index-check" = {
      expr = "cron(0 3 * * ? *)" # 每日 03:00 JST 索引抽查 + 段合并
      task = "daily_index_check"
      desc = "索引抽查 + 搜索段合并（写派生索引）"
    }
  }
}

# 调度组名必须匹配 IAM SourceArn 的 ${var.project}-*（IAM 策略已收窄到该前缀）
resource "aws_scheduler_schedule_group" "main" {
  name = "${var.project}-schedules"

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "scheduler"
  }
}

resource "aws_scheduler_schedule" "this" {
  for_each = local.schedules

  name       = each.key
  group_name = aws_scheduler_schedule_group.main.name

  schedule_expression          = each.value.expr
  schedule_expression_timezone = var.schedule_timezone

  flexible_time_window {
    mode = var.flexible_window_minutes > 0 ? "FLEXIBLE" : "OFF"
    # OFF 时忽略；FLEXIBLE 时生效
    maximum_window_in_minutes = var.flexible_window_minutes > 0 ? var.flexible_window_minutes : null
  }

  description = each.value.desc

  target {
    arn      = local.maintenance_alias_arn
    role_arn = var.scheduler_role_arn

    # task 由 maintenance 按 type 分发；不塞业务数据
    input = jsonencode({
      # 调度器固定发 aws.scheduler；maintenance 接受 aws.scheduler / aws.events（45-维护任务 §2），其它取值拒绝
      source   = "aws.scheduler"
      task     = each.value.task
      schedule = each.key
    })

    retry_policy {
      maximum_retry_attempts       = 2
      maximum_event_age_in_seconds = 3600
    }
  }
  # provider 6.x：aws_scheduler_schedule 无 tags 参数；标签在 group 上
}
