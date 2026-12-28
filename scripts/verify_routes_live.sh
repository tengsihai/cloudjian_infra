#!/usr/bin/env bash
# 实测校验（apply 后）：apigatewayv2 get-routes 逐条校验。
# 归档快照（含授权方式）作为交接物。
#
# 用法：
#   ./scripts/verify_routes_live.sh            # 校验 + 打印快照
#   SNAPSHOT=routes.json ./scripts/verify_routes_live.sh   # 另存 JSON
#   ./scripts/verify_routes_live.sh --allow-empty           # 仅 infra deploy：API 尚无路由时跳过
#   CJ_SSM_PATH=/cloudjian-drill/ ./scripts/verify_routes_live.sh   # 演练栈
set -euo pipefail

ALLOW_EMPTY=0
for arg in "$@"; do
  case "$arg" in
    --allow-empty) ALLOW_EMPTY=1 ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

REGION="${AWS_REGION:-ap-northeast-1}"
SSM_PREFIX="${CJ_SSM_PATH:-/cloudjian/}"
[[ "$SSM_PREFIX" == */ ]] || SSM_PREFIX="${SSM_PREFIX}/"
AUTHORIZER_ID=$(aws ssm get-parameter --name "${SSM_PREFIX}jwt-authorizer-id" \
  --query 'Parameter.Value' --output text --region "$REGION")
API_ID=$(aws ssm get-parameter --name "${SSM_PREFIX}api-id" \
  --query 'Parameter.Value' --output text --region "$REGION")

echo "==> api=$API_ID authorizer=$AUTHORIZER_ID"

ROUTES_JSON=$(aws apigatewayv2 get-routes --api-id "$API_ID" --region "$REGION")

python - "$ROUTES_JSON" "$AUTHORIZER_ID" "${SNAPSHOT:-}" "$ALLOW_EMPTY" <<'PY'
import json, sys

routes = json.loads(sys.argv[1]).get("Items", [])
authorizer_id = sys.argv[2]
snapshot_path = sys.argv[3] if len(sys.argv) > 3 else ""
allow_empty = sys.argv[4] == "1" if len(sys.argv) > 4 else False

if allow_empty and not routes:
    print("  skip: API 尚无路由（backend 尚未首次部署），跳过路由存活校验")
    sys.exit(0)

fail = 0
def ok(m): print("  ok:", m)
def err(m):
    global fail
    print("FAIL:", m, file=sys.stderr)
    fail = 1

# 硬性约束 1：无 $default
if any(r.get("RouteKey") == "$default" for r in routes):
    err("存在 $default 路由")
else:
    ok("无 $default")

# 按 key 索引
by_key = {r["RouteKey"]: r for r in routes}

# NONE 路由：N8（公开笔记）与 POST /mcp（API Key 在函数内校验），均无 authorizer
none_routes = (
    ("N8", "GET /public/notes/{public_token}"),
    ("MCP", "POST /mcp"),
)
for label, route_key in none_routes:
    r = by_key.get(route_key)
    if not r:
        err(f"缺少 {label} {route_key}")
    elif r.get("AuthorizationType") != "NONE":
        err(f"{label} AuthorizationType={r.get('AuthorizationType')} (want NONE)")
    elif r.get("AuthorizerId"):
        err(f"{label} 挂了 authorizer")
    else:
        ok(f"{label} = NONE 且无 authorizer")

none_keys = {route_key for _, route_key in none_routes}

# 其余业务路由：JWT + authorizer_id 一致（NONE 路由之外不允许 NONE）
# 与 04-接口文档 56 条逐条对齐（2 条 NONE 单独校验，其余 54 条必须 JWT）
expected_jwt = [
    "GET /notes", "POST /notes",
    "GET /notes/{note_id}", "PUT /notes/{note_id}", "DELETE /notes/{note_id}",
    "POST /notes/{note_id}/move", "POST /notes/{note_id}/copy",
    "GET /trash", "POST /trash/purge", "POST /notes/{note_id}/public-link",
    "GET /notes/{note_id}/versions", "GET /notes/{note_id}/versions/{ts}",
    "POST /notes/{note_id}/versions/{ts}/restore", "DELETE /notes/{note_id}/versions/{ts}",
    "GET /search", "GET /graph",
    "GET /dirs", "POST /dirs", "PATCH /dirs", "DELETE /dirs",
    "POST /dirs/move", "POST /dirs/restore",
    "GET /share-candidates", "GET /shares", "POST /shares", "DELETE /shares/{share_id}",
    "POST /assets/presign", "POST /assets/register",
    "GET /assets/{asset_id}/url", "POST /assets/urls", "GET /assets",
    "DELETE /assets/{asset_id}",
    "POST /files/presign", "POST /files/register", "GET /files",
    "GET /files/{file_id}/url", "DELETE /files/{file_id}",
    "GET /admin/users", "POST /admin/users", "PATCH /admin/users/{sub}",
    "DELETE /admin/users/{sub}", "POST /admin/users/{sub}/reset",
    "POST /admin/index-rebuild",
    "POST /exports", "GET /exports/{job_id}", "GET /jobs/{job_id}",
    "GET /profile", "PUT /profile", "POST /profile/password",
    "GET /profile/access-logs",
    "GET /profile/api-keys", "POST /profile/api-keys",
    "PATCH /profile/api-keys/{key_id}", "DELETE /profile/api-keys/{key_id}",
]
missing = [k for k in expected_jwt if k not in by_key]
if missing:
    err(f"缺少路由: {missing}")
else:
    ok(f"路由齐全 ({len(expected_jwt)} 条 JWT + 2 条 NONE)")

# 数量口径：接口文档共 56 条（2 条 NONE + 54 条 JWT）；新增路由须先改 docs/infra/02
if len(expected_jwt) != 54:
    err(f"expected_jwt 自身条数={len(expected_jwt)} (want 54)")
non_none = [k for k in by_key if k not in none_keys and k != "$default"]
if len(non_none) != 54:
    err(f"实测 JWT 路由={len(non_none)} 条 (want 54，共 56 条含 2 条 NONE)")
else:
    ok("实测 JWT 54 条（含 2 条 NONE 共 56 条）")

# 全量：除 NONE 路由外每条路由都必须 JWT 且 authorizer 与 SSM 一致
bad = []
for k, r in by_key.items():
    if k in none_keys or k == "$default":
        continue
    if r.get("AuthorizationType") != "JWT":
        bad.append(f"{k}: type={r.get('AuthorizationType')}")
    elif r.get("AuthorizerId") != authorizer_id:
        bad.append(f"{k}: authorizer={r.get('AuthorizerId')}")
if bad:
    err("JWT 校验失败: " + "; ".join(bad))
else:
    ok("NONE 路由之外全部路由均为 JWT 且 authorizer 与 SSM 一致")

# 删除普通用户：必须已挂载，且是 JWT
m4 = by_key.get("DELETE /admin/users/{sub}")
if not m4:
    err("缺少 DELETE /admin/users/{sub}（共同文档已列为正式接口）")
elif m4.get("AuthorizationType") != "JWT":
    err(f"DELETE /admin/users/{sub} AuthorizationType={m4.get('AuthorizationType')} (want JWT)")
else:
    ok("DELETE /admin/users/{sub} 已挂载且为 JWT")

# maintenance 不暴露
if any("maintenance" in (r.get("RouteKey") or "") for r in routes):
    err("路由含 maintenance")
else:
    ok("无 maintenance 路由")

# 快照（交接物）
snapshot = {
    "api_id": None,  # 由 shell 补
    "authorizer_id": authorizer_id,
    "routes": sorted([
        {
            "route_key": r["RouteKey"],
            "authorization_type": r.get("AuthorizationType"),
            "authorizer_id": r.get("AuthorizerId"),
            "target": r.get("Target"),
        }
        for r in routes
    ], key=lambda x: x["route_key"]),
}
if snapshot_path:
    with open(snapshot_path, "w", encoding="utf-8") as f:
        json.dump(snapshot, f, ensure_ascii=False, indent=2)
    print(f"  snapshot -> {snapshot_path}")

# 统计
jwt_n = sum(1 for r in routes if r.get("AuthorizationType") == "JWT")
none_n = sum(1 for r in routes if r.get("AuthorizationType") == "NONE")
print(f"  totals: jwt={jwt_n} none={none_n} all={len(routes)}")

sys.exit(fail)
PY
