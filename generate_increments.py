"""
Generate three days of incremental source files for Meridian Retail Co. (1 to 3 January 2026).

Each day lands in its own folder, the way a source system would drop a daily extract:

    data/incoming/2026-01-01/orders.csv        new orders, plus status changes to older orders
    data/incoming/2026-01-01/order_lines.csv   lines for the new orders
    data/incoming/2026-01-01/customers.csv     new customers and customers whose details changed
    data/incoming/2026-01-02/products.csv      products whose price or category changed

The changes are chosen so the article can follow them through every layer:
  - customer C00042 moves city twice (York, then Bristol, then Brighton), so dim_customer gets 3 versions
  - a handful of other customers move or change segment
  - three products get a new list price, one moves to a new subcategory
  - a few 2025 orders turn from Completed into Returned (late-arriving updates that MERGE must handle)

Standard library only. Run after generate_data.py:  python3 generate_increments.py
"""
import csv
import os
import random
from datetime import date, timedelta

random.seed(2026)
HERE = os.path.dirname(os.path.abspath(__file__))
RAW = os.path.join(HERE, "data", "raw")
OUT = os.path.join(HERE, "data", "incoming")


def read(name):
    with open(os.path.join(RAW, name), newline="") as f:
        return list(csv.DictReader(f))


def write(day, name, rows):
    folder = os.path.join(OUT, day.isoformat())
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, name), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        w.writeheader()
        w.writerows(rows)
    print(f"{day}  {name:<16} {len(rows):>4} rows")


customers = {c["customer_id"]: c for c in read("customers.csv")}   # last duplicate wins, fine here
products = {p["product_id"]: p for p in read("products.csv")}
stores = read("stores.csv")
orders_2025 = read("orders_2025.csv")
store_by_city = {s["city"]: s["store_id"] for s in stores if s["channel"] == "Store"}
online_store = next(s["store_id"] for s in stores if s["channel"] == "Online")


def price(p):
    return float(p["list_price"].replace("£", "").replace(",", "").strip())


next_order = max(int(o["order_id"][2:]) for o in orders_2025) + 1
next_customer = max(int(c[1:]) for c in customers) + 1

FEATURED = "C00042"   # the customer the article follows
CITY_REGION = {"Leeds": "North", "Bristol": "West", "Brighton": "South", "Norwich": "East",
               "Manchester": "North", "Cambridge": "East", "Exeter": "West", "York": "North"}

# what changes on which day: (customer_id, field, new value)
CUSTOMER_CHANGES = {
    date(2026, 1, 1): [(FEATURED, "city", "Bristol"), ("C01205", "city", "Cambridge"),
                       ("C02310", "city", "Exeter"), ("C03377", "segment", "Small Business")],
    date(2026, 1, 2): [("C00777", "segment", "Corporate"), ("C04012", "city", "York")],
    date(2026, 1, 3): [(FEATURED, "city", "Brighton"), ("C01205", "segment", "Corporate")],
}
PRODUCT_CHANGES = {
    date(2026, 1, 2): [("P0001", "list_price", 0.90), ("P0093", "list_price", 1.10),
                       ("P0147", "list_price", 0.85), ("P0200", "subcategory", "Smart Home")],
}

current = {cid: dict(c) for cid, c in customers.items()}
assert FEATURED in customers

for day in [date(2026, 1, 1) + timedelta(d) for d in range(3)]:
    # ---------------- customers: changes plus a few brand-new sign-ups
    changed = []
    for cid, field, value in CUSTOMER_CHANGES.get(day, []):
        row = dict(current[cid])
        row[field] = value
        if field == "city":
            row["region"] = CITY_REGION[value]
        current[cid] = row
        changed.append(row)
    for _ in range(3):
        cid = f"C{next_customer:05d}"
        next_customer += 1
        city = random.choice(list(CITY_REGION))
        row = {"customer_id": cid, "first_name": random.choice(["Amani", "Ruth", "Brian", "Wanjiru", "Tom"]),
               "last_name": random.choice(["Otieno", "Smith", "Kamau", "Patel", "Hughes"]),
               "email": f"{cid.lower()}@example.com", "phone": f"07{random.randint(100, 999)} {random.randint(100000, 999999)}",
               "city": city, "region": CITY_REGION[city], "segment": "Consumer",
               "signup_date": day.isoformat(), "marketing_opt_in": random.choice(["Y", "N", ""])}
        current[cid] = row
        changed.append(row)
    write(day, "customers.csv", changed)

    # ---------------- products: price and category changes
    if day in PRODUCT_CHANGES:
        rows = []
        for pid, field, value in PRODUCT_CHANGES[day]:
            row = dict(products[pid])
            if field == "list_price":
                row["list_price"] = f"{price(row) * value:.2f}"
            else:
                row[field] = value
            products[pid] = row
            rows.append(row)
        write(day, "products.csv", rows)

    # ---------------- new orders (the featured customer orders every day) and their lines
    buyers = [FEATURED] + random.sample([c for c in current if c != FEATURED], 59)
    orders, lines = [], []
    for cid in buyers:
        oid = f"SO{next_order}"
        next_order += 1
        online = random.random() < 0.35
        store = online_store if online else store_by_city.get(current[cid]["city"], random.choice(list(store_by_city.values())))
        orders.append({"order_id": oid, "order_date": day.isoformat(), "customer_id": cid, "store_id": store,
                       "channel": "Online" if online else "Store",
                       "payment_method": random.choice(["Card", "Card", "Digital Wallet", "Cash"]),
                       "order_status": "Completed", "shipping_fee": "4.99" if online else "0.00"})
        for n, pid in enumerate(random.sample(list(products), random.randint(1, 3)), start=1):
            lines.append({"order_id": oid, "line_number": n, "product_id": pid, "quantity": random.randint(1, 4),
                          "unit_price": f"{price(products[pid]):.2f}", "discount_pct": random.choice(["0.00", "0.00", "0.10"])})

    # ---------------- late updates: a few December 2025 orders come back as Returned
    late = [o for o in orders_2025 if o["order_date"].startswith("2025-12") and o["order_status"] == "Completed"]
    for o in random.sample(late, 4):
        orders.append(dict(o, order_status="Returned"))

    write(day, "orders.csv", orders)
    write(day, "order_lines.csv", lines)
