variable "name_prefix" {
  description = "Prefix for resource names."
  type        = string
  default     = "bedrock-cost-management"
}

variable "model_router_state_machine_arn" {
  description = "No longer used. The rate limiter now returns a verdict instead of calling the model router. Kept optional so existing callers that still pass it keep working."
  type        = string
  default     = null
}

variable "default_limit" {
  description = "Monthly token limit used when a model has no limit of its own. Stored under modelId DEFAULT."
  type = object({
    input  = number
    output = number
  })
  default = {
    input  = 50
    output = 30
  }
}

variable "model_limits" {
  description = "Monthly token limits per Bedrock model id."
  type = map(object({
    input  = number
    output = number
  }))
  default = {
    "anthropic.claude-3-sonnet-20240229-v1:0" = {
      input  = 100
      output = 300
    }
  }
}
