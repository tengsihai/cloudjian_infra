#!/usr/bin/env bash
# 实测校验（apply 后）：调度、日志组保留、告警、预算、成本标签。
#
# 用法：
#   ./scripts/verify_observability_live.sh
#   CJ_PROJECT=cloudjian-drill ./scripts/verify_observability_live.sh   # 演练栈
set -euo pipefail

REGION="${AWS_REGION:-ap-northeast-1}"
PROJECT="${CJ_PROJECT:-cloudjian}"

echo "==> scheduler / logs / alarms / budget @ ${REGION} (project=${PROJECT})"

GROUPS_JSON=$(aws scheduler list-schedule-groups --region "$REGION" --output json)
SCHEDULES_JSON=$(aws scheduler list-schedules --region "$REGION" --output json)
ALARMS_JSON=$(aws cloudwatch describe-alarms \
  --alarm-name-prefix "${PROJECT}-" \
  --region "$REGION" --output json)
LOGS_JSON=$(aws logs describe-log-groups \
  --log-group-name-prefix "${PROJECT}-" \
  --region "$REGION" --output json)
if ! BUDGET_JSON=$(aws budgets describe-budgets \
     --account-id "$(aws sts get-caller-identity --query Account --output text)" \
     --region "$REGION" --output json); then
  echo "FAIL: 取不到预算列表（budgets:DescribeBudgets）" >&2
  exit 1
fi
TAGS_JSON=$(aws ce list-cost-allocation-tags --region us-east-1 --output json 2>/dev/null \
  || aws ce list-cost-allocation-tags --output json)

python - "$GROUPS_JSON" "$SCHEDULES_JSON" "$ALARMS_JSON" "$LOGS_JSON" "$BUDGET_JSON" "$TAGS_JSON" "$PROJECT" <<'PY'
import json, sys

groups = json.loads(sys.argv[1])
schedules = json.loads(sys.argv[2])
alarms = json.loads(sys.argv[3])
logs = json.loads(sys.argv[4])
budgets = json.loads(sys.argv[5])
tags = json.loads(sys.argv[6])
project = sys.argv[7]

fail = 0
def ok(m): print("  ok:", m)
def err(m):
    global fail
    print("FAIL:", m, file=sys.stderr)
    fail = 1

# 调度组
gnames = [g.get("Name") for g in groups.get("ScheduleGroups", [])]
group_name = f"{project}-schedules"
if group_name in gnames:
    ok(f"调度组存在 {group_name}")
else:
    err(f"缺调度组 {group_name}: {gnames}")

# 三条调度
snames = {s.get("Name") for s in schedules.get("Schedules", [])}
for name in (
    f"{project}-daily-reconcile",
    f"{project}-weekly-contract",
    f"{project}-daily-index-check",
):
    if name in snames:
        ok(f"调度存在 {name}")
    else:
        err(f"缺调度 {name}")

# 目标 ARN（若 get-schedule 可拿到）
# list 不含 Target，逐条 get
import subprocess, os
region = os.environ.get("AWS_REGION", "ap-northeast-1")
for name in sorted(snames):
    if not name.startswith(f"{project}-"):
        continue
    out = subprocess.check_output(
        ["aws", "scheduler", "get-schedule", "--name", name,
         "--group-name", group_name,
         "--region", region, "--output", "json"],
        text=True,
    )
    sch = json.loads(out)
    arn = sch.get("Target", {}).get("Arn", "")
    if arn.endswith(f":function:{project}-maintenance-api:live"):
        ok(f"{name} → {project}-maintenance-api:live")
    else:
        err(f"{name} 目标 ARN={arn}")

# 访问日志组 30 天（函数日志组由 backend 部署时设置）
by_lg = {g.get("logGroupName"): g for g in logs.get("logGroups", [])}
log_group = f"{project}-api-access"
lg = by_lg.get(log_group)
if not lg:
    # apigw_logs 在 infra；名字随 project
    err(f"缺访问日志组 {log_group}")
elif lg.get("retentionInDays") != 30:
    err(f"{log_group} retention={lg.get('retentionInDays')} (want 30)")
else:
    ok(f"{log_group} retention=30")

# 告警
anames = {a["AlarmName"] for a in alarms.get("MetricAlarms", [])}
for a in (
    f"{project}-api-5xx",
    f"{project}-cdn-5xx",
    f"{project}-note-conflict-412",
    f"{project}-job-running",
    f"{project}-share-revoked",
    f"{project}-auth-state-failed",
    f"{project}-s3-config-error",
    f"{project}-maintenance-failed",
    f"{project}-auth-pending-stale",
    f"{project}-index-drift",
    f"{project}-stuck-jobs",
    f"{project}-job-failed",
    f"{project}-export-pdf-failed",
    f"{project}-pdf-render-failed",
    f"{project}-publish-failed",
):
    if a in anames:
        ok(f"告警 {a}")
    else:
        err(f"缺告警 {a}")
# 业务指标告警必须指向统一命名空间 project（var.project）与约定指标名
by_alarm = {a.get("AlarmName"): a for a in alarms.get("MetricAlarms", [])}
for a, metric in (
    (f"{project}-note-conflict-412", "NoteConflict412"),
    (f"{project}-job-running", "JobRunning"),
    (f"{project}-share-revoked", "ShareRevoked"),
    (f"{project}-auth-state-failed", "AuthStateFailed"),
    (f"{project}-s3-config-error", "S3ConfigError"),
    (f"{project}-maintenance-failed", "MaintenanceFailed"),
    (f"{project}-auth-pending-stale", "AuthPendingStale"),
    (f"{project}-index-drift", "IndexDrift"),
    (f"{project}-stuck-jobs", "StuckJobs"),
    (f"{project}-job-failed", "JobFailed"),
    (f"{project}-export-pdf-failed", "ExportPdfFailed"),
    (f"{project}-pdf-render-failed", "PdfRenderFailed"),
    (f"{project}-publish-failed", "PublishFailed"),
):
    item = by_alarm.get(a)
    if not item:
        continue
    if item.get("Namespace") == project and item.get("MetricName") == metric:
        ok(f"{a} → {project}/{metric}")
    else:
        err(f"{a} 指向 {item.get('Namespace')}/{item.get('MetricName')}（应为 {project}/{metric}）")
# 预算
bl = budgets.get("Budgets", [])
bj = next((b for b in bl if b.get("BudgetName") == project), None)
if not bj:
    err(f"缺预算 {project}")
else:
    amt = float(bj["BudgetLimit"]["Amount"])
    if amt != 5.0:
        err(f"预算限额 {amt} != 5")
    else:
        ok("预算 $5/月")
    notifs = bj.get("Notifications", [])
    # 有邮箱时 80/100；无邮箱时可能 0 条
    if notifs:
        th = sorted({int(n["Threshold"]) for n in notifs})
        if th == [80, 100]:
            ok("预算通知 80%/100%")
        else:
            err(f"预算阈值 {th}")
    else:
        ok("预算无邮件订阅（变量为空，控制台可补）")

# 成本标签 Active：默认变量激活 Project / Environment / ManagedBy；
# Component、Repository 需等账单出现标签键后再加入 cost_allocation_tag_keys，缺失仅告警不失败。
active = {
    t["TagKey"] for t in tags.get("CostAllocationTags", [])
    if t.get("Status") == "Active"
}
for k in ("Project", "Environment", "ManagedBy"):
    if k in active:
        ok(f"成本标签 {k} Active")
    else:
        err(f"成本标签 {k} 未激活")
for k in ("Component", "Repository"):
    if k in active:
        ok(f"成本标签 {k} Active")
    else:
        print(f"  warn: 成本标签 {k} 未激活（默认变量未包含；账单出现该键后加入 cost_allocation_tag_keys）")

sys.exit(fail)
PY
