# DynamoDB 元数据表装配
# 表结构见 docs/backend/共同设计/05-DynamoDB设计.md
# 搜索倒排仍留 S3 Parquet（方案 A），不建 search 表。

module "dynamodb" {
  source = "./modules/dynamodb"

  project = var.project
}
