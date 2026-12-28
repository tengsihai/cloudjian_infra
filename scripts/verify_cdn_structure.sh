#!/usr/bin/env bash
# 结构校验：CloudFront 安全响应头策略与 S3 桶 CORS。
#   - 存在 aws_cloudfront_response_headers_policy 且五类安全头齐全
#   - 默认 behavior 与公开图 ordered behavior 都挂同一策略
#   - .checkov.yaml 不再跳过 CKV2_AWS_32（由 checkov 兜底）
#   - S3 桶 CORS 放行浏览器直传所需方法（含 presigned POST 的 POST）并暴露 ETag
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF="$ROOT/modules/cdn/main.tf"
FAIL=0
err() { echo "FAIL: $*" >&2; FAIL=1; }
ok()  { echo "  ok: $*"; }

[[ -f "$TF" ]] || { err "缺少 $TF"; exit 1; }

if ! grep -qE 'resource\s+"aws_cloudfront_response_headers_policy"' "$TF"; then
  err "缺 aws_cloudfront_response_headers_policy"
  exit 1
fi
ok "存在安全响应头策略"

POLICY=$(awk '/resource "aws_cloudfront_response_headers_policy"/,/^}/' "$TF")

for block in content_type_options frame_options referrer_policy strict_transport_security xss_protection; do
  if grep -qE "^[[:space:]]*${block}[[:space:]]*\{" <<< "$POLICY"; then
    ok "security_headers_config 含 ${block}"
  else
    err "security_headers_config 缺 ${block}"
  fi
done

grep -qE 'frame_option[[:space:]]*=[[:space:]]*"SAMEORIGIN"' <<< "$POLICY" \
  && ok "X-Frame-Options = SAMEORIGIN" || err "frame_option 不是 SAMEORIGIN"
grep -qE 'referrer_policy[[:space:]]*=[[:space:]]*"strict-origin-when-cross-origin"' <<< "$POLICY" \
  && ok "Referrer-Policy = strict-origin-when-cross-origin" || err "referrer_policy 不是 strict-origin-when-cross-origin"
grep -qE 'access_control_max_age_sec[[:space:]]*=[[:space:]]*31536000\b' <<< "$POLICY" \
  && ok "HSTS max-age = 31536000" || err "HSTS max-age 不是 31536000"
grep -qE 'include_subdomains[[:space:]]*=[[:space:]]*true' <<< "$POLICY" \
  && ok "HSTS includeSubDomains 开启" || err "HSTS include_subdomains 未开启"
grep -qE 'preload[[:space:]]*=[[:space:]]*true' <<< "$POLICY" \
  && ok "HSTS preload 开启" || err "HSTS preload 未开启"
grep -qE 'protection[[:space:]]*=[[:space:]]*true' <<< "$POLICY" \
  && ok "XSS protection 开启" || err "xss_protection.protection 未开启"
grep -qE 'mode_block[[:space:]]*=[[:space:]]*true' <<< "$POLICY" \
  && ok "XSS mode_block 开启" || err "xss_protection.mode_block 未开启"

# 每条 behavior 都必须挂 response_headers_policy_id（防止新增 behavior 漏挂）
DEFAULT=$(awk '/default_cache_behavior[[:space:]]*\{/,/^  \}/' "$TF")
ORDERED=$(awk '/ordered_cache_behavior[[:space:]]*\{/,/^  \}/' "$TF")
for name in DEFAULT ORDERED; do
  block="${!name}"
  if [[ -z "$block" ]]; then
    err "未找到 ${name} behavior 块"
  elif grep -qE 'response_headers_policy_id[[:space:]]*=[[:space:]]*aws_cloudfront_response_headers_policy\.' <<< "$block"; then
    ok "${name} behavior 挂载安全响应头策略"
  else
    err "${name} behavior 未挂 response_headers_policy_id"
  fi
done

# checkov 不得再跳过 CKV2_AWS_32（无理由放宽）
if grep -qE '^[[:space:]]*-[[:space:]]*CKV2_AWS_32[[:space:]]*$' "$ROOT/.checkov.yaml"; then
  err ".checkov.yaml 仍跳过 CKV2_AWS_32"
else
  ok ".checkov.yaml 未跳过 CKV2_AWS_32"
fi

# —— S3 桶 CORS（根 policy.tf）：缺 POST 时 presigned POST 直传报 CORS ——
POLICY_TF="$ROOT/policy.tf"
if [[ ! -f "$POLICY_TF" ]]; then
  err "缺少 $POLICY_TF"
else
  CORS=$(awk '/resource "aws_s3_bucket_cors_configuration"/,/^}/' "$POLICY_TF")
  if [[ -z "$CORS" ]]; then
    err "policy.tf 缺 aws_s3_bucket_cors_configuration"
  else
    for m in GET PUT HEAD POST; do
      if grep -qE "allowed_methods[[:space:]]*=.*\"${m}\"" <<< "$CORS"; then
        ok "S3 CORS allowed_methods 含 ${m}"
      else
        err "S3 CORS allowed_methods 缺 ${m}（缺 POST 会导致 presigned POST 直传报 CORS）"
      fi
    done
    if grep -qE 'expose_headers[[:space:]]*=.*"ETag"' <<< "$CORS"; then
      ok "S3 CORS expose_headers 含 ETag"
    else
      err "S3 CORS expose_headers 缺 ETag"
    fi
  fi
fi

if [[ "$FAIL" -ne 0 ]]; then
  echo "verify_cdn_structure: FAILED" >&2
  exit 1
fi
echo "verify_cdn_structure: PASSED"
