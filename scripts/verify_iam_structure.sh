#!/usr/bin/env bash
# 结构校验：三角色 sub 精确匹配、terraform 角色无 lambda:*、
# PassRole 限定、lambda-role 不含 deploy/*、scheduler 仅 maintenance:live、
# maintenance 写动作只到 users/*/search/、public_index/、publinks/_by_note/、publinks/_owners/ 与
# maintenance/index_check_cursor.json（不写旧收件箱、正文、图片）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF="$ROOT/modules/iam/main.tf"
FAIL=0
err() { echo "FAIL: $*" >&2; FAIL=1; }
ok()  { echo "  ok: $*"; }

[[ -f "$TF" ]] || { err "缺少 $TF"; exit 1; }

# 取某个 aws_iam_role_policy 块。先落成变量再匹配：管道里 grep -q 命中即退出，
# 上游 awk 会收到 SIGPIPE（rc=141），在 pipefail 下整条流水线被判负。
block() { awk "/aws_iam_role_policy\" \"$1\"/,/^}/" "$TF"; }

# 1) 三条 sub 必须是 environment 口径；sub 用 StringLike，但只允许两种锚定形式：
#    老仓库 repo:org/repo:environment:release；immutable subject repo:org@id/repo@id:...
python - "$TF" <<'PY' || FAIL=1
import re
import sys

src = open(sys.argv[1], encoding="utf-8").read()
found = sorted(set(re.findall(r'"repo:[^"]*:environment:release"', src)))
allowed = sorted({
    '"repo:tengsihai/cloudjian_%s:environment:release"' % r for r in ("frontend", "backend", "infra")
} | {
    '"repo:tengsihai@*/cloudjian_%s@*:environment:release"' % r for r in ("frontend", "backend", "infra")
})
if found != allowed:
    print("FAIL: sub 形式不符（多出或缺失）:", [p for p in found if p not in allowed] or "缺失",
          file=sys.stderr)
    sys.exit(1)
if "pull_request" in src:
    print("FAIL: sub 出现了 pull_request 口径", file=sys.stderr)
    sys.exit(1)
print("  ok: 三条 sub 仅 environment 口径，含 immutable subject 两种形式")
PY

# 2) terraform 角色不得出现 lambda:* 动作
if grep -qE '"lambda:[A-Z]' <<< "$(block gha_terraform)"; then
  err "terraform 角色策略含 lambda:* 动作"
else
  ok "terraform 角色无 lambda:*"
fi

# 3) lambda-role 不得含 deploy/*（只查 Resource 行，跳过注释）
if grep -E '^\s*(Resource|"[^"]*deploy)' <<< "$(block lambda_execution)" \
  | grep -v '^\s*#' \
  | grep -q 'deploy/'; then
  err "lambda-role 含 deploy/*（Y9 最小权限）"
else
  ok "lambda-role 无 deploy/*"
fi

# 4) lambda-role 无 s3:* / iam:*
if grep -qE '"(s3|iam):\*"' <<< "$(block lambda_execution)"; then
  err "lambda-role 出现 s3:* 或 iam:*"
else
  ok "lambda-role 无 s3:*/iam:*"
fi

# 5) PassRole 只在 backend(限 lambda-role) 与 terraform(限 scheduler-role) 出现
if grep -q 'PassLambdaRole\|PassSchedulerRole' "$TF"; then
  ok "PassRole 有命名限定"
else
  err "缺少命名的 PassRole 限定"
fi
if grep -q 'lambda_execution' <<< "$(block gha_terraform)"; then
  err "terraform 角色可 PassRole 给 lambda（应仅 scheduler）"
else
  ok "terraform PassRole 不含 lambda 执行角色"
fi

# 6) scheduler 仅 maintenance:live（policy 内为 ${local.maintenance_function}:${local.lambda_alias} 插值）
SCHED_BLOCK=$(block scheduler)
if echo "$SCHED_BLOCK" | grep -q 'local.maintenance_function' \
  && echo "$SCHED_BLOCK" | grep -q 'local.lambda_alias'; then
  ok "scheduler 限 maintenance:live"
else
  err "scheduler InvokeFunction 未限 maintenance:live"
fi
if echo "$SCHED_BLOCK" | grep -qE 'function:\*|function:\$\{var'; then
  err "scheduler 资源过宽"
fi

# 7) frontend 只能写 release/frontend
if grep -q 'release/frontend' <<< "$(block gha_frontend)"; then
  ok "frontend 写方限 release/frontend"
else
  err "frontend PutParameter 未限 release/frontend"
fi

# 8) backend 写方限自己那条 release/backend（单一写方，不得碰 archive/frontend）
if grep -q 'release/backend' <<< "$(block gha_backend)"; then
  ok "backend 写方限 release/backend"
else
  err "backend 写方缺少 release/backend"
fi
if grep -q 'release/\*' <<< "$(block gha_backend)"; then
  err "backend 写方出现 release/* 通配（会覆盖 archive/frontend）"
else
  ok "backend 写方无 release/* 通配"
fi

# 8b) backend PutMetricData 仅限 namespace var.project（部署失败 job 写 PublishFailed）
python - "$TF" <<'PY' || FAIL=1
import re
import sys

src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'aws_iam_role_policy" "gha_backend".*?\n}\n', src, re.S)
if not m:
    print("FAIL: 缺少 gha_backend 策略块", file=sys.stderr)
    sys.exit(1)
found = []
for stmt in re.split(r'\n\s*Sid\s*=\s*"', m.group(0))[1:]:
    if '"cloudwatch:PutMetricData"' not in stmt:
        continue
    found.append(stmt)
    if not re.search(r'"cloudwatch:namespace"\s*=\s*var\.project', stmt):
        print("FAIL: backend PutMetricData 未按 cloudwatch:namespace = var.project 收窄", file=sys.stderr)
        sys.exit(1)
    if re.search(r'"cloudwatch:namespace"\s*=\s*"\*"', stmt):
        print("FAIL: backend PutMetricData namespace 出现通配", file=sys.stderr)
        sys.exit(1)
if not found:
    print("FAIL: backend 角色缺少 cloudwatch:PutMetricData（PublishFailed 打点）", file=sys.stderr)
    sys.exit(1)
print("  ok: backend PutMetricData 仅限 namespace var.project")
PY

# 9) lambda-role Cognito 段：动作逐一列举、限本池、含删除用户与自助改密所需动作
LAMBDA_BLOCK=$(block lambda_execution)
if echo "$LAMBDA_BLOCK" | grep -q '"cognito-idp:\*"'; then
  err "lambda-role 使用 cognito-idp:*（必须逐一列举）"
else
  ok "Cognito 未使用通配动作"
fi
for act in GetUser AdminGetUser AdminUserGlobalSignOut AdminCreateUser AdminAddUserToGroup \
           AdminRemoveUserFromGroup AdminDisableUser AdminEnableUser AdminSetUserPassword AdminDeleteUser \
           ChangePassword; do
  if ! echo "$LAMBDA_BLOCK" | grep -q "\"cognito-idp:$act\""; then
    err "Cognito 动作缺 cognito-idp:$act"
  fi
done
if echo "$LAMBDA_BLOCK" | grep -q 'cognito_user_pool_arn'; then
  ok "Cognito 动作限本用户池"
else
  err "Cognito 动作 Resource 未收窄到用户池 ARN"
fi

# 10) 导出包在桶根 exports/：lambda-role 必须能写该前缀
if echo "$LAMBDA_BLOCK" | grep -q 'exports/\*'; then
  ok "lambda-role 覆盖桶根 exports/*"
else
  err "lambda-role 缺少 exports/*（导出包放桶根，不在用户目录）"
fi

# 10b) 打标写入：写侧给对象打 cj:retention 标签（生命周期只认标签），缺 PutObjectTagging
#      会让每次 write_parquet/put_bytes 打标都 AccessDenied（搜索索引入不了库）
if echo "$LAMBDA_BLOCK" | grep -q '"s3:PutObjectTagging"'; then
  ok "lambda-role 含 s3:PutObjectTagging（cj:retention 打标写入）"
else
  err "lambda-role 缺 s3:PutObjectTagging（打标写入会 AccessDenied）"
fi

# 11) 异步任务自调用：只放 :live 别名
if echo "$LAMBDA_BLOCK" | grep -q 'LambdaSelfInvoke'; then
  SELF=$(awk '/LambdaSelfInvoke/,/^      },/' "$TF")
  if echo "$SELF" | grep -q 'lambda_alias'; then
    ok "自调用 Resource 限到别名"
  else
    err "自调用 Resource 未限到别名（应引用 lambda_alias）"
  fi
  if echo "$SELF" | grep -qi 'LATEST'; then
    err "自调用包含 LATEST（只应放 :live 别名）"
  fi
else
  err "缺少 LambdaSelfInvoke（异步任务靠自调用续跑）"
fi

# 12) maintenance 角色：写动作只到 users/*/search/、public_index/、publinks/_by_note/、publinks/_owners/ 与
#     maintenance/index_check_cursor.json；正文/图片不可写；旧收件箱权限已移除
if grep -q 'users/_share_inbox' "$TF"; then
  err "maintenance 仍授予旧收件箱 _share_inbox 权限（共享关系由 shares.ByGrantee 查询）"
else
  ok "maintenance 无旧收件箱权限"
fi
python - "$TF" <<'PY' || FAIL=1
import re
import sys

src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'aws_iam_role_policy" "maintenance".*?\n}\n', src, re.S)
if not m:
    print("FAIL: 缺少 maintenance 策略块", file=sys.stderr)
    sys.exit(1)
allowed = {
    "${var.data_bucket_arn}/users/*/search/*",
    "${var.data_bucket_arn}/public_index/*",
    "${var.data_bucket_arn}/publinks/_by_note/*",
    "${var.data_bucket_arn}/publinks/_owners/*",
    "${var.data_bucket_arn}/publinks/_owners/generations/*",
    "${var.data_bucket_arn}/maintenance/index_check_cursor.json",
}
writes = {"s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion"}
bad = []
seen = set()
seen_resources = set()
for stmt in re.split(r'\n\s*Sid\s*=\s*"', m.group(0))[1:]:
    actions = set(re.findall(r'"(s3:[A-Za-z]+)"', stmt)) & writes
    if not actions:
        continue
    seen |= actions
    for res in re.findall(r'"(\$\{var\.data_bucket_arn\}[^"]*)"', stmt):
        seen_resources.add(res)
        if res not in allowed:
            bad.append(res)
if bad:
    print("FAIL: maintenance 写动作越界:", sorted(set(bad)), file=sys.stderr)
    sys.exit(1)
tagged = False
for stmt in re.split(r'\n\s*Sid\s*=\s*"', m.group(0))[1:]:
    if 'publinks/_by_note/*' in stmt and '"s3:PutObjectTagging"' in stmt:
        tagged = True
if not tagged:
    print("FAIL: maintenance 写 _by_note 指针缺 s3:PutObjectTagging（打标写入会 AccessDenied）", file=sys.stderr)
    sys.exit(1)
if not {"s3:PutObject", "s3:DeleteObject"} <= seen:
    print("FAIL: maintenance 写动作不全（段合并需 Put + Delete）", file=sys.stderr)
    sys.exit(1)
if allowed - seen_resources:
    print("FAIL: maintenance 写动作缺资源:", sorted(allowed - seen_resources), file=sys.stderr)
    sys.exit(1)
print("  ok: maintenance 写动作仅 users/*/search/*、public_index/*、publinks/_by_note/*、publinks/_owners/* 与游标")
PY

# 12a) maintenance 读/列举范围：对账需要 publinks 只读 + 游标读取
for res in '${var.data_bucket_arn}/publinks/*' '${var.data_bucket_arn}/maintenance/index_check_cursor.json'; do
  if block maintenance | grep -qF "\"$res\""; then
    ok "maintenance 读 ${res#\${var.data_bucket_arn\}/}"
  else
    err "maintenance 缺读权限 $res"
  fi
done
for prefix in 'publinks/' 'publinks/*'; do
  if block maintenance | grep -qF "\"$prefix\""; then
    ok "maintenance ListBucket 含 ${prefix}"
  else
    err "maintenance ListBucket 缺 ${prefix}"
  fi
done

# 12b) maintenance DynamoDB 按表最小权限：不得回退为绑定全部表的 MetadataTables 策略
if block maintenance_dynamodb | grep -q 'Sid *= *"MetadataTables"'; then
  err "maintenance DynamoDB 策略仍绑定全部表（应按表最小权限）"
else
  ok "maintenance DynamoDB 按表最小权限"
fi
USERS_DDB_BLOCK=$(awk '/Sid *= *"ReadUsersAndBackfillAccessLogs"/,/^      },/' "$TF")
if grep -q '"dynamodb:Scan"' <<< "$USERS_DDB_BLOCK" && grep -q '"dynamodb:UpdateItem"' <<< "$USERS_DDB_BLOCK"; then
  ok "maintenance users 表仅 Scan + UpdateItem（异步回填 access_logs 归属地）"
else
  err "maintenance users 表权限缺 Scan 或 UpdateItem"
fi

# 13) PDF 渲染函数角色：最小权限（只读 exports/*/tmp/*.html、写 exports/*/*.pdf + 打标、写自身日志组；
#     无 DynamoDB / Cognito / 其他 S3 前缀），且 gha_backend 可 PassRole
python - "$TF" <<'PY' || FAIL=1
import re
import sys

src = open(sys.argv[1], encoding="utf-8").read()
if 'aws_iam_role" "pdf_render"' not in src or 'aws_iam_role_policy" "pdf_render"' not in src:
    print("FAIL: 缺少 pdf_render 角色或策略", file=sys.stderr)
    sys.exit(1)
m = re.search(r'aws_iam_role_policy" "pdf_render".*?\n}\n', src, re.S)
if not m:
    print("FAIL: 无法定位 pdf_render 策略块", file=sys.stderr)
    sys.exit(1)
blk = m.group(0)
if re.search(r'"(dynamodb|cognito-idp|s3:ListBucket|s3:DeleteObject|lambda:InvokeFunction)', blk):
    print("FAIL: pdf_render 策略出现越界动作（DynamoDB/Cognito/ListBucket/Delete/Invoke）", file=sys.stderr)
    sys.exit(1)
allowed_res = {
    "${var.data_bucket_arn}/exports/*/tmp/*.html",
    "${var.data_bucket_arn}/exports/*/*.pdf",
}
s3_res = set(re.findall(r'"(\$\{var\.data_bucket_arn\}[^"]*)"', blk))
if s3_res != allowed_res:
    print("FAIL: pdf_render S3 资源越界或缺失:", sorted(s3_res), file=sys.stderr)
    sys.exit(1)
if '"s3:PutObjectTagging"' not in blk:
    print("FAIL: pdf_render 写 PDF 缺 s3:PutObjectTagging（cj:retention=1d 打标会 AccessDenied）", file=sys.stderr)
    sys.exit(1)
if '${var.project}-pdf-render-api' not in blk:
    print("FAIL: pdf_render 日志权限未收窄到 cloudjian-pdf-render-api", file=sys.stderr)
    sys.exit(1)
pass_blk = re.search(r'aws_iam_role_policy" "gha_backend".*?\n}\n', src, re.S)
if not pass_blk or "aws_iam_role.pdf_render.arn" not in pass_blk.group(0):
    print("FAIL: gha_backend PassLambdaRole 未包含 pdf_render 角色", file=sys.stderr)
    sys.exit(1)
print("  ok: pdf_render 角色仅 exports/*/tmp/*.html 读 + exports/*/*.pdf 写（含打标）+ 自身日志；gha_backend 可 PassRole")
PY

if [[ "$FAIL" -ne 0 ]]; then
  echo "verify_iam_structure: FAILED" >&2
  exit 1
fi
echo "verify_iam_structure: PASSED"
