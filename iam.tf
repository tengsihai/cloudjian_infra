# IAM 装配（三仓 GHA 角色、Lambda 执行角色、Scheduler 角色）

module "iam" {
  source = "./modules/iam"

  project               = var.project
  region                = var.region
  data_bucket_arn       = module.storage.data_bucket_arn
  artifacts_bucket_arn  = module.storage.artifacts_bucket_arn
  cdn_distribution_arn  = module.cdn.distribution_arn
  cognito_user_pool_arn = module.cognito.user_pool_arn
  api_id                = module.apigw.api_id
  dynamodb_table_arns   = module.dynamodb.table_arns
  notes_table_arn       = module.dynamodb.notes_table_arn
  shares_table_arn      = module.dynamodb.shares_table_arn
  jobs_table_arn        = module.dynamodb.jobs_table_arn
  users_table_arn       = module.dynamodb.users_table_arn
}
