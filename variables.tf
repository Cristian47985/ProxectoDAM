variable "region" {
  type    = string
  default = "eu-west-1"
}

variable "project_name" {
  type    = string
  default = "smartparking"
}

variable "lambda_zip_path" {
  type    = string
  default = "./deploy/lambda.zip"
}

variable "total_spaces" {
  type    = number
  default = 50 
}
