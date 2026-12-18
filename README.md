# Oak & Loom Furniture Marketplace

A responsive Flask storefront with autoscaling ECS Fargate services. Product browsing uses DynamoDB query indexes; inventory and order creation use an atomic DynamoDB transaction; an SQS queue decouples checkout from email delivery through Amazon SES.

## Included

- `app.py`: Flask storefront and JSON API for catalog, stock-safe order creation, and order status.
- `worker.py`: long-polling SQS consumer that sends customer confirmations through SES.
- `infra/`: Terraform for DynamoDB, SQS dead-letter queue, SES permissions, ECS Fargate, Application Load Balancer, and CPU-based service autoscaling.
- `scripts/bootstrap_catalog.py`: loads sample catalog data.
- `templates/` and `static/`: responsive Oak & Loom storefront.

## Architecture

```text
Browser → Application Load Balancer → Flask on ECS Fargate (autoscaled)
                                  ↘ DynamoDB products + orders (on-demand, encrypted, PITR)
Order transaction → SQS confirmation queue → Fargate worker → Amazon SES → buyer email
                                      ↘ dead-letter queue after repeated failures
```

The order API requires an `Idempotency-Key`. DynamoDB `TransactWriteItems` decrements available stock and creates the order together, so inventory cannot be oversold when concurrent orders race. Confirmation delivery runs separately; the API returns `202 Accepted` while delivery is pending. SQS retries failed sends and moves repeatedly failing messages to a dead-letter queue. The catalog fallback in the browser lets the visual storefront load before sample products have been inserted; checkout requires AWS-backed product records.

## Run locally

Requires Python 3.11+ and AWS credentials with access to the configured tables and queue.

```powershell
cd furniture-marketplace
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
$env:AWS_REGION = "us-east-1"
$env:PRODUCTS_TABLE = "furniture-marketplace-products"
$env:ORDERS_TABLE = "furniture-marketplace-orders"
$env:ORDER_QUEUE_URL = "<SQS queue URL>"
python app.py
```

Visit `http://localhost:8080`. For local AWS service emulation, set `DYNAMODB_ENDPOINT_URL` and `SQS_ENDPOINT_URL` to your local endpoints and create tables/queues with the same keys and index names as Terraform.

## Deploy to AWS

1. Create or select a VPC with at least two public subnets and two private subnets. Private task subnets need NAT egress or VPC endpoints for ECR, CloudWatch Logs, DynamoDB, SQS, and SES.
2. Create an ECR repository named `furniture-marketplace`, build and push the app image from this directory. The same image runs the web app and the confirmation worker.
3. Verify a sender identity (email address or domain) in Amazon SES in the deployment region. SES sandbox accounts can send only to verified recipients; request production access before general customer delivery.
4. Copy `infra/terraform.tfvars.example` to `infra/terraform.tfvars`, set your VPC, subnet IDs, AWS region, and pushed image URI.
5. Deploy infrastructure:

   ```powershell
   cd infra
   terraform init
   terraform plan
   terraform apply
   ```

6. Load sample products after DynamoDB table creation:

   ```powershell
   cd ..
   $env:PRODUCTS_TABLE = "furniture-marketplace-products"
   python scripts/bootstrap_catalog.py
   ```

7. Add an ACM certificate and HTTPS listener before production launch. The included listener is HTTP to keep the infrastructure example straightforward; terminate TLS at an HTTPS ALB or an existing CDN/WAF layer. Configure a custom domain and restrict operational access as appropriate.

Terraform creates the core data, queue, worker, and web resources. It expects an existing VPC and subnets and an already-pushed ECR image. It does not create payment processing, customer identity, shipping/tax calculation, or a mail-domain identity; those are separate integrations.

## API

- `GET /health` — container health check.
- `GET /api/products?category=Seating&limit=24` — indexed catalog query.
- `GET /api/products/<product_id>` — product lookup.
- `POST /api/orders` — JSON body `{ "email": "buyer@example.com", "items": [{"product_id":"dune-lounge-chair","quantity":1}] }` and required `Idempotency-Key` header.
- `GET /api/orders/<order_id>` — order state (`CONFIRMATION_PENDING` or `CONFIRMED`).

## Configuration

See `.env.example`. The app uses task-role credentials automatically in ECS; do not place AWS access keys in the image or source tree. DynamoDB tables use on-demand billing, encryption at rest, and point-in-time recovery. Configure alarms and budgets for your account before exposing a public service.
