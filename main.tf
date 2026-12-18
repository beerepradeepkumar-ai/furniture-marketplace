locals { name = var.project_name
tags = { Project = var.project_name, ManagedBy = "Terraform" } }

resource "aws_dynamodb_table" "products" {
  name = "${local.name}-products"
billing_mode = "PAY_PER_REQUEST"
hash_key = "product_id"
  attribute { name = "product_id"
type = "S" }
  attribute { name = "catalog"
type = "S" }
  attribute { name = "catalog_sort"
type = "S" }
  attribute { name = "category"
type = "S" }
  attribute { name = "created_at"
type = "S" }
  global_secondary_index { name = "catalog-index"
hash_key = "catalog"
range_key = "catalog_sort"
projection_type = "ALL" }
  global_secondary_index { name = "category-created-index"
hash_key = "category"
range_key = "created_at"
projection_type = "ALL" }
  point_in_time_recovery { enabled = true }
  server_side_encryption { enabled = true }
  tags = local.tags
}
resource "aws_dynamodb_table" "orders" {
  name = "${local.name}-orders"
billing_mode = "PAY_PER_REQUEST"
hash_key = "order_id"
  attribute { name = "order_id"
type = "S" }
  point_in_time_recovery { enabled = true }
  server_side_encryption { enabled = true }
  tags = local.tags
}
resource "aws_sqs_queue" "dead_letter" {
  name = "${local.name}-confirmations-dlq"
message_retention_seconds = 1209600
sqs_managed_sse_enabled = true
tags = local.tags
}
resource "aws_sqs_queue" "confirmations" {
  name = "${local.name}-confirmations"
visibility_timeout_seconds = 120
receive_wait_time_seconds = 20
sqs_managed_sse_enabled = true
tags = local.tags
  redrive_policy = jsonencode({ deadLetterTargetArn = aws_sqs_queue.dead_letter.arn, maxReceiveCount = 5 })
}

resource "aws_cloudwatch_log_group" "app" { name = "/ecs/${local.name}/app"
retention_in_days = 30
tags = local.tags }
resource "aws_cloudwatch_log_group" "worker" { name = "/ecs/${local.name}/worker"
retention_in_days = 30
tags = local.tags }
resource "aws_ecs_cluster" "main" { name = local.name
setting { name = "containerInsights"
value = "enabled" }
tags = local.tags }
resource "aws_iam_role" "execution" {
  name = "${local.name}-execution"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Principal = { Service = "ecs-tasks.amazonaws.com" }, Action = "sts:AssumeRole" }] })
  tags = local.tags
}
resource "aws_iam_role_policy_attachment" "execution" { role = aws_iam_role.execution.name
policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy" }
resource "aws_iam_role" "app_task" {
  name = "${local.name}-app-task"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Principal = { Service = "ecs-tasks.amazonaws.com" }, Action = "sts:AssumeRole" }] })
  tags = local.tags
}
resource "aws_iam_role_policy" "app_access" {
  name = "${local.name}-app-access"
role = aws_iam_role.app_task.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["dynamodb:GetItem", "dynamodb:Query"], Resource = [aws_dynamodb_table.products.arn, "${aws_dynamodb_table.products.arn}/index/*", aws_dynamodb_table.orders.arn] },
    { Effect = "Allow", Action = ["dynamodb:TransactWriteItems"], Resource = [aws_dynamodb_table.products.arn, aws_dynamodb_table.orders.arn] },
    { Effect = "Allow", Action = ["dynamodb:UpdateItem"], Resource = [aws_dynamodb_table.products.arn] },
    { Effect = "Allow", Action = ["sqs:SendMessage"], Resource = [aws_sqs_queue.confirmations.arn] }
  ] })
}
resource "aws_iam_role" "worker_task" {
  name = "${local.name}-worker-task"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Principal = { Service = "ecs-tasks.amazonaws.com" }, Action = "sts:AssumeRole" }] })
  tags = local.tags
}
resource "aws_iam_role_policy" "worker_access" {
  name = "${local.name}-worker-access"
role = aws_iam_role.worker_task.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["dynamodb:GetItem", "dynamodb:UpdateItem"], Resource = [aws_dynamodb_table.orders.arn] },
    { Effect = "Allow", Action = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility"], Resource = [aws_sqs_queue.confirmations.arn] },
    { Effect = "Allow", Action = ["ses:SendEmail"], Resource = ["arn:aws:ses:${var.aws_region}:*:identity/${var.confirmation_from_email}"] }
  ] })
}

resource "aws_security_group" "alb" {
  name = "${local.name}-alb"
description = "Public HTTP ingress to the marketplace"
vpc_id = var.vpc_id
tags = local.tags
  ingress { from_port = 80
to_port = 80
protocol = "tcp"
cidr_blocks = ["0.0.0.0/0"] }
  egress { from_port = 0
to_port = 0
protocol = "-1"
cidr_blocks = ["0.0.0.0/0"] }
}
resource "aws_security_group" "tasks" {
  name = "${local.name}-tasks"
description = "Only ALB can reach Flask tasks"
vpc_id = var.vpc_id
tags = local.tags
  ingress { from_port = 8080
to_port = 8080
protocol = "tcp"
security_groups = [aws_security_group.alb.id] }
  egress { from_port = 0
to_port = 0
protocol = "-1"
cidr_blocks = ["0.0.0.0/0"] }
}
resource "aws_lb" "app" { name = substr("${local.name}-alb", 0, 32)
load_balancer_type = "application"
internal = false
subnets = var.public_subnet_ids
security_groups = [aws_security_group.alb.id]
tags = local.tags }
resource "aws_lb_target_group" "app" { name = substr("${local.name}-tg", 0, 32)
port = 8080
protocol = "HTTP"
vpc_id = var.vpc_id
target_type = "ip"
health_check { path = "/health"
healthy_threshold = 2
unhealthy_threshold = 3
interval = 30 }
tags = local.tags }
resource "aws_lb_listener" "http" { load_balancer_arn = aws_lb.app.arn
port = 80
protocol = "HTTP"
default_action { type = "forward"
target_group_arn = aws_lb_target_group.app.arn } }

resource "aws_ecs_task_definition" "app" {
  family = "${local.name}-app"
requires_compatibilities = ["FARGATE"]
network_mode = "awsvpc"
cpu = "512"
memory = "1024"
  execution_role_arn = aws_iam_role.execution.arn
task_role_arn = aws_iam_role.app_task.arn
  container_definitions = jsonencode([{ name = "web", image = var.container_image, essential = true, portMappings = [{ containerPort = 8080, protocol = "tcp" }], environment = [
    { name = "AWS_REGION", value = var.aws_region }, { name = "PRODUCTS_TABLE", value = aws_dynamodb_table.products.name }, { name = "ORDERS_TABLE", value = aws_dynamodb_table.orders.name }, { name = "ORDER_QUEUE_URL", value = aws_sqs_queue.confirmations.url }
  ], logConfiguration = { logDriver = "awslogs", options = { "awslogs-group" = aws_cloudwatch_log_group.app.name, "awslogs-region" = var.aws_region, "awslogs-stream-prefix" = "web" } }] )
  tags = local.tags
}
resource "aws_ecs_service" "app" {
  name = "${local.name}-web"
cluster = aws_ecs_cluster.main.id
task_definition = aws_ecs_task_definition.app.arn
desired_count = var.app_min_tasks
launch_type = "FARGATE"
enable_execute_command = true
  deployment_circuit_breaker { enable = true
rollback = true }
  network_configuration { subnets = var.private_subnet_ids
security_groups = [aws_security_group.tasks.id]
assign_public_ip = false }
  load_balancer { target_group_arn = aws_lb_target_group.app.arn
container_name = "web"
container_port = 8080 }
  depends_on = [aws_lb_listener.http, aws_iam_role_policy_attachment.execution]
  tags = local.tags
}
resource "aws_appautoscaling_target" "app" { max_capacity = var.app_max_tasks
min_capacity = var.app_min_tasks
resource_id = "service/${aws_ecs_cluster.main.name}/${aws_ecs_service.app.name}"
scalable_dimension = "ecs:service:DesiredCount"
service_namespace = "ecs" }
resource "aws_appautoscaling_policy" "app_cpu" {
  name = "${local.name}-app-cpu"
policy_type = "TargetTrackingScaling"
resource_id = aws_appautoscaling_target.app.resource_id
scalable_dimension = aws_appautoscaling_target.app.scalable_dimension
service_namespace = aws_appautoscaling_target.app.service_namespace
  target_tracking_scaling_policy_configuration { target_value = 60
predefined_metric_specification { predefined_metric_type = "ECSServiceAverageCPUUtilization" }
scale_in_cooldown = 180
scale_out_cooldown = 60 }
}

resource "aws_ecs_task_definition" "worker" {
  family = "${local.name}-worker"
requires_compatibilities = ["FARGATE"]
network_mode = "awsvpc"
cpu = "256"
memory = "512"
  execution_role_arn = aws_iam_role.execution.arn
task_role_arn = aws_iam_role.worker_task.arn
  container_definitions = jsonencode([{ name = "worker", image = var.container_image, command = ["python", "worker.py"], essential = true, environment = [
    { name = "AWS_REGION", value = var.aws_region }, { name = "ORDERS_TABLE", value = aws_dynamodb_table.orders.name }, { name = "ORDER_QUEUE_URL", value = aws_sqs_queue.confirmations.url }, { name = "CONFIRMATION_FROM_EMAIL", value = var.confirmation_from_email }
  ], logConfiguration = { logDriver = "awslogs", options = { "awslogs-group" = aws_cloudwatch_log_group.worker.name, "awslogs-region" = var.aws_region, "awslogs-stream-prefix" = "worker" } }] )
  tags = local.tags
}
resource "aws_ecs_service" "worker" {
  name = "${local.name}-worker"
cluster = aws_ecs_cluster.main.id
task_definition = aws_ecs_task_definition.worker.arn
desired_count = var.worker_min_tasks
launch_type = "FARGATE"
enable_execute_command = true
  network_configuration { subnets = var.private_subnet_ids
security_groups = [aws_security_group.tasks.id]
assign_public_ip = false }
  depends_on = [aws_iam_role_policy_attachment.execution]
  tags = local.tags
}
resource "aws_appautoscaling_target" "worker" { max_capacity = var.worker_max_tasks
min_capacity = var.worker_min_tasks
resource_id = "service/${aws_ecs_cluster.main.name}/${aws_ecs_service.worker.name}"
scalable_dimension = "ecs:service:DesiredCount"
service_namespace = "ecs" }
resource "aws_appautoscaling_policy" "worker_cpu" {
  name = "${local.name}-worker-cpu"
policy_type = "TargetTrackingScaling"
resource_id = aws_appautoscaling_target.worker.resource_id
scalable_dimension = aws_appautoscaling_target.worker.scalable_dimension
service_namespace = aws_appautoscaling_target.worker.service_namespace
  target_tracking_scaling_policy_configuration { target_value = 60
predefined_metric_specification { predefined_metric_type = "ECSServiceAverageCPUUtilization" }
scale_in_cooldown = 180
scale_out_cooldown = 60 }
}
resource "aws_appautoscaling_policy" "worker_queue_scale_out" {
  name = "${local.name}-worker-queue-out"
  policy_type = "StepScaling"
  resource_id = aws_appautoscaling_target.worker.resource_id
  scalable_dimension = aws_appautoscaling_target.worker.scalable_dimension
  service_namespace = aws_appautoscaling_target.worker.service_namespace
  adjustment_type = "ChangeInCapacity"
  cooldown = 60
  step_adjustment { metric_interval_lower_bound = 0
scaling_adjustment = 2 }
}
resource "aws_appautoscaling_policy" "worker_queue_scale_in" {
  name = "${local.name}-worker-queue-in"
  policy_type = "StepScaling"
  resource_id = aws_appautoscaling_target.worker.resource_id
  scalable_dimension = aws_appautoscaling_target.worker.scalable_dimension
  service_namespace = aws_appautoscaling_target.worker.service_namespace
  adjustment_type = "ChangeInCapacity"
  cooldown = 180
  step_adjustment { metric_interval_upper_bound = 0
scaling_adjustment = -1 }
}
resource "aws_cloudwatch_metric_alarm" "queue_backlog_high" {
  alarm_name = "${local.name}-confirmation-backlog-high"
  namespace = "AWS/SQS"
  metric_name = "ApproximateNumberOfMessagesVisible"
  dimensions = { QueueName = aws_sqs_queue.confirmations.name }
  statistic = "Average"
  period = 60
  evaluation_periods = 2
  threshold = 10
  comparison_operator = "GreaterThanOrEqualToThreshold"
  alarm_actions = [aws_appautoscaling_policy.worker_queue_scale_out.arn]
  tags = local.tags
}
resource "aws_cloudwatch_metric_alarm" "queue_backlog_low" {
  alarm_name = "${local.name}-confirmation-backlog-low"
  namespace = "AWS/SQS"
  metric_name = "ApproximateNumberOfMessagesVisible"
  dimensions = { QueueName = aws_sqs_queue.confirmations.name }
  statistic = "Average"
  period = 60
  evaluation_periods = 5
  threshold = 1
  comparison_operator = "LessThanThreshold"
  alarm_actions = [aws_appautoscaling_policy.worker_queue_scale_in.arn]
  tags = local.tags
}
