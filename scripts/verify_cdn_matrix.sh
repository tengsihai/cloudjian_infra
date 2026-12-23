#!/usr/bin/env bash
# Function 白名单行为矩阵（发布后实测）。
# 匿名请求校验：放行 200、私有 403、SPA rewrite 200、缺失静态 404、安全响应头。
#
# 用法：
#   CF_DOMAIN=dxxx.cloudfront.net ./scripts/verify_cdn_matrix.sh
#   CJ_SSM_PATH=/cloudjian-drill/ ./scripts/verify_cdn_matrix.sh   # 演练栈
set -euo pipefail

SSM_PREFIX="${CJ_SSM_PATH:-/cloudjian/}"
[[ "$SSM_PREFIX" == */ ]] || SSM_PREFIX="${SSM_PREFIX}/"

CF_DOMAIN="${CF_DOMAIN:-${1:-}}"
if [[ -z "$CF_DOMAIN" ]]; then
  # 尝试从 SSM 读
  CF_DOMAIN=$(aws ssm get-parameter --name "${SSM_PREFIX}cdn-domain" \
    --query 'Parameter.Value' --output text 2>/dev/null || true)
fi
[[ -n "$CF_DOMAIN" ]] || { echo "CF_DOMAIN 未设置且 SSM 读取失败" >&2; exit 1; }

BASE="https://${CF_DOMAIN}"
FAIL=0
pass=0

# status期望  [path] [expect]
# 200/403/404
assert_status() {
  local path="$1" want="$2" label="$3"
  local got
  got=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "${BASE}${path}" 2>/dev/null) || true
  [[ -n "$got" ]] || got="000"
  if [[ "$got" == "$want" ]]; then
    echo "  ok  [$got] $label  ($path)"
    pass=$((pass+1))
  else
    echo "FAIL  [$got≠$want] $label  ($path)" >&2
    FAIL=1
  fi
}

# 安全响应头（CloudFront response headers policy）：按 behavior 各取一个 S3 源站响应校验
# （避开 viewer-request Function 直接生成的 403 响应，CloudFront 不向其追加策略头）。
assert_security_headers() {
  local path="$1" label="$2"
  local hdrs
  hdrs=$(curl -sS -D - -o /dev/null --max-time 15 "${BASE}${path}" 2>/dev/null) || true
  local wants=(
    "strict-transport-security|max-age=31536000"
    "x-content-type-options|nosniff"
    "x-frame-options|SAMEORIGIN"
    "referrer-policy|strict-origin-when-cross-origin"
    "x-xss-protection|1; mode=block"
  )
  local entry name value
  for entry in "${wants[@]}"; do
    name="${entry%%|*}"
    value="${entry#*|}"
    if grep -qiE "^${name}:[[:space:]]*${value}" <<< "$hdrs"; then
      echo "  ok  [header] ${name}  ($label)"
      pass=$((pass+1))
    else
      echo "FAIL  [missing header ${name}] $label  ($path)" >&2
      FAIL=1
    fi
  done
}

echo "==> CDN behavior matrix against ${BASE}"

# 前端尚未发布时 /web/index.html 不存在，200 类用例无从验证 → 跳过并在结果里注明
IDX=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "${BASE}/web/index.html" 2>/dev/null) || true
[[ -n "$IDX" ]] || IDX="000"
if [[ "$IDX" != "200" ]]; then
  echo "  跳过 200 类用例：/web/index.html = ${IDX}（前端尚未发布）"
else
  # SPA 路由 → 200 同一 index
  for p in / /login /notes /admin /notes/abc /p/AbCdEfGhIjKlMnOpQrStUv; do
    assert_status "$p" 200 "SPA rewrite"
  done
  assert_status "/web/index.html" 200 "static index"
fi
# 缺失静态文件必须 404，不得被改写成 HTML
assert_status "/web/missing.js" 404 "missing static 404"

# 公开图：用一个不存在的对象 → 404（源站），但**不能**是 403（证明放行到源站）
# 真实 200 用例需造数：联调时补 assets/public 真图
assert_status "/users/00000000-0000-0000-0000-000000000000/assets/public/nope.png" 404 "public asset reaches origin"

# 私有/敏感路径 → 403 终态（白名单 + 匿名穿透验证）
U="users/00000000-0000-0000-0000-000000000000"
assert_status "/${U}/notes/secret.md" 403 "private note path"
assert_status "/${U}/index.parquet" 403 "index.parquet"
assert_status "/${U}/.dir_meta.json" 403 "dir_meta"
assert_status "/${U}/assets/private/x.png" 403 "private asset"
assert_status "/${U}/assets/_refs.msgpack" 403 "refs msgpack"
assert_status "/${U}/search/shard-0.json.gz" 403 "search shard"

# 带扩展名但不在白名单 → 403
assert_status "/evil.png" 403 "unknown extension"

# 安全响应头：默认 behavior（/web/* 源站 404 响应）与公开图 ordered behavior
assert_security_headers "/web/missing.js" "default behavior"
assert_security_headers "/users/00000000-0000-0000-0000-000000000000/assets/public/nope.png" "public asset behavior"

echo "==> ${pass} passed, FAIL=${FAIL}"
if [[ "$FAIL" -ne 0 ]]; then
  echo "verify_cdn_matrix: FAILED" >&2
  exit 1
fi
echo "verify_cdn_matrix: PASSED"
