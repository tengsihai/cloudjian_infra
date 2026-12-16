# Cognito 用户池与 App Client
# - App Client：Access/Id 各 20h、RefreshToken 自登录起 14 天固定、WriteAttributes 空、Revocation
# - 密码策略：Cognito 只能管下限与字符类别；20 位上限由前端 + Lambda 校验（业务侧约束）
# - Groups：admin / user（role 真源在注册表，Group 只影响前端菜单）

resource "aws_cognito_user_pool" "main" {
  name = "${var.project}-userpool-tokyo"

  # 自建登录页走 InitiateAuth(USER_SRP_AUTH)，不用 Hosted UI（命名规范 13.1）
  mfa_configuration = "OFF"

  auto_verified_attributes = [] # 邮箱/手机均不自动验证；开号由 admin-api 完成

  password_policy {
    minimum_length    = 8
    require_lowercase = true
    require_uppercase = true
    require_numbers   = true
    require_symbols   = false # P-B：不强制符号
    # 注意：Cognito 无 MaximumLength 字段；20 位上限靠前端 + Lambda 前置校验
  }

  # 用户名作为登录标识：不设 username_attributes（仅接受 email/phone），
  # 用自定义 username schema（admin 开号时指定 username）
  username_configuration {
    case_sensitive = true
  }

  # username 是登录标识本身，天然必填；schema 里只能 required = false
  # （Cognito 不支持必填自定义属性），3–64 长度由 admin-api 校验
  schema {
    name                = "username"
    attribute_data_type = "String"
    required            = false
    mutable             = false
    string_attribute_constraints {
      min_length = 3
      max_length = 64
    }
  }

  # 改密后 auth_time >= password_changed_at 由 Lambda 比对
  # 这里不开 advanced security（额外费用，成本预算内无此项目）
}

resource "aws_cognito_user_pool_client" "app" {
  name         = "${var.project}-app-client"
  user_pool_id = aws_cognito_user_pool.main.id

  generate_secret                      = false # 公共客户端（浏览器 SPA）
  prevent_user_existence_errors        = "ENABLED"
  enable_token_revocation              = true
  allowed_oauth_flows_user_pool_client = false

  # SPA 用 InitiateAuth(REFRESH_TOKEN_AUTH) 自动换新 AccessToken，必须显式允许该流。
  # 注意：Cognito 的 refresh token 轮换与 REFRESH_TOKEN_AUTH 互斥，开启轮换后
  # 浏览器端只能改用 GetTokensFromRefreshToken（需 AWS 凭证签名）或带域名的
  # OAuth /oauth2/token；因此在当前的纯 SPA 架构下关闭轮换。
  explicit_auth_flows = [
    "ALLOW_USER_SRP_AUTH",
    "ALLOW_REFRESH_TOKEN_AUTH",
  ]

  # Access/Id 各 20h；RefreshToken 自首次登录起 14 天固定有效。Cognito 的轮换
  # 只会在同一窗口内换发新 token，并不会延长有效期，因此这里不提供「滑动续期」。
  # 14 天是产品取舍：凭证有效期短一些以降低泄露风险，代价是活跃用户也需两周重登一次。
  access_token_validity  = 20
  id_token_validity      = 20
  refresh_token_validity = 14

  token_validity_units {
    access_token  = "hours"
    id_token      = "hours"
    refresh_token = "days"
  }

  # 轮换与 REFRESH_TOKEN_AUTH 不兼容；关闭轮换，SPA 才能持续续期 AccessToken。
  # grace 必须显式写 0：DISABLED 时 AWS 返回 0，省略会触发 provider
  # "inconsistent result after apply"（配置 null，远端 0）。
  refresh_token_rotation {
    feature                    = "DISABLED"
    retry_grace_period_seconds = 0
  }

  # WriteAttributes 为空集：不允许客户端改写属性
  write_attributes = []

  # 回调：自建登录页，无 Hosted UI 回调
  callback_urls = []
  logout_urls   = []
}

# —— Groups（前端菜单用；权限真源仍是注册表 role） ——

resource "aws_cognito_user_group" "admin" {
  name         = "admin"
  user_pool_id = aws_cognito_user_pool.main.id
  description  = "CloudJian administrators (menu only; role truth = _registry.parquet)"
  precedence   = 1
}

resource "aws_cognito_user_group" "user" {
  name         = "user"
  user_pool_id = aws_cognito_user_pool.main.id
  description  = "CloudJian default users"
  precedence   = 100
}
