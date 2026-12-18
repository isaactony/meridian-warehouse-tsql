"""
A plain-Python copy of the cleaning and fact rules, used to check the warehouse.

It reads data/raw, applies the same rules as sql/020_cleaning_views.sql and sql/050_load_facts.sql,
and returns net sales, gross profit and order counts by year. The warehouse must return the same
numbers from rpt.v_sales_by_year after the history load. Standard library only.
"""
import csv
import os
from datetime import datetime
from decimal import ROUND_HALF_UP, Decimal

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RAW = os.path.join(ROOT, "data", "raw")
DATE_FORMATS = ("%Y-%m-%d", "%d/%m/%Y", "%Y/%m/%d", "%d-%b-%Y")


def read(name):
    with open(os.path.join(RAW, name), newline="", encoding="utf-8") as f:
        return list(csv.DictReader(f))


def parse_date(s):
    s = (s or "").strip()
    for fmt in DATE_FORMATS:
        try:
            return datetime.strptime(s, fmt).date()
        except ValueError:
            pass
    return None


def money(s):
    s = (s or "").strip()
    for ch in "£$, ":
        s = s.replace(ch, "")
    try:
        return Decimal(s).quantize(Decimal("0.01"))
    except Exception:
        return None


def totals_by_year():
    customers = {r["customer_id"].strip() for r in read("customers.csv") if r["customer_id"].strip()}
    cost = {r["product_id"].strip(): money(r["unit_cost"]) for r in read("products.csv")}

    orders = {}
    for name in ("orders_2023.csv", "orders_2024.csv", "orders_2025.csv"):
        for r in read(name):
            orders.setdefault(r["order_id"].strip(), r)

    lines = {}
    for r in read("order_lines.csv"):
        key = (r["order_id"].strip(), int(r["line_number"]))
        lines.setdefault(key, r)

    out = {}
    for (order_id, _), line in lines.items():
        order = orders.get(order_id)
        if not order or order["order_status"].strip() == "Cancelled":
            continue
        day = parse_date(order["order_date"])
        qty = int(line["quantity"])
        if day is None or qty <= 0:
            continue
        price = money(line["unit_price"])
        pct = Decimal(line["discount_pct"] or "0")
        gross = qty * price
        discount = (gross * pct).quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)
        net = gross - discount
        unit_cost = cost.get(line["product_id"].strip())
        profit = net - qty * unit_cost if unit_cost is not None else None
        y = out.setdefault(day.year, {"orders": set(), "net_sales": Decimal(0), "gross_profit": Decimal(0),
                                      "orphan_lines": 0})
        y["orders"].add(order_id)
        y["net_sales"] += net
        y["gross_profit"] += profit or 0
        if order["customer_id"].strip() not in customers:
            y["orphan_lines"] += 1

    return {year: {"orders": len(v["orders"]), "net_sales": v["net_sales"], "gross_profit": v["gross_profit"],
                   "orphan_lines": v["orphan_lines"]}
            for year, v in sorted(out.items())}


if __name__ == "__main__":
    for year, v in totals_by_year().items():
        print(year, v)
