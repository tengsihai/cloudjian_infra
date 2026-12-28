# 桶策略与 CORS 装配（依赖 cdn 输出的分发 ARN/域名）
# 桶策略只允许两条 Resource；SourceArn 用分发 ARN，禁止写死账户 ID。

module "cdn" {
  source = "./modules/cdn"

  project                          = var.project
  data_bucket_regional_domain_name = module.storage.data_bucket_regional_domain_name
}

# 二段式：storage 提供桶，cdn 提供分发；桶策略在根上组装以避免模块循环
resource "aws_s3_bucket_policy" "data_cloudfront" {
  bucket = module.storage.data_bucket_id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowCloudFrontReadWeb"
        Effect    = "Allow"
        Principal = { Service = "cloudfront.amazonaws.com" }
        Action    = "s3:GetObject"
        Resource  = ["${module.storage.data_bucket_arn}/web/*"]
        Condition = {
          StringEquals = {
            "AWS:SourceArn" = module.cdn.distribution_arn
          }
        }
      },
      {
        Sid       = "AllowCloudFrontReadPublicAssets"
        Effect    = "Allow"
        Principal = { Service = "cloudfront.amazonaws.com" }
        Action    = "s3:GetObject"
        Resource  = ["${module.storage.data_bucket_arn}/users/*/assets/public/*"]
        Condition = {
          StringEquals = {
            "AWS:SourceArn" = module.cdn.distribution_arn
          }
        }
      },
      # CloudFront 对缺失对象要回 404（而不是 403），需要按前缀查一次 ListBucket；
      # 前缀严格限定在白名单内，不引入桶列表能力。
      {
        Sid       = "AllowCloudFrontListPublicPrefixes"
        Effect    = "Allow"
        Principal = { Service = "cloudfront.amazonaws.com" }
        Action    = "s3:ListBucket"
        Resource  = [module.storage.data_bucket_arn]
        Condition = {
          StringEquals = {
            "AWS:SourceArn" = module.cdn.distribution_arn
          }
          StringLike = {
            "s3:prefix" = ["web/*", "users/*/assets/public/*"]
          }
        }
      }
    ]
  })

  depends_on = [module.storage]
}

# CORS：直传/读图；ExposeHeaders 必须含 ETag（否则前端直传后登记必失败）
# POST 必须保留：图片/文件库走 presign_post 的浏览器直传（multipart/form-data），
# 缺 POST 时 S3 不返回 ACAO，浏览器报 CORS 错误；PUT 保留给 presign_put 兼容调用。
resource "aws_s3_bucket_cors_configuration" "data" {
  bucket = module.storage.data_bucket_id

  cors_rule {
    allowed_headers = ["*"]
    allowed_methods = ["GET", "PUT", "HEAD", "POST"]
    allowed_origins = ["https://${module.cdn.domain_name}"]
    expose_headers  = ["ETag"]
    max_age_seconds = 3000
  }
}
