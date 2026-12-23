# OAC、CloudFront 分发与路径白名单 Function
# 桶策略在 storage 模块，依赖本模块输出的 distribution_arn。

# ————————————————————————————— OAC —————————————————————————————

resource "aws_cloudfront_origin_access_control" "data" {
  name                              = "${var.project}-data-oac"
  description                       = "S3 data bucket via OAC; no public origin access"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# ————————————————————————————— Function（viewer-request 白名单） —————————————————————————————
# 白名单（第 2 项控制）：放行 /web/* 与 /users/{uuid}/assets/public/*；
# 其余 /users/*、index.parquet、.dir_meta.json、assets/private/* → 403 终态；
# 无扩展名 → rewrite /web/index.html（含 /p/{token}）；
# /web/* 交源站（缺失如实 404，不得改写成 HTML）。

resource "aws_cloudfront_function" "path_whitelist" {
  name    = "${var.project}-path-whitelist"
  runtime = "cloudfront-js-2.0"
  comment = "Path whitelist + SPA rewrite; private paths terminal 403"
  publish = true
  code    = <<-EOT
function handler(event) {
  var request = event.request;
  var uri = request.uri;

  function forbid() {
    return {
      statusCode: 403,
      statusDescription: "Forbidden",
      headers: { "content-type": { value: "text/plain" } }
    };
  }

  // —— 2a：敏感文件名一票 403（任意路径命中即拒） ——
  if (
    uri.indexOf("index.parquet") !== -1 ||
    uri.indexOf(".dir_meta.json") !== -1 ||
    uri.indexOf("/assets/private/") !== -1
  ) {
    return forbid();
  }

  // —— 2b：/users/* 仅放行 assets/public 前缀 ——
  if (uri.indexOf("/users/") === 0) {
    // /users/{uuid}/assets/public/...
    var m = uri.match(/^\/users\/[^\/]+\/assets\/public(\/|$)/);
    if (!m) {
      return forbid();
    }
    return request; // 公开图交源站；缺失 404 如实返回
  }

  // —— /web/* 全放行（含缺失文件 → 源站 404，不 rewrite） ——
  if (uri.indexOf("/web/") === 0) {
    return request;
  }

  // —— 无扩展名（/、/login、/notes、/p/{token}…）→ SPA index ——
  var last = uri.substring(uri.lastIndexOf("/") + 1);
  if (last.indexOf(".") === -1) {
    request.uri = "/web/index.html";
    return request;
  }

  // —— 其余带扩展名路径：不在白名单 → 403 终态（无入口，非“堵”） ——
  return forbid();
}
EOT
}

# ————————————————————————————— 分发 —————————————————————————————

resource "aws_cloudfront_distribution" "cdn" {
  enabled             = true
  is_ipv6_enabled     = true
  comment             = "${var.project} web + public assets"
  default_root_object = "index.html"
  price_class         = "PriceClass_All" # 使用全部边缘站点，优先最佳访问性能

  origin {
    origin_id                = "s3-data"
    origin_access_control_id = aws_cloudfront_origin_access_control.data.id
    domain_name              = var.data_bucket_regional_domain_name
  }

  # 默认 Behavior：* → S3（必须存在，绕不过）
  default_cache_behavior {
    allowed_methods  = ["GET", "HEAD", "OPTIONS"]
    cached_methods   = ["GET", "HEAD"]
    target_origin_id = "s3-data"

    # CDN 静态资源用托管优化缓存；公开图单独 ordered 行为（见下）
    cache_policy_id = data.aws_cloudfront_cache_policy.caching_optimized.id

    # 安全响应头（HSTS / nosniff / SAMEORIGIN / referrer / XSS）
    response_headers_policy_id = aws_cloudfront_response_headers_policy.security.id

    viewer_protocol_policy = "redirect-to-https"
    compress               = true

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.path_whitelist.arn
    }
  }

  # 公开图：Origin 进入缓存键（常见坑：首个无 Origin 响应
  # 会把“无 ACAO”缓存住 → canvas 缩略图间歇失败）
  ordered_cache_behavior {
    path_pattern     = "/users/*/assets/public/*"
    allowed_methods  = ["GET", "HEAD", "OPTIONS"]
    cached_methods   = ["GET", "HEAD"]
    target_origin_id = "s3-data"

    cache_policy_id = aws_cloudfront_cache_policy.origin_header.id

    # 公开图同样注入安全响应头（CORS 头由源站响应 / 缓存键里的 Origin 决定，不受影响）
    response_headers_policy_id = aws_cloudfront_response_headers_policy.security.id

    viewer_protocol_policy = "redirect-to-https"
    compress               = true

    # 白名单必须在每条 behavior 上都挂：否则 /users/*/assets/public/index.parquet
    # 会绕过敏感名判定直接命中源站
    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.path_whitelist.arn
    }
  }

  # SPA 用函数 rewrite，不用自定义错误页（403/404→200 与函数 403 互斥）

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
    # CloudFront 默认证书（*.cloudfront.net）只接受 TLSv1；
    # 接入自有域名 + ACM 证书后才可提到 TLSv1.2_2021
    minimum_protocol_version = "TLSv1"
  }

  # 不配标准访问日志（logging_config）：落 S3 只增存储/请求成本，
  # CDN 观测走 CloudWatch 指标（5xx 告警）与网关访问日志即可。

  tags = {
    Component = "cdn"
  }
}

# ————————————————————————————— 安全响应头 —————————————————————————————
# 两条 behavior 共用同一安全头策略；不配 CSP：前端 index.html 有内联主题脚本，
# 笔记正文允许嵌入 iframe / 外部媒体，严格 CSP 会误伤，留待后续按资源清单收紧。

resource "aws_cloudfront_response_headers_policy" "security" {
  name    = "${var.project}-security-headers"
  comment = "Security response headers for web app and public assets"

  security_headers_config {
    content_type_options {
      override = true
    }

    frame_options {
      frame_option = "SAMEORIGIN"
      override     = true
    }

    referrer_policy {
      referrer_policy = "strict-origin-when-cross-origin"
      override        = true
    }

    strict_transport_security {
      access_control_max_age_sec = 31536000
      include_subdomains         = true
      preload                    = false
      override                   = true
    }

    xss_protection {
      mode_block = true
      protection = true
      override   = true
    }
  }
}

# 托管缓存策略：CachingOptimized（/web 等静态资源）
data "aws_cloudfront_cache_policy" "caching_optimized" {
  name = "Managed-CachingOptimized"
}

# 自定义：缓存键含 Origin 头（公开图 CORS 正确性优先于命中率）
resource "aws_cloudfront_cache_policy" "origin_header" {
  name        = "${var.project}-public-with-origin"
  comment     = "Cache key includes Origin so ACAO-cached responses cannot poison canvas"
  default_ttl = 86400
  max_ttl     = 31536000
  min_ttl     = 0

  parameters_in_cache_key_and_forwarded_to_origin {
    enable_accept_encoding_brotli = true
    enable_accept_encoding_gzip   = true

    headers_config {
      header_behavior = "whitelist"
      headers {
        items = ["Origin"]
      }
    }

    cookies_config {
      cookie_behavior = "none"
    }

    query_strings_config {
      query_string_behavior = "none"
    }
  }
}
