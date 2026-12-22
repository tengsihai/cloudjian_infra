#!/usr/bin/env bash
# 只读实测校验（apply 后、需 AWS 凭证）：
#   1. get-bucket-lifecycle-configuration 对比 TF 规则（标签过滤、无 prefix、桶级兜底）；
#   2. list-objects-v2 抽样 + get-object-tagging 校验已有对象标签值。
# 不写入、不删除任何对象；需要造数的破坏性验证只在 cloudjian-drill-* 演练栈进行。
#
# 用法：
#   ./scripts/verify_lifecycle_live.sh
#   BUCKET=cloudjian-data-tokyo SAMPLE_SIZE=10 ./scripts/verify_lifecycle_live.sh
#   SAMPLE_PREFIX=users/<uuid>/trash/ ./scripts/verify_lifecycle_live.sh
#   CJ_SSM_PATH=/cloudjian-drill/ ./scripts/verify_lifecycle_live.sh   # 演练栈
set -euo pipefail

REGION="${AWS_REGION:-ap-northeast-1}"
SSM_PREFIX="${CJ_SSM_PATH:-/cloudjian/}"
[[ "$SSM_PREFIX" == */ ]] || SSM_PREFIX="${SSM_PREFIX}/"
SAMPLE_SIZE="${SAMPLE_SIZE:-10}"
SAMPLE_PREFIX="${SAMPLE_PREFIX:-}"
FAIL=0

err() { echo "FAIL: $*" >&2; FAIL=1; }
ok()  { echo "  ok: $*"; }

need() { command -v "$1" >/dev/null || { echo "missing tool: $1" >&2; exit 1; }; }
need aws
need python3 || need python
PYBIN="$(command -v python3 || command -v python)"

if [[ -z "${BUCKET:-}" ]]; then
  if ! BUCKET=$(aws ssm get-parameter --name "${SSM_PREFIX}bucket" --region "$REGION" \
       --query Parameter.Value --output text 2>/dev/null) || [[ -z "$BUCKET" ]]; then
    echo "FAIL: 未设置 BUCKET，且无法读取 ${SSM_PREFIX}bucket" >&2
    exit 1
  fi
fi

echo "==> lifecycle live check (read-only) on s3://$BUCKET"

if ! RULES_JSON=$(aws s3api get-bucket-lifecycle-configuration --bucket "$BUCKET" \
     --region "$REGION" --query 'Rules' --output json); then
  echo "FAIL: 取不到生命周期配置（get-bucket-lifecycle-configuration）" >&2
  exit 1
fi

if ! "$PYBIN" - "$RULES_JSON" <<'PY'
import json, sys

rules = json.loads(sys.argv[1])
if not isinstance(rules, list):
    print("FAIL: 生命周期配置 Rules 不是列表", file=sys.stderr)
    sys.exit(1)

fail = 0
def ok(msg): print("  ok:", msg)
def err(msg):
    global fail
    print("FAIL:", msg, file=sys.stderr)
    fail = 1

by_id = {}
for rule in rules:
    if not isinstance(rule, dict):
        err(f"规则不是对象: {rule!r}")
        continue
    rid = str(rule.get("ID") or "")
    if rid in by_id:
        err(f"规则 ID 重复: {rid}")
    by_id[rid] = rule

def find_prefix(value):
    if isinstance(value, dict):
        for key, item in value.items():
            if key == "Prefix" and item not in (None, ""):
                return item
            found = find_prefix(item)
            if found is not None:
                return found
    elif isinstance(value, list):
        for item in value:
            found = find_prefix(item)
            if found is not None:
                return found
    return None

# 硬性约束 3：任何规则都不得使用 prefix 过滤
prefixes = []
for rule in rules:
    if isinstance(rule, dict):
        pref = find_prefix(rule)
        if pref is not None:
            prefixes.append((rule.get("ID"), pref))
if prefixes:
    err(f"规则使用 Prefix 过滤: {prefixes}")
else:
    ok("无 Prefix 过滤")

expected_ids = {"retention-30d", "retention-1d", "bucket-fallback-noncurrent"}
missing = sorted(expected_ids - set(by_id))
extra = sorted(set(by_id) - expected_ids)
if missing:
    err(f"缺少规则: {missing}")
if extra:
    err(f"出现预期外规则: {extra}")

def check_status(rid, rule):
    if rule.get("Status") == "Enabled":
        ok(f"{rid} 状态 Enabled")
    else:
        err(f"{rid} 状态应为 Enabled，实际 {rule.get('Status')!r}")

def check_tag_filter(rid, rule, key, value):
    flt = rule.get("Filter") or {}
    tag = flt.get("Tag") if isinstance(flt, dict) else None
    tag = tag if isinstance(tag, dict) else {}
    if tag.get("Key") == key and tag.get("Value") == value:
        ok(f"{rid} 过滤 cj:retention={value}")
    else:
        err(f"{rid} 过滤应为 Tag {key}={value}，实际 Filter={flt!r}")

def check_empty_filter(rid, rule):
    flt = rule.get("Filter")
    if flt in (None, {}) or (isinstance(flt, dict) and not any(flt.values())):
        ok(f"{rid} 使用空 Filter（桶级兜底）")
    else:
        err(f"{rid} 应为空 Filter（桶级兜底），实际 Filter={flt!r}")

def check_days(rid, rule, expected):
    exp = rule.get("Expiration") or {}
    if isinstance(exp, dict) and exp.get("Days") == expected:
        ok(f"{rid} Expiration.Days={expected}")
    else:
        err(f"{rid} Expiration.Days 应为 {expected}，实际 Expiration={exp!r}")

def check_noncurrent(rid, rule):
    nve = rule.get("NoncurrentVersionExpiration") or {}
    if (isinstance(nve, dict) and nve.get("NoncurrentDays") == 7
            and nve.get("NewerNoncurrentVersions") == 3):
        ok(f"{rid} 非当前版本 7 天 / 留 3 份")
    else:
        err(f"{rid} 非当前版本应为 7 天 / 留 3 份，实际 {nve!r}")

rule = by_id.get("retention-30d")
if rule:
    check_status("retention-30d", rule)
    check_tag_filter("retention-30d", rule, "cj:retention", "30d")
    check_days("retention-30d", rule, 30)
    check_noncurrent("retention-30d", rule)

rule = by_id.get("retention-1d")
if rule:
    check_status("retention-1d", rule)
    check_tag_filter("retention-1d", rule, "cj:retention", "1d")
    check_days("retention-1d", rule, 1)

rule = by_id.get("bucket-fallback-noncurrent")
if rule:
    check_status("bucket-fallback-noncurrent", rule)
    check_empty_filter("bucket-fallback-noncurrent", rule)
    check_noncurrent("bucket-fallback-noncurrent", rule)
    exp = rule.get("Expiration") or {}
    if isinstance(exp, dict) and exp.get("ExpiredObjectDeleteMarker") is True:
        ok("bucket-fallback-noncurrent 清理过期删除标记")
    else:
        err(f"bucket-fallback-noncurrent 应启用 ExpiredObjectDeleteMarker，实际 {exp!r}")
    abort = rule.get("AbortIncompleteMultipartUpload") or {}
    if isinstance(abort, dict) and abort.get("DaysAfterInitiation") == 7:
        ok("bucket-fallback-noncurrent 未完成分片 7 天中止")
    else:
        err(f"bucket-fallback-noncurrent 未完成分片应为 7 天，实际 {abort!r}")

sys.exit(fail)
PY
then
  FAIL=1
fi

# —— 已有对象标签抽样（只读：list-objects-v2 + get-object-tagging）——
LIST_ARGS=(s3api list-objects-v2 --bucket "$BUCKET" --region "$REGION" \
  --max-keys 100 --query '{Keys: Contents[].Key}' --output json)
if [[ -n "$SAMPLE_PREFIX" ]]; then
  LIST_ARGS+=(--prefix "$SAMPLE_PREFIX")
fi
if ! LIST_JSON=$(aws "${LIST_ARGS[@]}" 2>/dev/null); then
  err "list-objects-v2 失败（无法抽样已有对象）"
  LIST_JSON='{"Keys":[]}'
fi

if ! "$PYBIN" - "$LIST_JSON" "$SAMPLE_SIZE" "$BUCKET" "$REGION" "$SAMPLE_PREFIX" <<'PY'
import json, re, subprocess, sys

data = json.loads(sys.argv[1])
limit = max(0, int(sys.argv[2]))
bucket, region, prefix = sys.argv[3], sys.argv[4], sys.argv[5]
keys = [str(key) for key in (data.get("Keys") or []) if key][:limit]

fail = 0
def ok(msg): print("  ok:", msg)
def err(msg):
    global fail
    print("FAIL:", msg, file=sys.stderr)
    fail = 1

if not keys:
    where = f"（prefix={prefix}）" if prefix else ""
    print(f"  note: 桶内暂无可抽样对象{where}，跳过 get-object-tagging 抽样")
    sys.exit(0)

allowed = {"30d", "1d"}
def expected_tag(key):
    if re.match(r"^users/[^/]+/(trash|versions)/", key):
        return "30d"
    if re.match(r"^users/[^/]+/assets/_trash/", key):
        return "30d"
    if key.startswith("exports/"):
        return "1d"
    if re.match(r"^users/[^/]+/search/segments/", key):
        return "1d"
    if key.startswith("public_index/segments/"):
        return "1d"
    return None

tagged = 0
checked = 0
for key in keys:
    try:
        out = subprocess.check_output(
            ["aws", "s3api", "get-object-tagging", "--bucket", bucket,
             "--key", key, "--region", region, "--output", "json"],
            text=True, stderr=subprocess.STDOUT,
        )
    except subprocess.CalledProcessError as exc:
        err(f"get-object-tagging {key} 失败: {str(exc.output).strip()}")
        continue
    tags = {}
    try:
        for item in json.loads(out).get("TagSet", []):
            if isinstance(item, dict) and item.get("Key"):
                tags[str(item["Key"])] = str(item.get("Value") or "")
    except Exception as exc:  # noqa: BLE001
        err(f"get-object-tagging {key} 响应解析失败: {exc}")
        continue
    value = tags.get("cj:retention")
    want = expected_tag(key)
    if want is not None:
        checked += 1
        if value == want:
            ok(f"抽样标签 {key} cj:retention={value}")
        elif value is None:
            err(f"{key} 缺少 cj:retention={want}")
        else:
            err(f"{key} cj:retention={value}（应为 {want}）")
    elif value is not None:
        if value in allowed:
            ok(f"抽样标签 {key} cj:retention={value}")
        else:
            err(f"{key} cj:retention={value} 不在 {sorted(allowed)}")
    if value is not None:
        tagged += 1

if checked == 0 and tagged == 0:
    print(f"  note: 抽样 {len(keys)} 个对象均未命中已知应打标前缀，也未发现 cj:retention 标签")
else:
    ok(f"抽样 {len(keys)} 个对象：已知前缀校验 {checked} 个，带 cj:retention 标签 {tagged} 个")

sys.exit(fail)
PY
then
  FAIL=1
fi

if [[ "$FAIL" -ne 0 ]]; then
  echo "verify_lifecycle_live: FAILED" >&2
  exit 1
fi
echo "verify_lifecycle_live: PASSED"
