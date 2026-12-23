# SSM 参数总线装配
# 全部值从既有模块输出派生，禁止写字面量域名/ARN（单一写方）。

module "ssm" {
  source = "./modules/ssm"

  project              = var.project
  region               = var.region
  bucket               = module.storage.data_bucket_id
  artifacts_bucket     = module.storage.artifacts_bucket_id
  cdn_domain           = module.cdn.domain_name
  cdn_arn              = module.cdn.distribution_arn
  api_url              = module.apigw.api_endpoint
  user_pool_id         = module.cognito.user_pool_id
  client_id            = module.cognito.client_id
  lambda_exec_role_arn = module.iam.lambda_role_arn
  lambda_alias         = "live"
  api_id               = module.apigw.api_id
  api_stage            = module.apigw.stage_name
  jwt_authorizer_id    = module.apigw.authorizer_id
  maintenance_role_arn = module.iam.maintenance_role_arn
  pdf_render_role_arn  = module.iam.pdf_render_role_arn

  dynamodb_notes_table  = module.dynamodb.notes_table_name
  dynamodb_dirs_table   = module.dynamodb.dirs_table_name
  dynamodb_shares_table = module.dynamodb.shares_table_name
  dynamodb_jobs_table   = module.dynamodb.jobs_table_name
  dynamodb_users_table  = module.dynamodb.users_table_name
  storage_mode          = var.storage_mode
}
