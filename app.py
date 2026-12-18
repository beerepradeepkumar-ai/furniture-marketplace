"""Flask storefront API for the AWS Furniture Marketplace."""
from __future__ import annotations

import json
import os
import uuid
from datetime import datetime, timezone
from decimal import Decimal, InvalidOperation
from functools import lru_cache

import boto3
from boto3.dynamodb.conditions import Key
from botocore.exceptions import ClientError
from flask import Flask, jsonify, render_template, request


def make_app() -> Flask:
    app = Flask(__name__)
    app.config["JSON_SORT_KEYS"] = False
    app.config["MAX_CONTENT_LENGTH"] = 64 * 1024

    @lru_cache(maxsize=1)
    def aws_resources():
        session = boto3.session.Session(region_name=os.getenv("AWS_REGION", "us-east-1"))
        ddb = session.resource("dynamodb", endpoint_url=os.getenv("DYNAMODB_ENDPOINT_URL") or None)
        return {
            "products": ddb.Table(os.getenv("PRODUCTS_TABLE", "furniture-products")),
            "orders": ddb.Table(os.getenv("ORDERS_TABLE", "furniture-orders")),
            "sqs": session.client("sqs", endpoint_url=os.getenv("SQS_ENDPOINT_URL") or None),
        }

    def as_json(item):
        return json.loads(json.dumps(item, default=lambda x: float(x) if isinstance(x, Decimal) else str(x)))

    @app.get("/")
    def home():
        return render_template("index.html")

    @app.get("/health")
    def health():
        return jsonify({"status": "ok"})

    @app.get("/api/products")
    def list_products():
        table = aws_resources()["products"]
        category = request.args.get("category", "").strip()
        search = request.args.get("q", "").strip().lower()
        try:
            limit = min(max(int(request.args.get("limit", 24)), 1), 48)
        except ValueError:
            return jsonify(error="limit must be an integer"), 400
        try:
            if category:
                result = table.query(
                    IndexName="category-created-index",
                    KeyConditionExpression=Key("category").eq(category),
                    Limit=limit,
                    ScanIndexForward=False,
                )
            else:
                result = table.query(
                    IndexName="catalog-index",
                    KeyConditionExpression=Key("catalog").eq("ALL"),
                    Limit=limit,
                    ScanIndexForward=True,
                )
            products = result.get("Items", [])
            if search:
                products = [p for p in products if search in (p.get("name", "") + " " + p.get("category", "")).lower()]
            return jsonify(items=as_json(products), count=len(products))
        except ClientError:
            app.logger.exception("Product catalog query failed")
            return jsonify(error="Catalog is temporarily unavailable"), 503

    @app.get("/api/products/<product_id>")
    def get_product(product_id):
        try:
            result = aws_resources()["products"].get_item(Key={"product_id": product_id}, ConsistentRead=False)
            if "Item" not in result:
                return jsonify(error="Product not found"), 404
            return jsonify(as_json(result["Item"]))
        except ClientError:
            app.logger.exception("Product lookup failed")
            return jsonify(error="Catalog is temporarily unavailable"), 503

    @app.post("/api/orders")
    def create_order():
        body = request.get_json(silent=True) or {}
        email = str(body.get("email", "")).strip().lower()
        items = body.get("items")
        if "@" not in email or len(email) > 254:
            return jsonify(error="A valid email is required"), 400
        if not isinstance(items, list) or not items or len(items) > 20:
            return jsonify(error="Provide between 1 and 20 order items"), 400
        idempotency_key = request.headers.get("Idempotency-Key", "").strip()
        if not idempotency_key:
            return jsonify(error="Idempotency-Key header is required"), 400
        if len(idempotency_key) > 80:
            return jsonify(error="Idempotency-Key is too long"), 400

        products, orders = aws_resources()["products"], aws_resources()["orders"]
        normalized_by_id, total = {}, Decimal("0.00")
        try:
            for row in items:
                product_id = str(row.get("product_id", ""))
                quantity = int(row.get("quantity", 0))
                if quantity < 1 or quantity > 20:
                    raise ValueError
                product = products.get_item(Key={"product_id": product_id}).get("Item")
                if not product:
                    return jsonify(error=f"Product {product_id} was not found"), 404
                price = Decimal(str(product["price"])).quantize(Decimal("0.01"))
                total += price * quantity
                if product_id in normalized_by_id:
                    normalized_by_id[product_id]["quantity"] += quantity
                else:
                    normalized_by_id[product_id] = {"product_id": product_id, "name": product["name"], "quantity": quantity, "unit_price": str(price)}
        except (ValueError, TypeError, InvalidOperation, KeyError):
            return jsonify(error="Each item needs a valid product_id and quantity"), 400

        normalized = list(normalized_by_id.values())
        order_id = idempotency_key
        now = datetime.now(timezone.utc).isoformat()
        order = {"order_id": order_id, "email": email, "items": normalized, "total": str(total), "status": "CONFIRMATION_PENDING", "created_at": now}
        try:
            from boto3.dynamodb.types import TypeSerializer
            serializer = TypeSerializer()
            transact_items = []
            for item in normalized:
                transact_items.append({"Update": {
                    "TableName": products.name,
                    "Key": {"product_id": serializer.serialize(item["product_id"])},
                    "UpdateExpression": "SET stock = stock - :qty",
                    "ConditionExpression": "stock >= :qty",
                    "ExpressionAttributeValues": {":qty": serializer.serialize(item["quantity"])},
                }})
            transact_items.append({"Put": {
                "TableName": orders.name,
                "Item": {k: serializer.serialize(v) for k, v in order.items()},
                "ConditionExpression": "attribute_not_exists(order_id)",
            }})
            boto3.client("dynamodb", region_name=os.getenv("AWS_REGION", "us-east-1"), endpoint_url=os.getenv("DYNAMODB_ENDPOINT_URL") or None).transact_write_items(TransactItems=transact_items)
        except ClientError as exc:
            code = exc.response.get("Error", {}).get("Code")
            if code == "TransactionCanceledException":
                existing = orders.get_item(Key={"order_id": order_id}).get("Item")
                if existing:
                    order = existing
                else:
                    return jsonify(error="Insufficient stock or inventory changed; refresh and retry"), 409
            else:
                app.logger.exception("Order transaction failed")
                return jsonify(error="Order could not be placed"), 503

        queue_url = os.getenv("ORDER_QUEUE_URL")
        if queue_url:
            try:
                aws_resources()["sqs"].send_message(QueueUrl=queue_url, MessageBody=json.dumps({"order_id": order_id}))
            except ClientError:
                app.logger.exception("Order confirmation enqueue failed")
                return jsonify(order_id=order_id, status="CONFIRMATION_PENDING", error="Order was saved, but confirmation could not be queued. Retry to resume delivery."), 503
        return jsonify(order_id=order_id, status=order.get("status", "CONFIRMATION_PENDING"), total=as_json(order.get("total", str(total)))), 202

    @app.get("/api/orders/<order_id>")
    def get_order(order_id):
        try:
            item = aws_resources()["orders"].get_item(Key={"order_id": order_id}).get("Item")
            if not item:
                return jsonify(error="Order not found"), 404
            return jsonify(order_id=item["order_id"], status=item["status"], total=as_json(item["total"]), created_at=item["created_at"])
        except ClientError:
            app.logger.exception("Order lookup failed")
            return jsonify(error="Order status is temporarily unavailable"), 503

    @app.errorhandler(413)
    def too_large(_error):
        return jsonify(error="Request is too large"), 413

    return app


app = make_app()

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.getenv("PORT", "8080")))
