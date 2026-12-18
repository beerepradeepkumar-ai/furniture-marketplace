output "storefront_url" { value = "http://${aws_lb.app.dns_name}" }
output "products_table" { value = aws_dynamodb_table.products.name }
output "orders_table" { value = aws_dynamodb_table.orders.name }
output "confirmation_queue_url" { value = aws_sqs_queue.confirmations.url }
