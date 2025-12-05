locals {
  name_prefix = "${var.project_name}"
}

##############################
# S3 buckets
##############################
resource "aws_s3_bucket" "images_bucket" {
  bucket = "${local.name_prefix}-images-${random_id.bucket_suffix.hex}"
  acl    = "private"

  versioning {
    enabled = false
  }

  server_side_encryption_configuration {
    rule {
      apply_server_side_encryption_by_default {
        sse_algorithm = "AES256"
      }
    }
  }
}

resource "random_id" "bucket_suffix" {
  byte_length = 4
}

resource "aws_s3_bucket" "web_bucket" {
  bucket = "${local.name_prefix}-web-${random_id.bucket_suffix.hex}"

  # acl = "public-read"   <-- eliminar esta línea
  website {
    index_document = "index.html"
    error_document = "index.html"
  }

  force_destroy = true
}


##############################
# DynamoDB
##############################
resource "aws_dynamodb_table" "occupancy" {
  name           = "${local.name_prefix}_occupancy"
  billing_mode   = "PAY_PER_REQUEST"
  hash_key       = "parking_id"
  range_key      = "ts"

  attribute {
    name = "parking_id"
    type = "S"
  }

  attribute {
    name = "ts"
    type = "N"
  }

  tags = {
    Project = var.project_name
  }
}

##############################
# IAM role for Lambda
##############################
data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lambda_role" {
  name               = "${local.name_prefix}_lambda_role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

# Inline policy with minimal permissions (S3 read, Rekognition detect, DynamoDB put/query, logs)
resource "aws_iam_role_policy" "lambda_policy" {
  name = "${local.name_prefix}_lambda_policy"
  role = aws_iam_role.lambda_role.id

  policy = file("${path.module}/lambda_policy.json")
}

##############################
# Lambda function
##############################
resource "aws_lambda_function" "processor" {
  filename         = var.lambda_zip_path
  function_name    = "${local.name_prefix}_processor"
  handler          = "lambda_function.handler"
  runtime          = "python3.9"
  role             = aws_iam_role.lambda_role.arn
  memory_size      = 512
  timeout          = 30

  environment {
    variables = {
      IMAGES_BUCKET   = aws_s3_bucket.images_bucket.bucket
      DDB_TABLE       = aws_dynamodb_table.occupancy.name
      TOTAL_SPACES    = tostring(var.total_spaces)
      PARKING_ID      = "main"
    }
  }
}

##############################
# Lambda permission for S3 to invoke
##############################
resource "aws_lambda_permission" "allow_s3" {
  statement_id  = "AllowS3Invoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.processor.function_name
  principal     = "s3.amazonaws.com"
  source_arn    = aws_s3_bucket.images_bucket.arn
}

##############################
# S3 bucket notification -> Lambda
##############################
resource "aws_s3_bucket_notification" "images_to_lambda" {
  bucket = aws_s3_bucket.images_bucket.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.processor.arn
    events              = ["s3:ObjectCreated:*"]
    filter_prefix       = ""
    filter_suffix       = "" 
  }

  depends_on = [aws_lambda_permission.allow_s3]
}

##############################
# API Gateway (REST) -> Lambda (proxy)
##############################
resource "aws_api_gateway_rest_api" "api" {
  name        = "${local.name_prefix}_api"
  description = "API for SmartParking occupancy"
}

resource "aws_api_gateway_resource" "occupancy" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  parent_id   = aws_api_gateway_rest_api.api.root_resource_id
  path_part   = "occupancy"
}

resource "aws_api_gateway_method" "get_occupancy" {
  rest_api_id   = aws_api_gateway_rest_api.api.id
  resource_id   = aws_api_gateway_resource.occupancy.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "lambda_proxy" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  resource_id = aws_api_gateway_resource.occupancy.id
  http_method = aws_api_gateway_method.get_occupancy.http_method

  integration_http_method = "POST"
  type                    = "AWS_PROXY"
  uri                     = "arn:aws:apigateway:${var.region}:lambda:path/2015-03-31/functions/${aws_lambda_function.processor.arn}/invocations"
}

resource "aws_lambda_permission" "allow_apigw" {
  statement_id  = "AllowAPIGWInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.processor.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.api.execution_arn}/*/*"
}

resource "aws_api_gateway_deployment" "deployment" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  stage_name  = "prod"

  depends_on = [aws_api_gateway_integration.lambda_proxy]
}

##############################
# CloudFront distribution for web bucket
##############################
resource "aws_cloudfront_origin_access_identity" "oai" {
  comment = "OAI for ${aws_s3_bucket.web_bucket.bucket}"
}

resource "aws_cloudfront_distribution" "cdn" {
  origin {
    domain_name = aws_s3_bucket.web_bucket.website_endpoint
    origin_id   = "S3-${aws_s3_bucket.web_bucket.bucket}"
    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  enabled             = true
  is_ipv6_enabled     = true
  default_root_object = "index.html"

  default_cache_behavior {
    allowed_methods  = ["GET", "HEAD"]
    cached_methods   = ["GET", "HEAD"]
    target_origin_id = "S3-${aws_s3_bucket.web_bucket.bucket}"
    viewer_protocol_policy = "redirect-to-https"
    forwarded_values {
      query_string = false
      cookies {
        forward = "none"
      }
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

##############################
# Outputs
##############################
output "images_bucket_name" {
  value = aws_s3_bucket.images_bucket.bucket
}

output "web_bucket_name" {
  value = aws_s3_bucket.web_bucket.bucket
}

output "api_url" {
  value = "${aws_api_gateway_deployment.deployment.invoke_url}"
}

output "lambda_name" {
  value = aws_lambda_function.processor.function_name
}
