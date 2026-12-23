#!/usr/bin/env bash
# 结构校验：平台告警面、独立业务指标、Budgets、成本标签。
# 函数日志组与保留期归 backend；infra 不枚举函数名（新增接口不改 infra）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF="$ROOT/modules/observability/main.tf"
ROOT_OBS="$ROOT/observability.tf"
IAM="$ROOT/modules/iam/main.tf"
FAIL=0
err() { echo "FAIL: $*" >&2; FAIL=1; }
ok()  { echo "  ok: $*"; }

[[ -f "$TF" ]] || { err "缺少 $TF"; exit 1; }

# 不枚举函数；不建函数日志组（由 backend 部署时设 30 天）
if grep -q 'lambda_function_names\|log_groups' "$TF"; then
  err "observability 枚举了函数名"
else
  ok "不枚举函数名"
fi
if grep -qE 'resource\s+"aws_cloudwatch_log_group"' "$TF"; then
  err "observability 建了函数日志组（应归 backend）"
else
  ok "无函数日志组"
fi
if grep -q 'lambda_errors' "$TF"; then
  err "仍有每函数 Errors 告警（应归 backend 或聚合）"
else
  ok "无每函数 Errors 告警"
fi
filter_count=$(grep -cE 'resource\s+"aws_cloudwatch_log_metric_filter"' "$TF" || true)
if [[ "$filter_count" -eq 1 ]] && grep -q 'resource "aws_cloudwatch_log_metric_filter" "conflict_412"' "$TF"; then
  ok "仅保留 412 访问日志过滤器"
else
  err "日志过滤器数量 $filter_count（应只剩 412）"
fi

# 告警面
for a in api_5xx cdn_5xx conflict_412 job_running share_revoked auth_state_failed s3_config_error maintenance_failed auth_pending_stale index_drift stuck_jobs job_failed export_pdf_failed pdf_render_failed publish_failed; do
  if grep -q "aws_cloudwatch_metric_alarm\" \"$a\"" "$TF"; then
    ok "告警 ${a}"
  else
    err "缺告警 ${a}"
  fi
done

# 阈值 / 周期 / 连续次数 / notBreaching 逐条对齐文档 07 §2
assert_alarm() { # name key want
  local blk val
  blk=$(awk "/metric_alarm\" \"$1\"/,/^}/" "$TF")
  val=$(echo "$blk" | grep -oE "^\s*$2\s*=\s*[^ #]+" | head -1 | sed -E "s/^\s*$2\s*=\s*//")
  if [[ "$val" == "$3" ]]; then
    ok "$1 $2 = $3"
  else
    err "$1 $2 = ${val:-<缺失>}（应为 $3）"
  fi
}
assert_alarm api_5xx period 300
assert_alarm api_5xx evaluation_periods 1
assert_alarm api_5xx threshold 5
assert_alarm cdn_5xx period 300
assert_alarm cdn_5xx evaluation_periods 2
assert_alarm cdn_5xx threshold 5
assert_alarm conflict_412 period 300
assert_alarm conflict_412 evaluation_periods 3
assert_alarm conflict_412 threshold 30
assert_alarm job_running period 3600
assert_alarm job_running evaluation_periods 2
assert_alarm share_revoked period 3600
assert_alarm share_revoked evaluation_periods 2
assert_alarm auth_state_failed period 300
assert_alarm auth_state_failed evaluation_periods 1
assert_alarm auth_state_failed threshold 0
assert_alarm s3_config_error period 300
assert_alarm s3_config_error evaluation_periods 1
assert_alarm s3_config_error threshold 0
assert_alarm publish_failed period 300
assert_alarm publish_failed evaluation_periods 1
assert_alarm publish_failed threshold 0
assert_alarm maintenance_failed period 300
assert_alarm maintenance_failed evaluation_periods 1
assert_alarm maintenance_failed threshold 0
assert_alarm auth_pending_stale period 300
assert_alarm auth_pending_stale evaluation_periods 1
assert_alarm auth_pending_stale threshold 0
assert_alarm index_drift period 300
assert_alarm index_drift evaluation_periods 1
assert_alarm index_drift threshold 0
assert_alarm stuck_jobs period 300
assert_alarm stuck_jobs evaluation_periods 1
assert_alarm stuck_jobs threshold 0
assert_alarm job_failed period 300
assert_alarm job_failed evaluation_periods 1
assert_alarm job_failed threshold 0
assert_alarm export_pdf_failed period 300
assert_alarm export_pdf_failed evaluation_periods 1
assert_alarm export_pdf_failed threshold 0
assert_alarm pdf_render_failed period 300
assert_alarm pdf_render_failed evaluation_periods 1
assert_alarm pdf_render_failed threshold 0

# 自定义指标统一 namespace = var.project（cloudjian）；publish_failed 不再使用旧命名空间
assert_business_metric() { # alarm metric_name
  local blk
  blk=$(awk "/metric_alarm\" \"$1\"/,/^}/" "$TF")
  if grep -qE 'namespace[[:space:]]*=[[:space:]]*var\.project' <<< "$blk" \
    && grep -qE "metric_name[[:space:]]*=[[:space:]]*\"$2\"" <<< "$blk"; then
    ok "$1 namespace = var.project / metric $2"
  else
    err "$1 namespace/metric 不符（应为 var.project / $2）"
  fi
}
assert_business_metric conflict_412 NoteConflict412
assert_business_metric job_running JobRunning
assert_business_metric share_revoked ShareRevoked
assert_business_metric auth_state_failed AuthStateFailed
assert_business_metric s3_config_error S3ConfigError
assert_business_metric publish_failed PublishFailed
assert_business_metric maintenance_failed MaintenanceFailed
assert_business_metric auth_pending_stale AuthPendingStale
assert_business_metric index_drift IndexDrift
assert_business_metric stuck_jobs StuckJobs
assert_business_metric job_failed JobFailed
assert_business_metric export_pdf_failed ExportPdfFailed
assert_business_metric pdf_render_failed PdfRenderFailed
if grep -q 'CloudJian/PublishFailed' "$TF"; then
  err "observability 仍引用旧命名空间 CloudJian/PublishFailed"
else
  ok "无旧命名空间 CloudJian/PublishFailed"
fi
if grep -qE 'namespace[[:space:]]*=[[:space:]]*var\.project' <<< "$(awk '/log_metric_filter" "conflict_412"/,/^}/' "$TF")"; then
  ok "412 metric filter 命名空间 = var.project"
else
  err "412 metric filter 命名空间不是 var.project"
fi

missing_nb=""
for a in api_5xx cdn_5xx conflict_412 job_running share_revoked auth_state_failed s3_config_error maintenance_failed auth_pending_stale index_drift stuck_jobs job_failed export_pdf_failed pdf_render_failed publish_failed; do
  grep -q 'treat_missing_data[[:space:]]*=[[:space:]]*"notBreaching"' <<< "$(awk "/metric_alarm\" \"$a\"/,/^}/" "$TF")" || missing_nb="$missing_nb $a"
done
if [[ -z "$missing_nb" ]]; then
  ok "十五条告警均 notBreaching"
else
  err "缺 notBreaching:$missing_nb"
fi

# 独立指标：JOB_RUNNING / SHARE_REVOKED / AUTH_STATE_FAILED / S3ConfigError 走 backend EMF 指标
if grep -q 'JobRunning' "$TF" && grep -q 'ShareRevoked' "$TF" && grep -q 'AuthStateFailed' "$TF" && grep -q 'S3ConfigError' "$TF" && grep -q 'MaintenanceFailed' "$TF" && grep -q 'AuthPendingStale' "$TF" && grep -q 'IndexDrift' "$TF" && grep -q 'StuckJobs' "$TF" && grep -q 'JobFailed' "$TF" && grep -q 'ExportPdfFailed' "$TF" && grep -q 'PdfRenderFailed' "$TF"; then
  ok "JobRunning / ShareRevoked / AuthStateFailed / S3ConfigError / MaintenanceFailed / AuthPendingStale / IndexDrift / StuckJobs / JobFailed / ExportPdfFailed / PdfRenderFailed 独立计数"
else
  err "缺独立业务指标"
fi
if grep -q 'metric_name         = "5xx"' "$TF" && grep -q 'NoteConflict412' "$TF"; then
  ok "412 与 5xx 分离"
else
  err "412 未独立"
fi
if grep -qE 'NoteConflict412|JobRunning|ShareRevoked' <<< "$(awk '/metric_alarm" "api_5xx"/,/^}/' "$TF")"; then
  err "api_5xx 告警混入业务计数"
else
  ok "api_5xx 只盯 AWS/ApiGateway 5xx"
fi

# Budgets $5 + 80/100 + 成本标签四键
if grep -q 'budget_monthly_usd' "$TF" && grep -q '\[80, 100\]' "$TF"; then
  ok "Budgets 80%/100% 动态通知"
else
  err "Budgets 阈值通知缺失"
fi
grep -qE 'default\s*=\s*5\b' "$ROOT/modules/observability/variables.tf" \
  && ok "预算默认 5 USD" || err "budget_monthly_usd 默认不是 5"
grep -q 'time_unit\s*=\s*"MONTHLY"' "$TF" \
  && ok "预算周期 = 月" || err "预算 time_unit 不是 MONTHLY"
# 标签键必须先出现在账单里才能激活，故由变量给集合而非硬编码四条
grep -q 'for_each = toset(var.cost_allocation_tag_keys)' "$TF"   && ok "成本标签由变量集合驱动" || err "成本标签未按变量集合生成"
for tag in Project Environment ManagedBy; do
  if grep -q "\"$tag\"" "$ROOT/modules/observability/variables.tf"; then
    ok "成本标签默认含 ${tag}"
  else
    err "成本标签默认缺 ${tag}"
  fi
done

# 访问日志组 30 天（412 过滤器依赖）
if grep -q 'retention_in_days = 30' "$ROOT/apigw_logs.tf"; then
  ok "API 访问日志保留 30 天"
else
  err "访问日志保留期不是 30"
fi

# 根装配 + 变量接线
if grep -q 'module "observability"' "$ROOT_OBS"; then
  ok "根配置装配 module observability"
else
  err "根配置缺 module observability"
fi

# terraform 角色具备云预算/告警/调度权限
for sid in ManageAlarms ManageAlarmTopics ManageBudgets ManageScheduler CostTags; do
  if grep -q "$sid" "$IAM"; then
    ok "IAM ${sid}"
  else
    err "IAM 缺 ${sid}"
  fi
done

# 无 lambda 资源
if grep -qE 'resource\s+"aws_lambda_' "$TF" "$ROOT_OBS" 2>/dev/null; then
  err "observability 出现 aws_lambda_*"
else
  ok "无 aws_lambda_*"
fi

if [[ "$FAIL" -ne 0 ]]; then
  echo "verify_observability_structure: FAILED" >&2
  exit 1
fi
echo "verify_observability_structure: PASSED"
