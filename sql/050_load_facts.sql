-- Fact loads.
-- fact_sales has one row per order line and excludes cancelled orders.
-- Every surrogate key is looked up "as of" the order date, so a sale points at the customer and product
-- versions that were true on the day it happened.
--
-- Daily files can also carry status changes for older orders (Completed turns into Returned or Cancelled).
-- Those orders have no new lines in the file, so the procedure updates or deletes the rows already in the fact.
-- This is the job MERGE does in the lakehouse version. Here it is UPDATE, DELETE and INSERT.

CREATE OR ALTER PROCEDURE dw.usp_load_fact_sales
    @folder varchar(100)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @unknown_sk bigint = (SELECT MIN(customer_sk) FROM dw.dim_customer WHERE customer_id = 'UNKNOWN');

    -- 1. late status changes for orders that are already in the fact
    UPDATE f
    SET order_status = o.order_status,
        is_returned  = CAST(CASE WHEN o.order_status = 'Returned' THEN 1 ELSE 0 END AS bit)
    FROM dw.fact_sales AS f
    JOIN stg.v_orders AS o ON o.order_id = f.order_id
    WHERE o.order_status <> f.order_status
      AND o.order_status <> 'Cancelled';

    DELETE f
    FROM dw.fact_sales AS f
    JOIN stg.v_orders AS o ON o.order_id = f.order_id
    WHERE o.order_status = 'Cancelled';

    -- 2. new order lines
    INSERT INTO dw.fact_sales (order_id, line_number, date_key, order_date, customer_sk, product_sk, store_sk,
                               channel, payment_method, order_status, quantity, unit_price, discount_pct,
                               gross_sales, discount_amount, net_sales, cost_amount, gross_profit,
                               is_returned, loaded_from)
    SELECT l.order_id,
           l.line_number,
           YEAR(o.order_date) * 10000 + MONTH(o.order_date) * 100 + DAY(o.order_date),
           o.order_date,
           CASE WHEN o.is_orphan = 1 THEN @unknown_sk ELSE c.customer_sk END,
           p.product_sk,
           s.store_sk,
           o.channel,
           o.payment_method,
           o.order_status,
           l.quantity,
           l.unit_price,
           l.discount_pct,
           m.gross_sales,
           m.discount_amount,
           m.gross_sales - m.discount_amount,
           l.quantity * p.unit_cost,
           m.gross_sales - m.discount_amount - l.quantity * p.unit_cost,
           CAST(CASE WHEN o.order_status = 'Returned' THEN 1 ELSE 0 END AS bit),
           @folder
    FROM stg.v_order_lines AS l
    JOIN stg.v_orders AS o
      ON o.order_id = l.order_id
    CROSS APPLY (
        SELECT CAST(l.quantity * l.unit_price AS decimal(14,2)) AS gross_sales,
               CAST(ROUND(l.quantity * l.unit_price * l.discount_pct, 2) AS decimal(14,2)) AS discount_amount
    ) AS m
    LEFT JOIN dw.dim_customer AS c
      ON c.customer_id = o.customer_id
     AND o.order_date >= c.valid_from AND o.order_date < c.valid_to
    LEFT JOIN dw.dim_product AS p
      ON p.product_id = l.product_id
     AND o.order_date >= p.valid_from AND o.order_date < p.valid_to
    LEFT JOIN dw.dim_store AS s
      ON s.store_id = o.store_id
    WHERE o.order_status <> 'Cancelled'
      AND o.order_date IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM dw.fact_sales AS f
                      WHERE f.order_id = l.order_id AND f.line_number = l.line_number);
END;
GO

CREATE OR ALTER PROCEDURE dw.usp_load_fact_returns
AS
BEGIN
    SET NOCOUNT ON;

    INSERT INTO dw.fact_returns (return_id, order_id, date_key, return_date, customer_sk, product_sk, store_sk,
                                 return_reason, quantity_returned, refund_amount)
    SELECT r.return_id,
           r.order_id,
           YEAR(r.return_date) * 10000 + MONTH(r.return_date) * 100 + DAY(r.return_date),
           r.return_date,
           o.customer_sk,
           p.product_sk,
           o.store_sk,
           r.return_reason,
           r.quantity_returned,
           r.refund_amount
    FROM stg.v_returns AS r
    -- the order's keys come from the fact, so a return points at the same customer version as its sale
    LEFT JOIN (SELECT order_id, MIN(customer_sk) AS customer_sk, MIN(store_sk) AS store_sk, MIN(order_date) AS order_date
               FROM dw.fact_sales GROUP BY order_id) AS o
      ON o.order_id = r.order_id
    LEFT JOIN dw.dim_product AS p
      ON p.product_id = r.product_id
     AND COALESCE(o.order_date, r.return_date) >= p.valid_from
     AND COALESCE(o.order_date, r.return_date) < p.valid_to
    WHERE NOT EXISTS (SELECT 1 FROM dw.fact_returns AS x WHERE x.return_id = r.return_id);
END;
GO

CREATE OR ALTER PROCEDURE dw.usp_load_fact_sales_target
AS
BEGIN
    SET NOCOUNT ON;

    -- targets are re-sent in full, so the months in the file replace what is there
    DELETE t
    FROM dw.fact_sales_target AS t
    JOIN dw.dim_store AS s ON s.store_sk = t.store_sk
    JOIN stg.v_sales_targets AS v ON v.store_id = s.store_id AND v.month_start = t.month_start;

    INSERT INTO dw.fact_sales_target (store_sk, date_key, month_start, target_amount)
    SELECT s.store_sk,
           YEAR(v.month_start) * 10000 + MONTH(v.month_start) * 100 + 1,
           v.month_start,
           v.target_amount
    FROM stg.v_sales_targets AS v
    JOIN dw.dim_store AS s ON s.store_id = v.store_id
    WHERE v.month_start IS NOT NULL AND v.target_amount IS NOT NULL;
END;
GO
