#default limits
#limits for each model per month
/*
example:
{
    "modelId": "anthropic.claude-3-sonnet-20240229-v1:0",
    "limit": {
        "input": 100,
        "output": 300
    }
}

default value, without model id:
{    
    "limit": {
        "input": 50,
        "output": 30
    }
}
*/
# modelId is the partition key, so every item needs one. The default limit is
# stored under the reserved modelId "DEFAULT".

resource "aws_dynamodb_table" "limits" {
  name         = "${var.name_prefix}-limits"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "modelId"

  attribute {
    name = "modelId"
    type = "S"
  }
}

locals {
  limit_items = merge({ DEFAULT = var.default_limit }, var.model_limits)
}

# Seeds the limits from variables. Terraform overwrites manual edits to these
# items on the next apply, so change limits through the variables.
resource "aws_dynamodb_table_item" "limits" {
  for_each = local.limit_items

  table_name = aws_dynamodb_table.limits.name
  hash_key   = aws_dynamodb_table.limits.hash_key

  item = jsonencode({
    modelId = { S = each.key }
    limit = {
      M = {
        input  = { N = tostring(each.value.input) }
        output = { N = tostring(each.value.output) }
      }
    }
  })
}
