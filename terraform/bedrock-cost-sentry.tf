# Bedrock cost sentry: two Express Step Functions state machines.
#   - The model router (model-router/) invokes an Anthropic, Meta, Cohere or
#     Mistral model in its native format and formats the result or error.
#   - The rate limiter (bedrock-cost-management/) blocks a request once the
#     model's monthly token limit is reached, otherwise calls the model router.
# Start executions on the rate limiter.

module "bedrock_model_router" {
  source = "./model-router"

  name_prefix = "bedrock-cost-sentry"
}

module "bedrock_cost_sentry" {
  source = "./bedrock-cost-management"

  name_prefix                    = "bedrock-cost-sentry"
  model_router_state_machine_arn = module.bedrock_model_router.state_machine_arn

  # Monthly limit for the model the summarizer uses; other models fall back to
  # the module's DEFAULT limit.
  model_limits = {
    (var.bedrock_model_id) = {
      input  = 400000
      output = 80000
    }
  }
}

output "bedrock_cost_sentry_state_machine_arn" {
  description = "ARN of the cost sentry rate limiter state machine. Start executions here."
  value       = module.bedrock_cost_sentry.rate_limiter_state_machine_arn
}

output "bedrock_model_router_state_machine_arn" {
  description = "ARN of the model router state machine."
  value       = module.bedrock_model_router.state_machine_arn
}

output "bedrock_cost_sentry_limits_table" {
  description = "DynamoDB table holding the monthly token limits."
  value       = module.bedrock_cost_sentry.limits_table_name
}
