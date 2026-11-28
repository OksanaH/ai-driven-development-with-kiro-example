output "rate_limiter_state_machine_arn" {
  description = "ARN of the rate limiter Express state machine."
  value       = aws_sfn_state_machine.rate_limiter.arn
}

output "limits_table_name" {
  description = "DynamoDB table holding the monthly token limits."
  value       = aws_dynamodb_table.limits.name
}

output "month_window_function_name" {
  description = "Lambda that returns the current month's time range."
  value       = aws_lambda_function.month_window.function_name
}
