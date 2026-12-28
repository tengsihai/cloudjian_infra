# IAM 角色与策略
# 三仓 GHA 角色 + lambda 执行角色 + scheduler 角色。
# sub 以 assume-role-with-web-identity 回读的实际值为准；
# 本模块写 environment 口径，immutable subject 形式见 variables.tf 说明。

# ————————————————————————————— 数据来源 —————————————————————————————

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  # GHA OIDC 账号提供方（三仓共用一个 provider，角色用 sub 区分）
  oidc_provider_arn = "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:oidc-provider/token.actions.githubusercontent.com"

  # 2026-07 起 GitHub 在新仓库上启用 immutable subject，sub 形如
  # repo:org@<owner_id>/repo@<repo_id>:environment:release；老仓库仍是
  # repo:org/repo:environment:release。两种形式都放行，用 StringLike 匹配。
  sub_frontend_patterns = [
    "repo:tengsihai/cloudjian_frontend:environment:release",
    "repo:tengsihai@*/cloudjian_frontend@*:environment:release",
  ]
  sub_backend_patterns = [
    "repo:tengsihai/cloudjian_backend:environment:release",
    "repo:tengsihai@*/cloudjian_backend@*:environment:release",
  ]
  sub_terraform_patterns = [
    "repo:tengsihai/cloudjian_infra:environment:release",
    "repo:tengsihai@*/cloudjian_infra@*:environment:release",
  ]

  # 函数清单归 backend；infra 只保留固定别名与 maintenance 名（随 project）
  lambda_alias         = "live"
  maintenance_function = "${var.project}-maintenance-api"
}

# ————————————————————————————— OIDC 提供方 —————————————————————————————

resource "aws_iam_openid_connect_provider" "github" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1", "1c58a3a8518e8759bf075b76b750d4f2df264fcd"]
}

# ————————————————————————————— 前端角色 —————————————————————————————

resource "aws_iam_role" "gha_frontend" {
  name = "${var.project}-gha-frontend-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Federated = aws_iam_openid_connect_provider.github.arn
      }
      Action = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" = local.sub_frontend_patterns
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "gha_frontend" {
  name = "${var.project}-gha-frontend"
  role = aws_iam_role.gha_frontend.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # 对象动作只能到 web/*；s3:prefix 条件只对 List 生效，套在 PutObject 上等于永远拒绝
        Sid      = "WebPrefixOnly"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:DeleteObject", "s3:GetObject"]
        Resource = ["${var.data_bucket_arn}/web/*"]
      },
      {
        # ListBucket 单独一条并限定 prefix（AWS 要求 List 与对象动作分开）
        Sid      = "ListWeb"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = var.data_bucket_arn
        Condition = {
          StringLike = {
            "s3:prefix" = ["web/", "web/*"]
          }
        }
      },
      {
        Sid      = "CloudFrontInvalidation"
        Effect   = "Allow"
        Action   = ["cloudfront:CreateInvalidation"]
        Resource = var.cdn_distribution_arn
      },
      {
        Sid      = "ReadParams"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
        Resource = "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/cloudjian/*"
      },
      {
        # Y3：每 key 单一写方 —— frontend 只能写自己那条
        Sid      = "WriteOwnRelease"
        Effect   = "Allow"
        Action   = ["ssm:PutParameter"]
        Resource = "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/cloudjian/release/frontend"
      }
    ]
  })
}

# ————————————————————————————— 后端角色 —————————————————————————————

resource "aws_iam_role" "gha_backend" {
  name = "${var.project}-gha-backend-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Federated = aws_iam_openid_connect_provider.github.arn
      }
      Action = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" = local.sub_backend_patterns
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "gha_backend" {
  name = "${var.project}-gha-backend"
  role = aws_iam_role.gha_backend.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # 「写后即删」+ 重试清残留必需
        Sid    = "DeployArtifacts"
        Effect = "Allow"
        Action = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"]
        Resource = [
          "${var.data_bucket_arn}/deploy/*",
        ]
      },
      {
        Sid      = "ListDeploy"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = var.data_bucket_arn
        Condition = {
          StringLike = {
            "s3:prefix" = ["deploy/", "deploy/*"]
          }
        }
      },
      {
        # SAM 产物改存制品桶；数据桶 deploy/ 仅过渡期保留，清理后移除上一段
        Sid    = "DeployArtifactsBucket"
        Effect = "Allow"
        Action = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"]
        Resource = [
          "${var.artifacts_bucket_arn}/*",
        ]
      },
      {
        Sid      = "ListArtifactsBucket"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = var.artifacts_bucket_arn
        Condition = {
          StringLike = {
            "s3:prefix" = ["deploy/", "deploy/*"]
          }
        }
      },
      {
        # Lambda 全套发布动作（maintenance 也由本仓创建）
        Sid    = "LambdaPublish"
        Effect = "Allow"
        Action = [
          "lambda:CreateFunction",
          "lambda:DeleteFunction",
          "lambda:GetFunction",
          "lambda:GetFunctionConfiguration",
          "lambda:GetAlias",
          "lambda:ListAliases",
          "lambda:ListVersionsByFunction",
          "lambda:UpdateFunctionCode",
          "lambda:UpdateFunctionConfiguration",
          "lambda:PutFunctionConcurrency",
          "lambda:GetFunctionConcurrency",
          "lambda:DeleteFunctionConcurrency",
          "lambda:PublishVersion",
          "lambda:CreateAlias",
          "lambda:UpdateAlias",
          "lambda:DeleteAlias",
          "lambda:ListTags",
          "lambda:AddPermission",
          "lambda:RemovePermission",
          "lambda:GetPolicy",
          "lambda:PublishLayerVersion",
          "lambda:GetLayerVersion",
          "lambda:ListLayerVersions",
          "lambda:InvokeFunction",
          "lambda:ListFunctions",
          "lambda:TagResource",
          "lambda:UntagResource",
        ]
        Resource = [
          "arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:cloudjian-*",
          "arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:cloudjian-*:*",
        ]
      },
      {
        Sid    = "LambdaLayer"
        Effect = "Allow"
        Action = [
          "lambda:PublishLayerVersion",
          "lambda:GetLayerVersion",
          "lambda:ListLayerVersions",
        ]
        Resource = "arn:${local.partition}:lambda:${var.region}:${local.account_id}:layer:cloudjian-*"
      },
      {
        # 路由与集成归 backend：新增接口只改 backend，不动 infra
        Sid    = "ManageApiRoutes"
        Effect = "Allow"
        Action = ["apigateway:GET", "apigateway:POST", "apigateway:PATCH", "apigateway:DELETE"]
        Resource = [
          "arn:${local.partition}:apigateway:${var.region}::/apis/${var.api_id}",
          "arn:${local.partition}:apigateway:${var.region}::/apis/${var.api_id}/*",
        ]
      },
      {
        # 函数发布走 SAM：CloudFormation 栈也归 backend 自己管，栈名限定 cloudjian-*
        Sid    = "DeployStack"
        Effect = "Allow"
        Action = [
          "cloudformation:CreateStack",
          "cloudformation:UpdateStack",
          "cloudformation:DeleteStack",
          "cloudformation:DescribeStacks",
          "cloudformation:DescribeStackEvents",
          "cloudformation:DescribeStackResource",
          "cloudformation:DescribeStackResources",
          "cloudformation:ListStackResources",
          "cloudformation:GetTemplate",
          "cloudformation:CreateChangeSet",
          "cloudformation:DescribeChangeSet",
          "cloudformation:ExecuteChangeSet",
          "cloudformation:DeleteChangeSet",
          "cloudformation:ListChangeSets",
          "cloudformation:TagResource",
          "cloudformation:UntagResource",
        ]
        Resource = [
          "arn:${local.partition}:cloudformation:${var.region}:${local.account_id}:stack/cloudjian-*/*",
          # SAM 的 Transform 会被当成待授权资源（账户段固定为 aws）
          "arn:${local.partition}:cloudformation:${var.region}:aws:transform/Serverless-2016-10-31",
        ]
      },
      {
        # 模板校验/汇总没有资源维度，只能放到 *
        Sid      = "TemplateSummary"
        Effect   = "Allow"
        Action   = ["cloudformation:GetTemplateSummary", "cloudformation:ValidateTemplate"]
        Resource = "*"
      },
      {
        # 函数由 backend 创建；日志组用 Lambda 默认组并设 30 天保留
        Sid    = "FunctionLogs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup", "logs:DeleteLogGroup", "logs:PutRetentionPolicy",
          "logs:TagLogGroup", "logs:TagResource",
        ]
        Resource = [
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/cloudjian-*",
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/cloudjian-*:*",
        ]
      },
      {
        # DescribeLogGroups 是列表接口，不支持资源级授权；只读元数据，不含日志内容
        Sid      = "DescribeLogs"
        Effect   = "Allow"
        Action   = ["logs:DescribeLogGroups"]
        Resource = "*"
      },
      {
        # 精确到 lambda-role：业务函数共用 lambda_execution，维护函数用 maintenance，PDF 渲染用 pdf_render
        Sid    = "PassLambdaRole"
        Effect = "Allow"
        Action = ["iam:PassRole"]
        Resource = [
          aws_iam_role.lambda_execution.arn,
          aws_iam_role.maintenance.arn,
          aws_iam_role.pdf_render.arn,
        ]
        Condition = {
          StringEquals = {
            "iam:PassedToService" = "lambda.amazonaws.com"
          }
        }
      },
      {
        Sid      = "ReadParams"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
        Resource = "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/cloudjian/*"
      },
      {
        # Y3：单一写方 —— backend 只写自己那条 release/backend，不得碰 archive/frontend
        Sid    = "WriteOwnParams"
        Effect = "Allow"
        Action = ["ssm:PutParameter"]
        Resource = [
          "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/cloudjian/release/backend",
          "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/cloudjian/lambda-*",
        ]
      },
      {
        # 部署失败 job 写 PublishFailed；PutMetricData 不支持资源级授权，按 namespace 收窄
        Sid      = "PublishMetrics"
        Effect   = "Allow"
        Action   = ["cloudwatch:PutMetricData"]
        Resource = "*"
        Condition = {
          StringEquals = {
            "cloudwatch:namespace" = var.project
          }
        }
      }
    ]
  })
}

# ————————————————————————————— Terraform 角色 —————————————————————————————

resource "aws_iam_role" "gha_terraform" {
  name = "${var.project}-gha-terraform-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Federated = aws_iam_openid_connect_provider.github.arn
      }
      Action = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" = local.sub_terraform_patterns
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "gha_terraform" {
  name = "${var.project}-gha-terraform"
  role = aws_iam_role.gha_terraform.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # 显式列举 cloudjian-* 角色；不含 lambda:*（权限层保证 infra 不碰函数）
        Sid    = "ManageCloudjianRoles"
        Effect = "Allow"
        Action = [
          "iam:CreateRole", "iam:DeleteRole", "iam:GetRole", "iam:UpdateAssumeRolePolicy",
          "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:GetRolePolicy",
          "iam:TagRole", "iam:UntagRole", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies",
          "iam:CreatePolicy", "iam:DeletePolicy", "iam:GetPolicy", "iam:GetPolicyVersion",
          "iam:CreatePolicyVersion", "iam:DeletePolicyVersion", "iam:ListPolicyVersions",
          "iam:AttachRolePolicy", "iam:DetachRolePolicy",
          "iam:CreateOpenIDConnectProvider", "iam:DeleteOpenIDConnectProvider", "iam:GetOpenIDConnectProvider",
          "iam:TagOpenIDConnectProvider", "iam:UntagOpenIDConnectProvider",
          # 刷新时读标签用
          "iam:ListRoleTags", "iam:ListPolicyTags", "iam:ListOpenIDConnectProviderTags",
          "iam:ListInstanceProfilesForRole",
        ]
        Resource = [
          "arn:${local.partition}:iam::${local.account_id}:role/${var.project}-*",
          "arn:${local.partition}:iam::${local.account_id}:policy/${var.project}-*",
          local.oidc_provider_arn,
        ]
      },
      {
        # PassRole 仅限调度角色
        Sid      = "PassSchedulerRole"
        Effect   = "Allow"
        Action   = ["iam:PassRole"]
        Resource = aws_iam_role.scheduler.arn
        Condition = {
          StringEquals = {
            "iam:PassedToService" = "scheduler.amazonaws.com"
          }
        }
      },
      {
        # 数据桶 + 状态桶（ARN 显式列举）
        # 注：DeleteBucketLifecycle 实际校验的是 s3:PutLifecycleConfiguration
        # （不是 PutBucketLifecycleConfiguration），两者都要。
        Sid    = "ManageBuckets"
        Effect = "Allow"
        Action = [
          "s3:CreateBucket", "s3:DeleteBucket", "s3:GetBucketLocation", "s3:GetBucketPolicy",
          "s3:PutBucketPolicy", "s3:DeleteBucketPolicy", "s3:GetBucketVersioning",
          "s3:PutBucketVersioning", "s3:GetEncryptionConfiguration", "s3:PutEncryptionConfiguration",
          "s3:GetBucketPublicAccessBlock", "s3:PutBucketPublicAccessBlock",
          "s3:GetBucketCORS", "s3:PutBucketCORS", "s3:DeleteBucketCORS",
          "s3:GetBucketLifecycleConfiguration", "s3:PutBucketLifecycleConfiguration",
          "s3:PutLifecycleConfiguration", "s3:DeleteBucketLifecycle",
          "s3:GetBucketLogging", "s3:PutBucketLogging", "s3:GetBucketOwnershipControls",
          "s3:PutBucketOwnershipControls", "s3:GetBucketTagging", "s3:PutBucketTagging",
          "s3:GetLifecycleConfiguration", "s3:ListAllMyBuckets",
          "s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket",
          "s3:GetObjectVersion", "s3:DeleteObjectVersion", "s3:GetObjectTagging",
          "s3:PutObjectAcl", "s3:GetObjectAcl",
          "s3:PutBucketAcl", "s3:GetBucketAcl",
          # 刷新（plan）时 terraform 会逐个读桶属性：网站配置、请求付款、加速、
          # 复制、对象锁、通知等，逐条列举容易漏，这里放开到 GetBucket*
          "s3:GetBucket*", "s3:GetAccelerateConfiguration", "s3:ListBucket*",
          "s3:GetReplicationConfiguration", "s3:GetInventoryConfiguration",
          "s3:GetAnalyticsConfiguration", "s3:GetMetricsConfiguration",
          "s3:GetIntelligentTieringConfiguration", "s3:GetBucketNotification",
          "s3:PutBucketNotification",
        ]
        Resource = [
          var.data_bucket_arn,
          "${var.data_bucket_arn}/*",
          "arn:${local.partition}:s3:::${var.project}-tfstate-tokyo",
          "arn:${local.partition}:s3:::${var.project}-tfstate-tokyo/*",
          # 制品桶按名列举（不用模块输出 ARN）：桶由本角色创建，引用输出会形成
          # 「策略等桶、桶等策略」的循环；命名由 storage 模块固定。
          "arn:${local.partition}:s3:::${var.project}-artifacts-tokyo",
          "arn:${local.partition}:s3:::${var.project}-artifacts-tokyo/*",
        ]
      },
      {
        # DynamoDB 表/索引全生命周期；ListTables/DescribeLimits 是账号级动作，另列
        Sid    = "ManageDynamoDB"
        Effect = "Allow"
        Action = ["dynamodb:*"]
        Resource = [
          "arn:${local.partition}:dynamodb:${var.region}:${local.account_id}:table/${var.project}-*",
          "arn:${local.partition}:dynamodb:${var.region}:${local.account_id}:table/${var.project}-*/index/*",
        ]
      },
      {
        Sid      = "ListDynamoDB"
        Effect   = "Allow"
        Action   = ["dynamodb:ListTables", "dynamodb:DescribeLimits"]
        Resource = "*"
      },
      {
        Sid      = "ManageCDN"
        Effect   = "Allow"
        Action   = ["cloudfront:*"]
        Resource = "*"
      },
      {
        Sid    = "ManageCognito"
        Effect = "Allow"
        Action = ["cognito-idp:*"]
        Resource = [
          "arn:${local.partition}:cognito-idp:${var.region}:${local.account_id}:userpool/*",
        ]
      },
      {
        # 区域收窄（取舍：api-id 含随机段无法按名收窄）
        Sid    = "ManageAPIGW"
        Effect = "Allow"
        Action = ["apigateway:*"]
        Resource = [
          "arn:${local.partition}:apigateway:${var.region}::/apis/*",
          "arn:${local.partition}:apigateway:${var.region}::/restapis/*",
        ]
      },
      {
        Sid    = "ManageLogs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup", "logs:DeleteLogGroup", "logs:PutRetentionPolicy",
          "logs:DeleteRetentionPolicy", "logs:PutMetricFilter",
          "logs:DeleteMetricFilter", "logs:DescribeMetricFilters", "logs:PutSubscriptionFilter",
          "logs:DeleteSubscriptionFilter", "logs:TagResource", "logs:UntagResource",
          "logs:PutLogEvents", "logs:CreateLogStream", "logs:DescribeLogStreams",
          "logs:ListTagsForResource", "logs:ListTagsLogGroup",
        ]
        Resource = [
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/cloudjian-*",
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/cloudjian-*:*",
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:cloudjian-*",
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:cloudjian-*:*",
        ]
      },
      {
        # SSM：infra 是 /cloudjian/* 主写方（release/backend|frontend 除外，但 Put 放宽到
        # 整前缀以便 apply 写参数；三仓互不覆盖由各角色自己的 Put 限制造成）
        Sid    = "ManageParams"
        Effect = "Allow"
        Action = [
          "ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath",
          "ssm:PutParameter", "ssm:DeleteParameter",
          "ssm:LabelParameterVersion", "ssm:RemoveTagsFromResource", "ssm:AddTagsToResource",
          "ssm:ListTagsForResource",
        ]
        Resource = "arn:${local.partition}:ssm:${var.region}:${local.account_id}:parameter/cloudjian*"
      },
      {
        # 账号级只读动作：不接受具体资源 ARN，只能给 *
        # scheduler:List* 为 live 校验所需，请求资源为 schedule-group/*，按前缀收窄会 implicitDeny
        Sid    = "AccountLevelReads"
        Effect = "Allow"
        Action = [
          "ssm:DescribeParameters", "logs:DescribeLogGroups",
          "scheduler:ListScheduleGroups", "scheduler:ListSchedules",
        ]
        Resource = "*"
      },
      {
        # DescribeBudgets 实际校验 budgets:ViewBudget，请求资源为字面 budget/*；
        # ManageBudgets 收窄到 budget/cloudjian* 对不上，live 校验会 AccessDenied。
        # 这里只放行只读动作，写动作仍走 ManageBudgets。
        Sid      = "ViewBudgets"
        Effect   = "Allow"
        Action   = ["budgets:ViewBudget", "budgets:DescribeBudgets"]
        Resource = "arn:${local.partition}:budgets::${local.account_id}:budget/*"
      },
      {
        Sid      = "ManageBudgets"
        Effect   = "Allow"
        Action   = ["budgets:*"]
        Resource = "arn:${local.partition}:budgets::${local.account_id}:budget/${var.project}*"
      },
      {
        # 调度（漏了会让 apply 建调度 AccessDenied）
        Sid    = "ManageScheduler"
        Effect = "Allow"
        Action = [
          "scheduler:CreateSchedule", "scheduler:GetSchedule", "scheduler:UpdateSchedule",
          "scheduler:DeleteSchedule",
          "scheduler:CreateScheduleGroup", "scheduler:DeleteScheduleGroup", "scheduler:GetScheduleGroup",
          "scheduler:TagResource", "scheduler:UntagResource",
          "scheduler:ListTagsForResource",
        ]
        Resource = [
          "arn:${local.partition}:scheduler:${var.region}:${local.account_id}:schedule-group/${var.project}-*",
          "arn:${local.partition}:scheduler:${var.region}:${local.account_id}:schedule/${var.project}-*",
        ]
      },
      {
        # 告警：PutMetricAlarm 等；资源按 cloudjian-* 前缀收窄
        Sid    = "ManageAlarms"
        Effect = "Allow"
        Action = [
          "cloudwatch:PutMetricAlarm", "cloudwatch:DeleteAlarms", "cloudwatch:DescribeAlarms",
          "cloudwatch:TagResource", "cloudwatch:UntagResource", "cloudwatch:ListTagsForResource",
          "cloudwatch:PutMetricData",
        ]
        Resource = [
          "arn:${local.partition}:cloudwatch:${var.region}:${local.account_id}:alarm:cloudjian-*",
          "arn:${local.partition}:cloudwatch:${var.region}:${local.account_id}:*",
        ]
      },
      {
        # SNS 告警主题（80%/100% 邮件与告警动作）
        Sid    = "ManageAlarmTopics"
        Effect = "Allow"
        Action = [
          "sns:CreateTopic", "sns:DeleteTopic", "sns:GetTopicAttributes", "sns:SetTopicAttributes",
          "sns:Subscribe", "sns:Unsubscribe", "sns:ListSubscriptionsByTopic", "sns:Publish",
          "sns:TagResource", "sns:UntagResource", "sns:ListTagsForResource",
        ]
        Resource = [
          "arn:${local.partition}:sns:${var.region}:${local.account_id}:cloudjian-*",
        ]
      },
      {
        # Cost Allocation Tags 激活
        Sid      = "CostTags"
        Effect   = "Allow"
        Action   = ["ce:CreateCostAllocationTag", "ce:UpdateCostAllocationTagStatus", "ce:ListCostAllocationTags"]
        Resource = "*"
      },
      {
        # IAM 只读辅助（策略模拟）
        Sid      = "IAMReadOnly"
        Effect   = "Allow"
        Action   = ["iam:GetRole", "iam:SimulatePrincipalPolicy"]
        Resource = "*"
      }
    ]
  })
}

# ————————————————————————————— Lambda 执行角色 —————————————————————————————
# 归 infra 创建；backend 挂载不修改

resource "aws_iam_role" "lambda_execution" {
  name = "${var.project}-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "lambda_execution" {
  name = "${var.project}-lambda"
  role = aws_iam_role.lambda_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # 限 users/*、桶根 publinks/*、public_index/* 与 exports/*，不含 deploy/* 等其它前缀
        # DeleteObjectVersion 供「彻底删除」物理删干净（桶开了版本控制）
        # PutObjectTagging：写侧打 cj:retention=30d/1d 标签，生命周期只认标签（禁前缀规则）
        Sid    = "S3UserData"
        Effect = "Allow"
        Action = [
          "s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion",
          "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts",
          "s3:PutObjectTagging",
        ]
        Resource = [
          "${var.data_bucket_arn}/users/*",
          # 公开链接指针在桶根 publinks/，不在用户目录下
          "${var.data_bucket_arn}/publinks/*",
          # 全局公开搜索索引在桶根 public_index/（保存/删除/重建时写入）
          "${var.data_bucket_arn}/public_index/*",
          # 导出包在桶根 exports/，不在用户目录下
          "${var.data_bucket_arn}/exports/*",
        ]
      },
      {
        Sid      = "S3ListUsers"
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:ListBucketVersions", "s3:GetBucketLocation", "s3:GetBucketTagging"]
        Resource = var.data_bucket_arn
        Condition = {
          StringLike = {
            "s3:prefix" = ["users/", "users/*", "publinks/", "publinks/*", "public_index/", "public_index/*", "exports/", "exports/*", ""]
          }
        }
      },
      {
        # 含 CreateLogGroup（AWSLambdaBasicExecutionRole 标准项）
        Sid    = "Logs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents",
          "logs:DescribeLogStreams", "logs:TagLogGroup",
        ]
        Resource = [
          # 默认路径 + 自定义组（组名 = 函数名）
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/cloudjian-*",
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/cloudjian-*:*",
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:cloudjian-*",
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:cloudjian-*:*",
        ]
      },
      {
        # Cognito 11 动作，逐一列举限本池（AdminDeleteUser 供删除用户收尾，ChangePassword 供自助改密，
        # AdminSetUserPassword 供管理员重置密码：Permanent=false → 下次登录强制改密）
        Sid    = "Cognito"
        Effect = "Allow"
        Action = [
          "cognito-idp:GetUser",
          "cognito-idp:AdminGetUser",
          "cognito-idp:AdminUserGlobalSignOut",
          "cognito-idp:AdminCreateUser",
          "cognito-idp:AdminAddUserToGroup",
          "cognito-idp:AdminRemoveUserFromGroup",
          "cognito-idp:AdminDisableUser",
          "cognito-idp:AdminEnableUser",
          "cognito-idp:AdminSetUserPassword",
          "cognito-idp:AdminDeleteUser",
          "cognito-idp:ChangePassword",
        ]
        Resource = var.cognito_user_pool_arn
      },
      {
        # 异步任务自调用（InvocationType=Event）：只放 :live 别名，不含 $LATEST 与其它别名
        Sid      = "LambdaSelfInvoke"
        Effect   = "Allow"
        Action   = ["lambda:InvokeFunction"]
        Resource = "arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:${var.project}-*:${local.lambda_alias}"
      },
      {
        # CloudFront 失效（停止分享 / 撤销公开链接时清 CDN）
        # 由 lambda 执行；创建失效也允许（小规模）
        Sid      = "CFInvalidation"
        Effect   = "Allow"
        Action   = ["cloudfront:CreateInvalidation"]
        Resource = var.cdn_distribution_arn
      }
    ]
  })
}

# DynamoDB 数据面：Lambda 读写元数据表（notes/dirs/shares/jobs/users）
# 单独成策略，避免把数据面动作混进 S3/Cognito 段。
resource "aws_iam_role_policy" "lambda_dynamodb" {
  count = length(var.dynamodb_table_arns) > 0 ? 1 : 0

  name = "${var.project}-lambda-dynamodb"
  role = aws_iam_role.lambda_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid    = "MetadataTables"
      Effect = "Allow"
      Action = [
        "dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem",
        "dynamodb:Query", "dynamodb:Scan",
        "dynamodb:BatchGetItem", "dynamodb:BatchWriteItem",
        "dynamodb:TransactWriteItems", "dynamodb:ConditionCheckItem",
      ]
      Resource = concat(
        var.dynamodb_table_arns,
        [for arn in var.dynamodb_table_arns : "${arn}/index/*"],
      )
    }]
  })
}

# ————————————————————————————— PDF 渲染函数角色 —————————————————————————————
# 处理用户可控 HTML/SVG，单列最小权限角色：只读本次任务临时 HTML
# （exports/{owner}/tmp/{job_id}.html）、写 exports/{owner}/{note_id}-{ts}.pdf 并打
# cj:retention=1d 标签、写自身日志组；不授予 DynamoDB / Cognito / 其他 S3 前缀权限。

resource "aws_iam_role" "pdf_render" {
  name = "${var.project}-pdf-render-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "pdf_render" {
  name = "${var.project}-pdf-render"
  role = aws_iam_role.pdf_render.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadExportHtml"
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = ["${var.data_bucket_arn}/exports/*/tmp/*.html"]
      },
      {
        # PutObject 带 Tagging 参数需要 s3:PutObjectTagging（cj:retention=1d 生命周期标签）
        Sid      = "WriteExportPdf"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:PutObjectTagging"]
        Resource = ["${var.data_bucket_arn}/exports/*/*.pdf"]
      },
      {
        Sid    = "Logs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents",
          "logs:DescribeLogStreams", "logs:TagLogGroup",
        ]
        Resource = [
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${var.project}-pdf-render-api",
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${var.project}-pdf-render-api:*",
        ]
      },
    ]
  })
}

# ————————————————————————————— Scheduler 角色 —————————————————————————————

resource "aws_iam_role" "scheduler" {
  name = "${var.project}-scheduler-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "scheduler.amazonaws.com" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = local.account_id
          }
          ArnLike = {
            "aws:SourceArn" = "arn:${local.partition}:scheduler:${var.region}:${local.account_id}:schedule-group/${var.project}-*"
          }
        }
      }
    ]
  })
}

resource "aws_iam_role_policy" "scheduler" {
  name = "${var.project}-scheduler"
  role = aws_iam_role.scheduler.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["lambda:InvokeFunction"]
      Resource = "arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:${local.maintenance_function}:${local.lambda_alias}"
    }]
  })
}

# ————————————————————————————— 维护函数角色 —————————————————————————————
# docs/backend/功能设计/45-维护任务 §6：只接受 EventBridge 触发，执行角色不授予
# 写笔记与写图片的权限。所以 maintenance 单列角色：只读网关/Lambda 元数据，
# 只写 users/*/search/ 与 public_index/ 下的段合并产物、publinks/_by_note/ 反查索引、
# publinks/_owners/ 当前代际 owner 索引、maintenance/index_check_cursor.json 游标；
# DynamoDB 按表最小权限（见 maintenance_dynamodb：users 仅 Scan + 条件 UpdateItem access_logs）。
# 共享收件箱已由 shares.ByGrantee 直接查询，不写 _share_inbox。

resource "aws_iam_role" "maintenance" {
  name = "${var.project}-maintenance-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "maintenance" {
  name = "${var.project}-maintenance"
  role = aws_iam_role.maintenance.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # weekly_contract：读路由清单，与 56 条比对
        Sid    = "ReadApiMetadata"
        Effect = "Allow"
        Action = ["apigateway:GET"]
        Resource = [
          "arn:${local.partition}:apigateway:${var.region}::/apis/${var.api_id}",
          "arn:${local.partition}:apigateway:${var.region}::/apis/${var.api_id}/*",
        ]
      },
      {
        # weekly_contract：查 60 个函数的别名、版本与逐函数层引用
        Sid    = "ReadLambdaMetadata"
        Effect = "Allow"
        Action = [
          "lambda:GetFunction", "lambda:GetFunctionConfiguration", "lambda:GetAlias",
          "lambda:ListAliases", "lambda:ListVersionsByFunction", "lambda:ListTags",
        ]
        Resource = [
          "arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:${var.project}-*",
          "arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:${var.project}-*:*",
        ]
      },
      {
        # weekly_contract：读三个 Layer（cloudjian-common / cloudjian-lib / cloudjian-pdf）元数据
        Sid      = "ReadLayerMetadata"
        Effect   = "Allow"
        Action   = ["lambda:ListLayerVersions", "lambda:GetLayerVersion"]
        Resource = "arn:${local.partition}:lambda:${var.region}:${local.account_id}:layer:${var.project}-*"
      },
      {
        # daily_reconcile 读 shares/ 与注册表、对账 publinks 真源；daily_index_check 只读抽查
        # （含 public_index、assets/_refs.msgpack）并读取持久化游标
        Sid    = "ReadUserData"
        Effect = "Allow"
        Action = ["s3:GetObject"]
        Resource = [
          "${var.data_bucket_arn}/users/*",
          "${var.data_bucket_arn}/public_index/*",
          "${var.data_bucket_arn}/publinks/*",
          "${var.data_bucket_arn}/maintenance/index_check_cursor.json",
        ]
      },
      {
        # 有 List 才拿得到 404 与目录枚举
        Sid      = "ListUsers"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = var.data_bucket_arn
        Condition = {
          StringLike = {
            "s3:prefix" = ["users/", "users/*", "public_index/", "public_index/*", "publinks/", "publinks/*"]
          }
        }
      },
      {
        # daily_index_check 段合并：回放段写 base 分片、写 compaction 水位、删已合并段。
        # 只到 search/ 与 public_index/ 前缀；正文（notes/）与图片（assets/）仍不可写。
        Sid      = "WriteSearchIndex"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = ["${var.data_bucket_arn}/users/*/search/*", "${var.data_bucket_arn}/public_index/*"]
      },
      {
        # daily_reconcile 回填/修复按笔记反查索引并清理陈旧指针；仅限 _by_note/ 前缀。
        # PutObjectTagging：指针写侧打 cj:retention=30d 标签（与在线激活路径一致）。
        Sid      = "WritePublishByNoteIndex"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:PutObjectTagging", "s3:DeleteObject"]
        Resource = ["${var.data_bucket_arn}/publinks/_by_note/*"]
      },
      {
        # daily_reconcile 按 publinks 真源重建当前代际 owner 索引（派生索引）；仅限 _owners/ 前缀。
        # 无需打标：owner 索引不带 retention 标签。
        Sid    = "WritePublishOwnerIndex"
        Effect = "Allow"
        Action = ["s3:PutObject"]
        Resource = [
          "${var.data_bucket_arn}/publinks/_owners/*",
          "${var.data_bucket_arn}/publinks/_owners/generations/*",
        ]
      },
      {
        # daily_index_check 持久化跨轮抽样游标（仅此单对象）。
        Sid      = "WriteMaintenanceCursor"
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = ["${var.data_bucket_arn}/maintenance/index_check_cursor.json"]
      },
      {
        # daily_reconcile：回收站过期清理与卡住任务重新投递（reason=start/continue）
        Sid    = "InvokeJobsWorker"
        Effect = "Allow"
        Action = ["lambda:InvokeFunction"]
        Resource = [
          "arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:${var.project}-jobs-run-api",
          "arn:${local.partition}:lambda:${var.region}:${local.account_id}:function:${var.project}-jobs-run-api:${local.lambda_alias}",
        ]
      },
      {
        Sid    = "Logs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents",
          "logs:DescribeLogStreams", "logs:TagLogGroup",
        ]
        Resource = [
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${local.maintenance_function}",
          "arn:${local.partition}:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${local.maintenance_function}:*",
        ]
      },
    ]
  })
}

# 维护函数：按实际职责授予 DynamoDB 最小权限（见 docs/backend/共同设计/05-DynamoDB设计 §6.2 / 审计 M-19）。
# notes 只读、users 仅 Scan + 条件 UpdateItem（异步回填 access_logs 归属地）、shares/jobs 仅修 ttl、
# jobs 建清理任务与锁、扫描卡住任务；不授予写入 notes/dirs、共享业务字段或图片的权限。
resource "aws_iam_role_policy" "maintenance_dynamodb" {
  count = length(var.dynamodb_table_arns) > 0 ? 1 : 0

  name = "${var.project}-maintenance-dynamodb"
  role = aws_iam_role.maintenance.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadNotes"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:Query"]
        Resource = [var.notes_table_arn, "${var.notes_table_arn}/index/*"]
      },
      {
        # daily_reconcile 异步回填 access_logs[].location，条件写 expected_updated_at
        Sid      = "ReadUsersAndBackfillAccessLogs"
        Effect   = "Allow"
        Action   = ["dynamodb:Scan", "dynamodb:UpdateItem"]
        Resource = var.users_table_arn
      },
      {
        Sid      = "ReadSharesAndRepairTtl"
        Effect   = "Allow"
        Action   = ["dynamodb:Scan", "dynamodb:UpdateItem"]
        Resource = var.shares_table_arn
      },
      {
        Sid      = "JobsAndRepairTtl"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:Scan"]
        Resource = var.jobs_table_arn
      },
    ]
  })
}
