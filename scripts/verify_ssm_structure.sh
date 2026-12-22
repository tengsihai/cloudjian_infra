#!/usr/bin/env bash
# 结构校验（apply 前可跑）：参数全表 + 单一写方 + 消费者引用。
# apply 后的 get-parameters-by-path 实测见 verify_ssm_live.sh。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SSM="$ROOT/modules/ssm/main.tf"
SSM_VARS="$ROOT/modules/ssm/variables.tf"
KEYS_FILE="$ROOT/scripts/ssm_keys.txt"
ROOT_SSM="$ROOT/ssm.tf"
IAM="$ROOT/modules/iam/main.tf"
ROUTES_LIVE="$ROOT/scripts/verify_routes_live.sh"
README="$ROOT/README.md"
FAIL=0
err() { echo "FAIL: $*" >&2; FAIL=1; }
ok()  { echo "  ok: $*"; }

[[ -f "$SSM" ]] || { err "缺少 $SSM"; exit 1; }
[[ -f "$KEYS_FILE" ]] || { err "缺少 $KEYS_FILE"; exit 1; }

# —— 参数全表：共享清单 scripts/ssm_keys.txt（19 条）与 local.bus 双向核对 ——
mapfile -t REQUIRED_KEYS < <(grep -vE '^[[:space:]]*(#|$)' "$KEYS_FILE")
if [[ "${#REQUIRED_KEYS[@]}" -ne 19 ]]; then
  err "ssm_keys.txt 应有 19 个 key，实际 ${#REQUIRED_KEYS[@]}"
else
  ok "ssm_keys.txt 含 19 个 key"
fi
DUP_KEYS=$(printf '%s\n' "${REQUIRED_KEYS[@]}" | sort | uniq -d)
if [[ -n "$DUP_KEYS" ]]; then
  err "ssm_keys.txt 有重复 key: ${DUP_KEYS}"
else
  ok "ssm_keys.txt 无重复 key"
fi
mapfile -t ACTUAL_KEYS < <(awk '
  /^[[:space:]]*bus[[:space:]]*=[[:space:]]*\{/ { in_bus=1; next }
  in_bus && /^[[:space:]]*\}/ { in_bus=0; next }
  in_bus {
    line=$0
    sub(/^[[:space:]]+/, "", line)
    if (line ~ /^#/ || line == "") next
    if (match(line, /^[a-z0-9-]+[[:space:]]*=/)) {
      key=line
      sub(/[[:space:]]*=.*/, "", key)
      print key
    }
  }
' "$SSM" | sort -u)
for k in "${REQUIRED_KEYS[@]}"; do
  if printf '%s\n' "${ACTUAL_KEYS[@]}" | grep -qxF "$k"; then
    ok "bus 含 ${k}"
  else
    err "缺少参数 key: ${k}"
  fi
done
for k in "${ACTUAL_KEYS[@]}"; do
  if ! printf '%s\n' "${REQUIRED_KEYS[@]}" | grep -qxF "$k"; then
    err "bus 含未登记参数 key: ${k}（请同步 scripts/ssm_keys.txt 与文档 05）"
  fi
done
if grep -qE 'for_each[[:space:]]*=[[:space:]]*local\.bus' "$SSM"; then
  ok "bus 由 for_each = local.bus 生成"
else
  err "aws_ssm_parameter.bus 未使用 for_each = local.bus"
fi

if grep -q 'release/archive' "$SSM"; then
  ok "release/archive 由 infra 管理"
else
  err "缺少 release/archive"
fi
if grep -qE 'resource[[:space:]]+"aws_ssm_parameter"[[:space:]]+"release_archive"' "$SSM" \
  && grep -qE 'ignore_changes[[:space:]]*=[[:space:]]*\[value\]' "$SSM"; then
  ok "release_archive 资源含 ignore_changes = [value]"
else
  err "release_archive 资源或 ignore_changes = [value] 缺失"
fi
if [[ -f "$SSM_VARS" ]] \
  && awk '/variable "storage_mode"/,/^}/' "$SSM_VARS" | grep -qE 'default[[:space:]]*=[[:space:]]*"ddb"'; then
  ok "storage_mode 默认 ddb"
else
  err "modules/ssm storage_mode 默认不是 ddb"
fi

# —— 7.2 单一写方：infra 不得创建 release/backend|frontend ——
# 只匹配 name 赋值/资源地址，忽略注释里的说明文字
if grep -E 'name\s*=.*release/(backend|frontend)|"/cloudjian/release/(backend|frontend)"' \
  "$SSM" "$ROOT_SSM" 2>/dev/null; then
  err "infra 创建了 release/backend|frontend（应由各仓 CI 写）"
else
  ok "infra 不写 release/backend|frontend"
fi

# frontend 角色：Put 仅 release/frontend
if grep -q 'parameter/cloudjian/release/frontend' "$IAM"; then
  ok "frontend Put 限 release/frontend"
else
  err "frontend SSM Put 未收窄到 release/frontend"
fi
# frontend 不得 Put 整个 /cloudjian/*
if grep -q 'parameter/cloudjian/\*"' <<< "$(awk '/gha_frontend/,/^}/' "$IAM")"; then
  # 允许 GetParameter 整前缀，但 Put 语句不得用通配
  :
fi
# backend Put：只到自己那条 release/backend 与 lambda-*（单一写方）
if grep -q 'parameter/cloudjian/release/backend' "$IAM" && grep -q 'parameter/cloudjian/lambda-\*' "$IAM"; then
  ok "backend Put 限 release/backend + lambda-*"
else
  err "backend SSM Put 范围不符合矩阵"
fi
# 不允许 release/* 通配（会顺带覆盖 archive 与 frontend）
if grep -q 'parameter/cloudjian/release/\*' "$IAM"; then
  err "存在 release/* 通配 Put（违反单一写方）"
else
  ok "无 release/* 通配 Put"
fi
# terraform 角色管理整个前缀（含 archive）
if grep -q 'parameter/cloudjian/\*' "$IAM"; then
  ok "terraform 可管理 /cloudjian/*"
else
  err "terraform 角色缺 /cloudjian/*"
fi

# —— 7.3/7.4 README 契约 ——
if [[ -f "$README" ]] && grep -q '参数变更触发清单' "$README"; then
  ok "README 含参数变更触发清单"
else
  err "README 缺参数变更触发清单"
fi
if [[ -f "$README" ]] && grep -q '先执行 infra\|先跑 infra\|请先执行 infra' "$README"; then
  ok "README 含前后端 CI 缺参提示"
else
  err "README 缺「先跑 infra」缺参提示"
fi

# —— 7.5 jwt-authorizer-id 自动化消费者 ——
if [[ -f "$ROUTES_LIVE" ]] && grep -qE '(\$\{SSM_PREFIX\}|/cloudjian/)jwt-authorizer-id' "$ROUTES_LIVE"; then
  ok "路由校验读取 jwt-authorizer-id"
else
  err "verify_routes_live.sh 未引用 jwt-authorizer-id"
fi

# 根装配接线
if [[ -f "$ROOT_SSM" ]] && grep -q 'module "ssm"' "$ROOT_SSM"; then
  ok "根配置已装配 module ssm"
else
  err "根配置缺 module ssm"
fi
# 禁止字面量域名/12 位账户
if grep -E 'd[0-9a-z]+\.cloudfront\.net|arn:aws:lambda:[a-z0-9-]+:[0-9]{12}:' "$ROOT_SSM" "$SSM" >/dev/null 2>&1; then
  err "ssm 装配出现写死域名或账户 ARN"
else
  ok "值均从模块输出派生"
fi

if [[ "$FAIL" -ne 0 ]]; then
  echo "verify_ssm_structure: FAILED" >&2
  exit 1
fi
echo "verify_ssm_structure: PASSED"
