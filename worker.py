"""SQS consumer that sends purchase confirmations through Amazon SNS."""
import json
import logging
import os
import time

import boto3
from botocore.exceptions import ClientError

logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO"))
log = logging.getLogger("order-confirmation-worker")
region = os.getenv("AWS_REGION", "us-east-1")
session = boto3.session.Session(region_name=region)
ddb = session.resource("dynamodb", endpoint_url=os.getenv("DYNAMODB_ENDPOINT_URL") or None)
orders = ddb.Table(os.getenv("ORDERS_TABLE", "furniture-orders"))
sqs = session.client("sqs", endpoint_url=os.getenv("SQS_ENDPOINT_URL") or None)
ses = session.client("ses")


def handle(message):
    payload = json.loads(message["Body"])
    order_id = payload["order_id"]
    order = orders.get_item(Key={"order_id": order_id}).get("Item")
    if not order:
        log.warning("Skipping message for missing order %s", order_id)
        return
    if order.get("status") == "CONFIRMED":
        return
    ses.send_email(
        Source=os.environ["CONFIRMATION_FROM_EMAIL"],
        Destination={"ToAddresses": [order["email"]]},
        Message={
            "Subject": {"Data": "Your Oak & Loom order is confirmed", "Charset": "UTF-8"},
            "Body": {"Text": {"Data": f"Thanks for your order {order_id}. Your total is ${order['total']}. We will send updates when your order moves forward.", "Charset": "UTF-8"}},
        },
    )
    orders.update_item(
        Key={"order_id": order_id},
        UpdateExpression="SET #s = :s, confirmation_sent_at = :t",
        ExpressionAttributeNames={"#s": "status"},
        ExpressionAttributeValues={":s": "CONFIRMED", ":t": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())},
    )


def main():
    queue_url = os.environ["ORDER_QUEUE_URL"]
    while True:
        result = sqs.receive_message(QueueUrl=queue_url, MaxNumberOfMessages=10, WaitTimeSeconds=20, VisibilityTimeout=60)
        for message in result.get("Messages", []):
            try:
                handle(message)
                sqs.delete_message(QueueUrl=queue_url, ReceiptHandle=message["ReceiptHandle"])
            except (ClientError, ValueError, KeyError):
                log.exception("Confirmation processing failed; SQS will retry")


if __name__ == "__main__":
    main()
