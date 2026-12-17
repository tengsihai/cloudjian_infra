output "notes_table_name" {
  description = "笔记列表索引表名（SSM /cloudjian/dynamodb-notes-table）"
  value       = aws_dynamodb_table.notes.name
}

output "dirs_table_name" {
  description = "笔记本元数据表名（SSM /cloudjian/dynamodb-dirs-table）"
  value       = aws_dynamodb_table.dirs.name
}

output "shares_table_name" {
  description = "共享关系表名（SSM /cloudjian/dynamodb-shares-table）"
  value       = aws_dynamodb_table.shares.name
}

output "jobs_table_name" {
  description = "任务与锁表名（SSM /cloudjian/dynamodb-jobs-table）"
  value       = aws_dynamodb_table.jobs.name
}

output "users_table_name" {
  description = "注册表/偏好/团队配置表名（SSM /cloudjian/dynamodb-users-table）"
  value       = aws_dynamodb_table.users.name
}

output "table_arns" {
  description = "全部表 ARN（IAM 授权用；索引 ARN 由调用方拼 /index/*）"
  value = [
    aws_dynamodb_table.notes.arn,
    aws_dynamodb_table.dirs.arn,
    aws_dynamodb_table.shares.arn,
    aws_dynamodb_table.jobs.arn,
    aws_dynamodb_table.users.arn,
  ]
}

output "notes_table_arn" {
  description = "笔记索引表 ARN（维护角色最小权限）"
  value       = aws_dynamodb_table.notes.arn
}

output "shares_table_arn" {
  description = "共享关系表 ARN（维护角色最小权限）"
  value       = aws_dynamodb_table.shares.arn
}

output "jobs_table_arn" {
  description = "任务与锁表 ARN（维护角色最小权限）"
  value       = aws_dynamodb_table.jobs.arn
}

output "users_table_arn" {
  description = "注册表/偏好表 ARN（维护角色最小权限）"
  value       = aws_dynamodb_table.users.arn
}
