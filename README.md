# cloudjian_infra — 云笺基础设施工程

> 项目状态：**准备上线**。基础设施是全栈底座，发布顺序：**infra → backend → frontend**。
> 设计依据：infra 文档与共同文档（见文末「文档」）。
> **只创建资源与校验脚本，不创建 Lambda/Layer，不部署 VPC，不 `s3 sync` 前端产物。**

## 仓库结构

```text
cloudjian_infra/
├── main.tf / providers.tf / backend.tf / variables.tf / versions.tf   # 单环境根配置（workspace=tokyo）
├── *.tf                                                 # 各模块装配（storage / cdn / cognito / apigw / iam / dynamodb / ssm / scheduler / observability）
├── network.tf                                           # 网络装配入口（空）
├── modules/
│   ├── network/       # 空模块 + VPC 演进接线说明（enable_vpc=false）
│   ├── storage/       # 数据桶、制品桶、生命周期、策略、OAC、CORS
│   ├── cdn/           # CloudFront + 路径白名单 Function
│   ├── cognito/       # 用户池与 App Client
│   ├── apigw/         # HTTP API（API/Stage/JWT/CORS，路由归 backend）
│   ├── iam/           # 角色与策略
│   ├── dynamodb/      # 元数据表（notes/dirs/shares/jobs/users）
│   ├── ssm/           # 参数总线
│   ├── scheduler/     # EventBridge Scheduler
│   └── observability/ # 告警、Budgets、成本标签
├── scripts/
│   ├── bootstrap_state.sh          # 状态桶一次性创建（唯一手工建桶入口）
│   ├── verify_*_structure.sh       # PR / CI 结构校验
│   ├── verify_*_live.sh            # apply 后线上实测校验
│   ├── plan_summary.py             # plan 摘要（只含资源计数）
│   └── ...
├── terraform.tfvars.example        # 本地 tfvars 模板（terraform.tfvars 已 gitignore）
└── .github/workflows/              # ci / deploy / release / drift / state-backup
```

infra 文档与共同文档不在本仓库内，位于私有仓 [cloudjian_docs](https://github.com/tengsihai/cloudjian_docs)（[infra](https://github.com/tengsihai/cloudjian_docs/blob/main/infra/README.md)、[共同文档](https://github.com/tengsihai/cloudjian_docs/tree/main/共同文档)）。

## 首次搭建（新账户 / 重建）

```bash
# 1. 状态桶 bootstrap（幂等；唯一本地写 AWS 操作）
./scripts/bootstrap_state.sh

# 2. 初始化 + workspace
terraform init
terraform workspace select tokyo || terraform workspace new tokyo

# 3. 静态校验
./scripts/verify_static.sh
./scripts/verify_apigw_shell.sh

# 4. 计划（只读）→ 提 PR → 合并 release 由流水线 apply
cp terraform.tfvars.example terraform.tfvars   # 可选：填 budget_alert_emails 等
terraform plan
```

GitHub 侧前置：

- Environment `release` + Variable `AWS_TERRAFORM_ROLE_ARN`（`arn:aws:iam::<account-id>:role/cloudjian-gha-terraform-role`）；
- 分支保护：`release` / `main` 必须 PR + CI 全绿 + **Include administrators**；
- `terraform.tfvars` 中 `budget_alert_emails` 用于预警/预算邮件订阅，留空则只建预算/告警资源不订阅；
- `storage_mode` 默认 `ddb`；后端当前已固定读写 DynamoDB 元数据 + S3 对象，该变量与 `/cloudjian/storage-mode` 参数暂保留待后续清理。

**本地只允许 `init` / `workspace` / `plan` / `verify_*`（只读）**；线上资源——包括第一次 apply——只能由 `deploy.yml` 在合入 `release` 后执行。

## 五条硬性约束（违反任一 = 阻断合入）

1. 不建 `$default` 路由（OPTIONS 会被拦成 401，CORS 全废）——`verify_apigw_shell.sh` 保证 infra 不建路由，路由面由 `verify_routes_live.sh` 校验；
2. 仅 `GET /public/notes/{public_token}`（N8）与 `POST /mcp` 两条路由为 `NONE`，不挂 JWT——N8 公开读取、`POST /mcp` 在函数内校验 API Key；`verify_routes_live.sh` + backend 路由表校验；
3. 生命周期只用标签 `cj:retention=30d/1d`，不用前缀（`prefix` 字面匹配，命中 0 个不报错）——`verify_static.sh` + `verify_lifecycle_structure.sh` 校验；
4. CDN 白名单只放 `/web/*` 与 `users/*/assets/public/*`，私有路径 403 终态——`verify_cdn_matrix.sh` 校验；
5. TF 不得出现 `aws_lambda_function` / `aws_lambda_layer_version` / `aws_lambda_alias`（含 `aws_lambda_permission`——add-permission 归 backend）——`verify_static.sh` 校验。

静态校验：`./scripts/verify_static.sh` + `./scripts/verify_apigw_shell.sh`（infra 不建路由/集成、不枚举函数名）。`verify_routes_live.sh` 的期望清单与 `cloudjian_backend/routes.json` 对齐（56 条路由：54 条 JWT + 2 条 NONE）。

## SSM 参数变更触发清单

参数前缀 `/cloudjian/<key>`，每条 key 只有一个写入方（infra 除 `release/backend|frontend` 外全部）。
**参数变更后，受影响方需各跑一次发布才生效**：

| 变更参数 | 需要重跑 |
|-|-|
| `cdn-domain` | frontend（构建注入 + 失效）、infra（CORS/桶策略 SourceArn 同 PR 内联动） |
| `api-url` | frontend |
| `user-pool-id` / `client-id` | frontend、backend |
| `bucket` | backend、frontend |
| `artifacts-bucket` | backend（SAM 制品桶） |
| `lambda-exec-role-arn` / `api-id` / `api-stage` / `jwt-authorizer-id` / `maintenance-role-arn` / `pdf-render-role-arn` | backend |
| `dynamodb-notes-table` / `dynamodb-dirs-table` / `dynamodb-shares-table` / `dynamodb-jobs-table` / `dynamodb-users-table` | backend（注入 Lambda 环境变量） |
| `storage-mode` | 后端当前不读取（元数据固定走 DynamoDB，正文/对象在 S3）；参数仅保留待后续清理 |
| 其它 | 先查 [05-SSM参数总线](https://github.com/tengsihai/cloudjian_docs/blob/main/infra/05-SSM参数总线.md) §1 的「读取方」列 |

前后端部署流水线在读取部署契约时（OIDC 之后的首个 AWS 步骤）校验所需参数存在，缺失即失败并提示「请先执行 infra 流水线」——所以 **infra 先行**。

## 演练栈隔离

破坏性变更（生命周期/桶策略/CDN 白名单）先在演练栈造数验证：

- 资源前缀 `cloudjian-drill-*`，SSM 前缀 `/cloudjian-drill/*`
- **禁止**沿用 `cloudjian-*`：销毁 drill 栈会误删线上参数
- live 脚本支持演练栈：`CJ_SSM_PATH=/cloudjian-drill/`（SSM 路径与生命周期桶名）、`CJ_PROJECT=cloudjian-drill`（调度/日志组/告警/预算/指标命名空间）、`BUCKET` / `CF_DOMAIN` 显式覆盖；默认指向线上
- 调度名、目标函数名、访问日志组名均随 `var.project` 派生（线上默认 `cloudjian`）

## 调度与告警

### 三条 Schedule

| 调度 | 频率（JST） | task |
|-|-|-|
| `cloudjian-daily-reconcile` | 每日 01:00 | `daily_reconcile` |
| `cloudjian-daily-index-check` | 每日 03:00 | `daily_index_check` |
| `cloudjian-weekly-contract` | 每周一 04:00 | `weekly_contract` |

目标 ARN 固定 `...:function:cloudjian-maintenance-api:live`（可推导字符串，**不校验函数存在**）。
弹性窗口 60 分钟；retry 2 次 / 1h。

**函数未就绪窗口**：backend 首次发布前调度直调会失败（可读错误，不反复告警轰炸——所有告警 `treat_missing_data=notBreaching`）；**backend 首次发布 maintenance 后转绿**。发布失败由 backend 部署工作流的独立失败 job（`environment: release`，自行通过 OIDC 取临时凭证）写 `cloudjian/PublishFailed=1`，因此 `deploy` 在任一步失败都会尝试打点；仅当 OIDC/角色或指标写入本身失败时依赖 GitHub Actions 失败通知。

### 告警与预算基线

- 函数日志组与 30 天保留：**backend 部署时**创建并设置（infra 不枚举函数）
- 告警动作 → SNS `cloudjian-alarms`（邮件订阅 = `budget_alert_emails`）
- 平台告警清单（12 条）：API 5xx、CF 5xx%、412 冲突、JOB_RUNNING、SHARE_REVOKED、AuthStateFailed、S3ConfigError、MaintenanceFailed、JobFailed、ExportPdfFailed、PdfRenderFailed、PublishFailed
- **JOB_RUNNING / SHARE_REVOKED / AuthStateFailed / S3ConfigError / MaintenanceFailed / JobFailed / ExportPdfFailed / PdfRenderFailed 走 backend EMF 指标**（namespace `cloudjian`，指标名 `JobRunning` / `ShareRevoked` / `AuthStateFailed` / `S3ConfigError` / `MaintenanceFailed` / `JobFailed` / `ExportPdfFailed` / `PdfRenderFailed`），不计入 5xx 口径；`PublishFailed` 由 backend 部署失败 job 写入同一命名空间
- 任务函数预留并发由 backend 模板参数 `WorkerReservedConcurrency` 控制（默认 0=不设，账号配额允许时在 backend 仓库 Variable `WORKER_RESERVED_CONCURRENCY` 设为 2）
- Budgets：`cloudjian` $5/月，ACTUAL 80%/100%（有邮箱才挂通知）
- Cost Allocation Tags：默认激活 `Project` / `Environment` / `ManagedBy`；`Component` / `Repository` 等首批资源打标后约 24 小时（账单里出现该键）再加入 `cost_allocation_tag_keys`（未激活时 live 脚本仅告警）

实测：`./scripts/verify_observability_live.sh`（apply 后）

## 流水线

| workflow | 触发 | 部署 | 要点 |
|-|-|-|-|
| `ci.yml` | PR → `release`；push `release` | 否 | PR：lint（无凭证）→ plan（`environment: release`）→ **资源计数**贴 PR 评论；push：仅 lint，作为 deploy 同 SHA 部署门禁 |
| `deploy.yml` | push `release` | **是** | `gh api .../commits/{sha}/pulls` 校验已合并到 release 的 PR（禁止 `gh pr list --search` 宽匹配）；等待同 SHA `ci.yml` 成功（失败/取消中止）；apply 后结构与线上校验；策略/CDN 变更触发匿名穿透 |
| `release.yml` | push `main` | 否 | 打 tag + CHANGELOG 片段 + 写 `/cloudjian/release/archive`；**零 apply** |
| `drift.yml` | 每周一 03:00 UTC | 否 | `plan -detailed-exitcode`，有差异开 Issue（label `drift`） |
| `state-backup.yml` | 每月 1 日 | 否 | `s3 sync` 状态桶 → artifact 90 天 |

硬约束：

- **凡带 AWS 凭证的 job 必须 `environment: release`**（OIDC sub 口径）；纯 lint 不声明。
- 禁 `pull_request_target`；全部 `uses:` 按 **40 位 commit SHA** 锁。
- 仓库需配置 GitHub Environment `release` + Variable `AWS_TERRAFORM_ROLE_ARN`
  （`arn:aws:iam::<account-id>:role/cloudjian-gha-terraform-role`）。
- 本地复跑：`bash scripts/verify_ci_structure.sh`；plan 摘要：`python scripts/plan_summary.py plan.json`。

## 分支与发布

- `feat/*` → PR：fmt/validate/tflint/checkov + plan 摘要（不部署）
- `release`（PR 合入）：唯一部署环境（release 即线上）；合入前 CI 全绿
- `main`：只打 tag + 写 `/cloudjian/release/archive`，零部署
- **线上资源只由 `deploy.yml` apply（含第一次）**：本地可 `init` / `plan` / `verify_*`，不可 `apply` / `import` / 控制台改；唯一例外是 `scripts/bootstrap_state.sh`（只建状态桶）
- 所有带 AWS 凭证的 job 必须声明 `environment: release`（OIDC sub 口径）
- 分支保护：release/main 必须 PR + CI 全绿 + **Include administrators**

## 上线顺序与验收

1. **infra 发布到 `release`**：apply 成功 → SSM 参数就绪（前后端流水线依赖）。
2. **backend 发布到 `release`**：创建函数 / `live` 别名 / 路由 / 日志组，三条 Schedule 转绿。
3. **frontend 发布到 `release`**：S3 `web/` 同步、CDN 失效、根路径探测通过。
4. 按 `cloudjian_docs/infra/08-运维手册与验收清单.md` §3 逐项确认；常用本地复核脚本：
   - `./scripts/verify_static.sh`、`./scripts/verify_apigw_shell.sh`
   - `./scripts/verify_ssm_live.sh`、`./scripts/verify_bucket_policy.sh`
   - `./scripts/verify_lifecycle_live.sh`（只读：规则对比 + 对象标签抽样）、`./scripts/verify_cdn_matrix.sh`
   - `./scripts/verify_observability_live.sh`
   - `./scripts/verify_routes_live.sh`（期望清单对齐 `cloudjian_backend/routes.json` 的 56 条路由；deploy 流水线使用 `--allow-empty`，首次 infra apply 空路由跳过、注册后失败即阻断）
5. 确认 SNS 订阅确认邮件已点击、`budget_alert_emails` 收件人正确（否则告警/预算邮件收不到）。

## 文档

| 文档 | 用途 |
|-|-|
| [infra 文档目录](https://github.com/tengsihai/cloudjian_docs/blob/main/infra/README.md) | 资源清单、网关、CDN、认证、SSM、流水线、调度告警、运维 |
| [01-项目总览](https://github.com/tengsihai/cloudjian_docs/blob/main/共同文档/01-项目总览.md) | 范围与角色 |
| [02-技术架构](https://github.com/tengsihai/cloudjian_docs/blob/main/共同文档/02-技术架构.md) | 契约真源（§10 部署、§11 安全） |
| [03-需求文档](https://github.com/tengsihai/cloudjian_docs/blob/main/共同文档/03-需求文档.md) | 功能与验收标准 |
| [04-接口文档](https://github.com/tengsihai/cloudjian_docs/blob/main/共同文档/04-接口文档.md) | 路由/错误码 |
