"""The plain-Python reference must keep agreeing with the expected totals the warehouse is checked against."""
import json
import os
from decimal import Decimal

from reference import money, parse_date, totals_by_year

HERE = os.path.dirname(os.path.abspath(__file__))


def test_parse_date_reads_all_four_formats():
    days = {parse_date(s) for s in ("2024-03-05", "05/03/2024", "2024/03/05", "05-Mar-2024")}
    assert len(days) == 1 and str(days.pop()) == "2024-03-05"
    assert parse_date("31/02/2024") is None


def test_money_strips_symbols():
    assert money("£1,234.50") == Decimal("1234.50")
    assert money(" $99 ") == Decimal("99.00")
    assert money("n/a") is None


def test_totals_match_expected_file():
    with open(os.path.join(HERE, "expected_totals.json")) as f:
        expected = json.load(f)
    actual = totals_by_year()
    assert sorted(expected) == [str(y) for y in actual]
    for year, v in actual.items():
        e = expected[str(year)]
        assert v["orders"] == e["orders"]
        assert v["net_sales"] == Decimal(e["net_sales"])
        assert v["gross_profit"] == Decimal(e["gross_profit"])
