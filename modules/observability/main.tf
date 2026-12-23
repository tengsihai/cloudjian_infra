# 可观测与预算
# - 平台告警：API 5xx、CF 5xx、412 冲突、发布失败、Budgets、成本标签
# - 函数日志组与保留期归 backend（部署时对 /aws/lambda/cloudjian-* 设 30 天）
# - 自定义指标统一命名空间 var.project（cloudjian），由 backend EMF / 部署工作流打点，infra 只建告警，不枚举函数
# - 不枚举函数名：新增接口不需要改 infra

locals {
  alarm_emails = var.budget_alert_emails
}

# ————————————————————————————— 告警动作（SNS） —————————————————————————————

resource "aws_sns_topic" "alarms" {
  name = "${var.project}-alarms"

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
  }
}

resource "aws_sns_topic_subscription" "alarms_email" {
  for_each  = toset(local.alarm_emails)
  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = each.value
}

# ————————————————————————————— 5xx / 错误率 —————————————————————————————

# API 5xx（HTTP API Stage）
resource "aws_cloudwatch_metric_alarm" "api_5xx" {
  alarm_name          = "${var.project}-api-5xx"
  alarm_description   = "HTTP API 5xx（dev stage）；401/403/409/412 不在此口径"
  namespace           = "AWS/ApiGateway"
  metric_name         = "5xx"
  dimensions          = { ApiId = var.api_id, Stage = var.api_stage }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 5
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
  }
}

# CloudFront 5xx 错误率
resource "aws_cloudwatch_metric_alarm" "cdn_5xx" {
  alarm_name          = "${var.project}-cdn-5xx"
  alarm_description   = "CloudFront 5xxErrorRate > 5% / 5min"
  namespace           = "AWS/CloudFront"
  metric_name         = "5xxErrorRate"
  dimensions          = { DistributionId = var.cdn_distribution_id, Region = "Global" }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  threshold           = 5
  unit                = "Percent"
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
  }
}

# ————————————————————————————— 412 冲突（独立于 5xx） —————————————————————————————

resource "aws_cloudwatch_log_metric_filter" "conflict_412" {
  name           = "${var.project}-note-conflict-412"
  log_group_name = var.api_access_log_group_name
  # 访问日志为 JSON（apigw_logs format）：只数 412，不进 5xx 告警
  pattern = "{ $.status = 412 }"

  metric_transformation {
    name          = "NoteConflict412"
    namespace     = var.project
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_metric_alarm" "conflict_412" {
  alarm_name          = "${var.project}-note-conflict-412"
  alarm_description   = "If-Match 冲突 412 异常升高（乐观锁打爆）；独立于 5xx"
  namespace           = var.project
  metric_name         = "NoteConflict412"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 30
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
  }
}

# ————————————————————————————— JOB_RUNNING / SHARE_REVOKED（不进 5xx） —————————————————————————————

# backend common.dispatch 以 EMF 在访问日志输出 JobRunning / ShareRevoked（namespace var.project）；infra 只建计数告警
resource "aws_cloudwatch_metric_alarm" "job_running" {
  alarm_name          = "${var.project}-job-running"
  alarm_description   = "JOB_RUNNING 打点升高（任务卡死）；独立计数，不计入 5xx"
  namespace           = var.project
  metric_name         = "JobRunning"
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 2
  threshold           = 50
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "JOB_RUNNING"
  }
}

resource "aws_cloudwatch_metric_alarm" "share_revoked" {
  alarm_name          = "${var.project}-share-revoked"
  alarm_description   = "SHARE_REVOKED 打点（权限抖动）；独立计数，不计入 5xx"
  namespace           = var.project
  metric_name         = "ShareRevoked"
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 2
  threshold           = 40
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "SHARE_REVOKED"
  }
}

# ————————————————————————————— 授权状态转换失败（高优先级） —————————————————————————————
# backend 改密/重置密码/管理员修改用户在暂存、Cognito 结果不明或完成/补偿失败时
# 通过 common.attach_metric 在访问日志内嵌 EMF AuthStateFailed=1；账号按失败关闭保持拒绝。

resource "aws_cloudwatch_metric_alarm" "auth_state_failed" {
  alarm_name          = "${var.project}-auth-state-failed"
  alarm_description   = "授权状态转换失败或结果不明（AuthStateFailed>0）；账号按失败关闭保持拒绝，需管理员重置密码或重试用户修改恢复"
  namespace           = var.project
  metric_name         = "AuthStateFailed"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "AUTH_STATE_FAILED"
  }
}

# ————————————————————————————— S3 桶配置错误（高优先级） —————————————————————————————
# backend S3 封装遇到 NoSuchBucket 抛 S3ConfigError（不再当作对象缺失/404），
# API dispatch / 任务 / 维护 / PDF 渲染日志内嵌 EMF S3ConfigError=1。

resource "aws_cloudwatch_metric_alarm" "s3_config_error" {
  alarm_name          = "${var.project}-s3-config-error"
  alarm_description   = "S3 桶缺失配置错误（S3ConfigError>0）；NoSuchBucket 不再当作 404，需立即核对桶名/桶策略/环境变量"
  namespace           = var.project
  metric_name         = "S3ConfigError"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "S3_CONFIG_ERROR"
  }
}

# ————————————————————————————— 任务失败（异步任务 / 维护 / PDF 渲染） —————————————————————————————
# backend 各 worker 在失败日志行内嵌 EMF（无维度，每次 1），infra 只建告警不枚举函数：
#   MaintenanceFailed：维护函数 status=failed（MAINTENANCE_FAILED）
#   JobFailed：cloudjian-jobs_run 任务终态 failed
#   ExportPdfFailed：cloudjian-export-pdf-run 任务终态 failed
#   PdfRenderFailed：cloudjian-pdf-render 调用失败（PDF_RENDER_FAILED）

resource "aws_cloudwatch_metric_alarm" "maintenance_failed" {
  alarm_name          = "${var.project}-maintenance-failed"
  alarm_description   = "维护任务失败（cloudjian/MaintenanceFailed>0）；daily_reconcile / daily_index_check / weekly_contract 异常"
  namespace           = var.project
  metric_name         = "MaintenanceFailed"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "MAINTENANCE_FAILED"
  }
}

# ————————————————————————————— 维护对账观察（授权 pending / 索引漂移 / 卡住任务） —————————————————————————————
# backend maintenance 每日任务日志行内嵌 EMF（无维度，每次任务运行至多 1）：
#   AuthPendingStale：daily_reconcile 发现 auth_pending 超过 10 分钟或缺少 auth_pending_at
#   IndexDrift：daily_index_check 摘要 diffs > 0（只报告不自动修复，由运维触发重建）
#   StuckJobs：daily_reconcile 扫描并成功重投运行超过 30 分钟的卡住任务

resource "aws_cloudwatch_metric_alarm" "auth_pending_stale" {
  alarm_name          = "${var.project}-auth-pending-stale"
  alarm_description   = "存在陈旧 auth_pending 用户（cloudjian/AuthPendingStale>0）；账号保持失败关闭，需管理员重试用户修改或重置密码"
  namespace           = var.project
  metric_name         = "AuthPendingStale"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "AUTH_PENDING_STALE"
  }
}

resource "aws_cloudwatch_metric_alarm" "index_drift" {
  alarm_name          = "${var.project}-index-drift"
  alarm_description   = "每日索引抽查发现差异（cloudjian/IndexDrift>0）；维护任务只报告不修复，需排查并触发索引重建"
  namespace           = var.project
  metric_name         = "IndexDrift"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "INDEX_DRIFT"
  }
}

resource "aws_cloudwatch_metric_alarm" "stuck_jobs" {
  alarm_name          = "${var.project}-stuck-jobs"
  alarm_description   = "运行超过 30 分钟的卡住任务被重新投递（cloudjian/StuckJobs>0）；确认任务能否继续推进，持续卡住需人工排查"
  namespace           = var.project
  metric_name         = "StuckJobs"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "STUCK_JOBS"
  }
}

resource "aws_cloudwatch_metric_alarm" "job_failed" {
  alarm_name          = "${var.project}-job-failed"
  alarm_description   = "异步任务终态失败（cloudjian/JobFailed>0）；jobs-run 任务置 failed"
  namespace           = var.project
  metric_name         = "JobFailed"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "JOB_FAILED"
  }
}

resource "aws_cloudwatch_metric_alarm" "export_pdf_failed" {
  alarm_name          = "${var.project}-export-pdf-failed"
  alarm_description   = "PDF 导出任务终态失败（cloudjian/ExportPdfFailed>0）；export-pdf-run 任务置 failed"
  namespace           = var.project
  metric_name         = "ExportPdfFailed"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "EXPORT_PDF_FAILED"
  }
}

resource "aws_cloudwatch_metric_alarm" "pdf_render_failed" {
  alarm_name          = "${var.project}-pdf-render-failed"
  alarm_description   = "PDF 渲染调用失败（cloudjian/PdfRenderFailed>0）；Chromium 渲染或 S3 读写失败"
  namespace           = var.project
  metric_name         = "PdfRenderFailed"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
    Metric    = "PDF_RENDER_FAILED"
  }
}

# ————————————————————————————— 发布失败 —————————————————————————————
# backend 部署工作流失败 job 打点（namespace var.project / PublishFailed）；
# 函数未发布前 notBreaching，不轰炸（8.4）。

resource "aws_cloudwatch_metric_alarm" "publish_failed" {
  alarm_name          = "${var.project}-publish-failed"
  alarm_description   = "backend 发布失败打点（PublishFailed>0）；依赖 backend CI 打点"
  namespace           = var.project
  metric_name         = "PublishFailed"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alarms.arn]

  tags = {
    ManagedBy = "terraform"
    Project   = var.project
    Component = "observability"
  }
}

# ————————————————————————————— Budgets —————————————————————————————

resource "aws_budgets_budget" "monthly" {
  name              = var.project
  budget_type       = "COST"
  limit_amount      = tostring(var.budget_monthly_usd)
  limit_unit        = "USD"
  time_unit         = "MONTHLY"
  time_period_start = "2026-01-01_00:00"

  # 有邮箱才挂通知；空列表 = 只建预算（变量注释约定）
  dynamic "notification" {
    for_each = length(local.alarm_emails) > 0 ? [80, 100] : []
    content {
      notification_type          = "ACTUAL"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      comparison_operator        = "GREATER_THAN"
      subscriber_email_addresses = local.alarm_emails
    }
  }

  tags = {
    ManagedBy   = "terraform"
    Project     = var.project
    Component   = "observability"
    Environment = "release"
  }
}

# ————————————————————————————— Cost Allocation Tags —————————————————————————————
# 不激活则账单无法按项目归集。
# 注意：标签键必须先出现在账单里（资源打标后约 24 小时）才能激活，
# 所以激活集合由变量控制，`Component` 等新键等首批账单出来后再加。

resource "aws_ce_cost_allocation_tag" "tags" {
  for_each = toset(var.cost_allocation_tag_keys)

  tag_key = each.value
  status  = "Active"
}
