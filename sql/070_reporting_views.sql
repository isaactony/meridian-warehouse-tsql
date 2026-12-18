-- Reporting views in rpt. Power BI, analysts and the reconciliation check read these, never dw directly.

-- One wide row per order line, with the customer and product as they were on the order date.
CREATE OR ALTER VIEW rpt.v_sales
AS
SELECT f.order_id, f.line_number, f.order_date, d.[year], d.[quarter], d.year_month, d.month_name,
       d.day_name, d.is_weekend,
       c.customer_id, c.full_name AS customer_name, c.city AS customer_city, c.region AS customer_region,
       c.segment AS customer_segment,
       p.product_id, p.product_name, p.category, p.subcategory, p.brand, p.price_band,
       s.store_id, s.store_name, s.region AS store_region,
       f.channel, f.payment_method, f.order_status, f.is_returned,
       f.quantity, f.unit_price, f.discount_pct, f.gross_sales, f.discount_amount, f.net_sales,
       f.cost_amount, f.gross_profit
FROM dw.fact_sales AS f
JOIN dw.dim_date AS d ON d.date_key = f.date_key
LEFT JOIN dw.dim_customer AS c ON c.customer_sk = f.customer_sk
LEFT JOIN dw.dim_product AS p ON p.product_sk = f.product_sk
LEFT JOIN dw.dim_store AS s ON s.store_sk = f.store_sk;
GO

-- The same check query the lakehouse version runs, so the two builds can be compared number for number.
CREATE OR ALTER VIEW rpt.v_sales_by_year
AS
SELECT d.[year],
       COUNT(DISTINCT f.order_id)                                   AS orders,
       SUM(f.net_sales)                                             AS net_sales,
       SUM(f.gross_profit)                                          AS gross_profit,
       CAST(100.0 * SUM(f.gross_profit) / NULLIF(SUM(f.net_sales), 0) AS decimal(5,2)) AS margin_pct
FROM dw.fact_sales AS f
JOIN dw.dim_date AS d ON d.date_key = f.date_key
GROUP BY d.[year];
GO

CREATE OR ALTER VIEW rpt.v_store_vs_target
AS
WITH actual AS (
    SELECT f.store_sk, DATEFROMPARTS(YEAR(f.order_date), MONTH(f.order_date), 1) AS month_start,
           SUM(f.net_sales) AS net_sales
    FROM dw.fact_sales AS f
    GROUP BY f.store_sk, DATEFROMPARTS(YEAR(f.order_date), MONTH(f.order_date), 1)
)
SELECT s.store_id, s.store_name, s.region, t.month_start, t.target_amount,
       COALESCE(a.net_sales, 0)                                             AS net_sales,
       CAST(100.0 * COALESCE(a.net_sales, 0) / NULLIF(t.target_amount, 0) AS decimal(7,2)) AS pct_of_target
FROM dw.fact_sales_target AS t
JOIN dw.dim_store AS s ON s.store_sk = t.store_sk
LEFT JOIN actual AS a ON a.store_sk = t.store_sk AND a.month_start = t.month_start;
GO

CREATE OR ALTER VIEW rpt.v_returns_by_reason
AS
SELECT p.category, r.return_reason,
       COUNT(*)              AS returns,
       SUM(r.refund_amount)  AS refunded
FROM dw.fact_returns AS r
LEFT JOIN dw.dim_product AS p ON p.product_sk = r.product_sk
GROUP BY p.category, r.return_reason;
GO

-- Every version of every customer, newest first, so SCD2 history is easy to read.
CREATE OR ALTER VIEW rpt.v_customer_history
AS
SELECT customer_id, customer_sk, full_name, city, region, segment, valid_from,
       CASE WHEN valid_to = '9999-12-31' THEN NULL ELSE valid_to END AS valid_to,
       is_current
FROM dw.dim_customer;
GO

CREATE OR ALTER VIEW rpt.v_load_runs
AS
SELECT run_id, folder, started_at, ended_at, DATEDIFF(second, started_at, ended_at) AS seconds,
       status, staged_orders, fact_rows_added, fact_rows_updated, message
FROM meta.etl_run_log;
GO
