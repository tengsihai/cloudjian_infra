#!/usr/bin/env bash
# 流水线结构校验。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WF="$ROOT/.github/workflows"
FAIL=0
err() { echo "FAIL: $*" >&2; FAIL=1; }
ok()  { echo "  ok: $*"; }

[[ -d "$WF" ]] || { err "缺少 .github/workflows"; exit 1; }

# 必备 workflow
for f in ci.yml deploy.yml release.yml drift.yml state-backup.yml; do
  [[ -f "$WF/$f" ]] && ok "workflow ${f}" || err "缺 workflow ${f}"
done

# —— 9.6 禁 pull_request_target；Action 按 SHA 锁 ——
# 只拦真实触发键（`on:` 段或顶层键），忽略注释里的「禁 pull_request_target」说明
if grep -RhE '^\s*(pull_request_target|on:.*pull_request_target)' "$WF" >/dev/null 2>&1 \
  || grep -RhE '^\s+pull_request_target\s*:' "$WF" >/dev/null 2>&1; then
  err "出现 pull_request_target 触发（公开仓硬性约束）"
else
  ok "无 pull_request_target 触发"
fi

# —— 取 AWS 凭证的 workflow 必须声明 id-token: write ——
for f in "$WF"/*.yml; do
  if grep -q 'role-to-assume' "$f"; then
    if grep -qE 'id-token:[[:space:]]*write' <<< "$(awk '/^permissions:/{p=1;next} p&&/^[A-Za-z]/{p=0} p' "$f")"; then
      ok "$(basename "$f"): 声明 id-token: write"
    else
      err "$(basename "$f") 用 OIDC 但未声明 id-token: write"
    fi
  fi
done

# 所有 uses: 必须是 owner/repo@40hex（忽略本地 action）
BAD_USES=$(grep -RhE '^\s+uses:' "$WF" | grep -vE 'uses:\s+\./' | grep -vE 'uses:\s+[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+@[0-9a-f]{40}\s*(#.*)?$' || true)
if [[ -n "$BAD_USES" ]]; then
  err "Action 未按 40 位 SHA 锁：$BAD_USES"
else
  ok "全部 uses 按 commit SHA 锁"
fi

# —— 凭证 job 必须 environment: release；纯 lint 不得强制 ——
# 带 AWS 凭证的 job 所在 job 块需含 environment: release
python - <<'PY' "$WF" || FAIL=1
import re, sys, pathlib
wf = pathlib.Path(sys.argv[1])
fail = 0
def err(m):
    global fail
    print("FAIL:", m, file=sys.stderr)
    fail = 1
def ok(m):
    print("  ok:", m)

for path in sorted(wf.glob("*.yml")):
    text = path.read_text(encoding="utf-8")
    # 按 job: 顶层键切分（缩进 2 的 job 名）
    # 简化：若文件含 AWS 凭证 step，则每个含该 step 的 job 块必须有 environment: release
    if "configure-aws-credentials" not in text:
        continue
    # 拆 jobs 段
    m = re.search(r"^jobs:\n(.*)$", text, re.M | re.S)
    if not m:
        continue
    jobs_blob = m.group(1)
    # job 定义：行首两空格 + name:
    parts = re.split(r"(?m)^(?=  [A-Za-z0-9_-]+:\s*$)", jobs_blob)
    for part in parts:
        if not part.strip():
            continue
        jm = re.match(r"  ([A-Za-z0-9_-]+):", part)
        if not jm:
            continue
        job = jm.group(1)
        if "configure-aws-credentials" in part:
            if re.search(r"(?m)^\s+environment:\s*release\s*$", part):
                ok(f"{path.name}:{job} environment: release")
            else:
                err(f"{path.name}:{job} 带 AWS 凭证但未声明 environment: release")
        else:
            # 纯 lint 不应有 environment（可选，不强制失败）
            pass
sys.exit(fail)
PY

# —— 9.2 deploy：merged PR 权威校验 + 同 SHA CI 成功门禁 ——
if grep -qE 'gh api.*commits/.*/pulls' "$WF/deploy.yml" && grep -q 'merged_at' "$WF/deploy.yml" && grep -q 'base\.ref' "$WF/deploy.yml"; then
  ok "deploy 用 commits/{sha}/pulls 权威接口校验已合并 PR"
else
  err "deploy 缺 commits/{sha}/pulls 已合并 PR 权威校验（含 merged_at/base.ref）"
fi
if grep -qE 'gh pr list.*--search' "$WF/deploy.yml"; then
  err "deploy 仍使用 gh pr list --search 宽匹配回退"
else
  ok "deploy 无 gh pr list --search 宽匹配回退"
fi
if grep -q 'gh run list' "$WF/deploy.yml" && grep -q -- '--workflow ci.yml' "$WF/deploy.yml" && grep -q -- '--commit' "$WF/deploy.yml" && grep -q 'conclusion' "$WF/deploy.yml"; then
  ok "deploy 等待同 SHA ci.yml 结论（失败/取消中止）"
else
  err "deploy 缺同 SHA ci.yml 成功门禁"
fi
if grep -qE 'actions:[[:space:]]*read' "$WF/deploy.yml"; then
  ok "deploy 声明 actions: read"
else
  err "deploy 未声明 actions: read（无法读取 CI run）"
fi
if grep -qE '^[[:space:]]+push:' "$WF/ci.yml" && grep -A4 -E '^[[:space:]]+push:' "$WF/ci.yml" | grep -qE 'branches:[[:space:]]*\[release\]'; then
  ok "ci.yml 在 push release 触发（deploy 门禁依赖）"
else
  err "ci.yml 未在 push release 触发"
fi
if grep -qE "if:[[:space:]]*github\.event_name == 'pull_request'" "$WF/ci.yml"; then
  ok "ci.yml plan 仅 PR 运行（push release 仅 lint 门禁）"
else
  err "ci.yml plan 未限制 PR 运行（push 门禁可能等待 environment 审批）"
fi
if grep -q 'terraform apply' "$WF/deploy.yml"; then
  ok "deploy 执行 apply"
else
  err "deploy 无 apply"
fi

# —— 9.3 release 零部署 ——
# 只看真正执行的 run 行，忽略自检 grep 字符串
if grep -E '^\s+run:.*terraform (apply|destroy)' "$WF/release.yml" >/dev/null 2>&1; then
  err "release.yml 含 apply/destroy 执行步骤"
else
  ok "release.yml 零部署"
fi
if grep -q '/cloudjian/release/archive' "$WF/release.yml"; then
  ok "release 写 release/archive"
else
  err "release 未写 release/archive"
fi

# —— 9.4 每周漂移（cron 周一，不是每日）——
if grep -q 'cron:' "$WF/drift.yml"; then
  CRON=$(grep -oE 'cron:\s*"[^"]+"' "$WF/drift.yml" | head -1)
  # 每周形态：日字段为 * 或数字，月 * ；且不能是每日 * * * * *
  if echo "$CRON" | grep -qE 'cron:\s*"0 3 \* \* 1"'; then
    ok "drift 每周一 03:00 UTC"
  else
    err "drift cron 非每周（${CRON}）"
  fi
else
  err "drift 无 schedule"
fi
if grep -q 'issues.create' "$WF/drift.yml" || grep -q 'createIssue\|issues.create' "$WF/drift.yml"; then
  ok "drift 有差异开 Issue"
else
  err "drift 未开 Issue"
fi

# —— 9.5 匿名穿透条件 ——
if grep -q 'verify_cdn_matrix' "$WF/deploy.yml"; then
  ok "deploy 可触发匿名穿透"
else
  err "deploy 未接 verify_cdn_matrix"
fi

# —— deploy 不吞路由校验失败（首次 apply 空路由用 --allow-empty 显式放行）——
if grep -qE 'verify_routes_live\.sh[[:space:]]*\|\|[[:space:]]*true' "$WF/deploy.yml"; then
  err "deploy 吞掉了 verify_routes_live 失败（禁止 || true）"
else
  ok "deploy 不吞路由校验失败"
fi
if grep -q 'verify_routes_live.sh --allow-empty' "$WF/deploy.yml"; then
  ok "deploy 路由校验使用 --allow-empty"
else
  err "deploy 未使用 verify_routes_live.sh --allow-empty"
fi

# —— deploy 不写死桶名/不做一次性强删桶步骤；观测与生命周期 live 校验在流水线内 ——
if grep -qE 'aws s3 rb|Purge retired logs bucket|cloudjian-s3-logs' "$WF/deploy.yml"; then
  err "deploy 出现硬编码强删桶步骤（应通过 SSM/参数化并显式开关）"
else
  ok "deploy 无硬编码强删桶步骤"
fi
for live in verify_observability_live.sh verify_lifecycle_live.sh; do
  if grep -q "scripts/${live}" "$WF/deploy.yml"; then
    ok "deploy 执行 ${live}"
  else
    err "deploy 未执行 ${live}"
  fi
done

# —— 9.8 状态备份月度 ——
if grep -q '0 4 1 \* \*' "$WF/state-backup.yml"; then
  ok "state-backup 每月 1 日"
else
  err "state-backup 非月度"
fi
if grep -q 'aws s3 sync' "$WF/state-backup.yml"; then
  ok "state-backup 全量 sync"
else
  err "state-backup 无 s3 sync"
fi

# —— plan 摘要脚本只出计数 ——
if [[ -f "$ROOT/scripts/plan_summary.py" ]]; then
  ok "plan_summary.py 入库"
else
  err "缺 plan_summary.py"
fi

# environment 硬约束写进 README
if grep -q 'environment: release' "$ROOT/README.md"; then
  ok "README 记载 environment: release"
else
  err "README 缺 environment: release 约束"
fi

if [[ "$FAIL" -ne 0 ]]; then
  echo "verify_ci_structure: FAILED" >&2
  exit 1
fi
echo "verify_ci_structure: PASSED"
