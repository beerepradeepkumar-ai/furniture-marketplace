"""Insert the sample catalog into the DynamoDB products table."""
import os
from datetime import datetime, timezone

import boto3

region = os.getenv("AWS_REGION", "us-east-1")
table_name = os.getenv("PRODUCTS_TABLE", "furniture-marketplace-products")
table = boto3.resource("dynamodb", region_name=region).Table(table_name)
now = datetime.now(timezone.utc).isoformat()
products = [
    ("dune-lounge-chair", "Dune Lounge Chair", "Seating", 680, "Solid ash · Natural linen", "https://images.unsplash.com/photo-1567538096630-e0c55bd6374c?auto=format&fit=crop&w=900&q=80", 12),
    ("forma-dining-table", "Forma Dining Table", "Tables", 1240, "Solid oak · Seats six", "https://images.unsplash.com/photo-1617806118233-18e1de247200?auto=format&fit=crop&w=900&q=80", 8),
    ("arc-floor-lamp", "Arc Floor Lamp", "Lighting", 390, "Brushed brass · Linen shade", "https://images.unsplash.com/photo-1507473885765-e6ed057f782c?auto=format&fit=crop&w=900&q=80", 16),
    ("still-sideboard", "Still Sideboard", "Storage", 1560, "White oak · Hand-finished", "https://images.unsplash.com/photo-1595428774223-ef52624120d2?auto=format&fit=crop&w=900&q=80", 5),
    ("morrow-sofa", "Morrow Three-Seater", "Seating", 2180, "Performance weave · Oat", "https://images.unsplash.com/photo-1555041469-a586c61ea9bc?auto=format&fit=crop&w=900&q=80", 7),
    ("little-oak-stool", "Little Oak Stool", "Tables", 245, "Solid oak · Everyday classic", "https://images.unsplash.com/photo-1503602642458-232111445657?auto=format&fit=crop&w=900&q=80", 20),
    ("reed-pendant", "Reed Pendant", "Lighting", 320, "Handwoven rattan · Warm glow", "https://images.unsplash.com/photo-1543198126-a8ad8e47fb22?auto=format&fit=crop&w=900&q=80", 13),
    ("open-shelf", "Open Shelf", "Storage", 840, "Oak veneer · Three shelves", "https://images.unsplash.com/photo-1594620302200-9a762244a156?auto=format&fit=crop&w=900&q=80", 9),
]
with table.batch_writer(overwrite_by_pkeys=["product_id"]) as batch:
    for product_id, name, category, price, description, image, stock in products:
        batch.put_item(Item={"product_id": product_id, "name": name, "category": category, "price": price, "description": description, "image": image, "stock": stock, "catalog": "ALL", "catalog_sort": f"{category}#{name}#{product_id}", "created_at": now})
print(f"Loaded {len(products)} products into {table_name}")
