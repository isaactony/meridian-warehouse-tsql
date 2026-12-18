-- Cleaning lives in views over the raw stg tables, so there is no separate "silver" copy of the data.
-- Each view fixes one source file: trims text, parses the four date formats, strips currency symbols,
-- standardises regions and removes duplicates. The load procedures read only these views.
--
-- The warehouse collation is Latin1_General_100_BIN2_UTF8, which is case-sensitive.
-- 'north' and 'North' are different values, so every comparison on source text goes through LOWER().

-- Parses the four date formats the source systems use: 2023-01-31, 31/01/2023, 2023/01/31 and 31-Jan-2023.
CREATE OR ALTER FUNCTION stg.parse_date (@s varchar(30))
RETURNS TABLE
AS
RETURN
SELECT CASE
           WHEN TRIM(@s) LIKE '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' THEN TRY_CONVERT(date, TRIM(@s), 23)
           WHEN TRIM(@s) LIKE '[0-9][0-9]/[0-9][0-9]/[0-9][0-9][0-9][0-9]' THEN TRY_CONVERT(date, TRIM(@s), 103)
           WHEN TRIM(@s) LIKE '[0-9][0-9][0-9][0-9]/[0-9][0-9]/[0-9][0-9]' THEN TRY_CONVERT(date, TRIM(@s), 111)
           WHEN TRIM(@s) LIKE '[0-9][0-9]-[A-Za-z][A-Za-z][A-Za-z]-[0-9][0-9][0-9][0-9]'
               THEN TRY_CONVERT(date, REPLACE(TRIM(@s), '-', ' '), 106)
       END AS parsed;
GO

-- Turns '£1,234.50', '$99' or ' 12.00 ' into a decimal.
CREATE OR ALTER FUNCTION stg.parse_money (@s varchar(30))
RETURNS TABLE
AS
RETURN
SELECT TRY_CAST(REPLACE(REPLACE(REPLACE(REPLACE(TRIM(@s), N'£', ''), '$', ''), ',', ''), ' ', '') AS decimal(10,2)) AS amount;
GO

CREATE OR ALTER VIEW stg.v_customers
AS
WITH ranked AS (
    SELECT c.*,
           ROW_NUMBER() OVER (PARTITION BY TRIM(c.customer_id)
                              ORDER BY CASE WHEN NULLIF(TRIM(c.email), '') IS NULL THEN 1 ELSE 0 END,
                                       c.signup_date) AS rn
    FROM stg.customers AS c
    WHERE NULLIF(TRIM(c.customer_id), '') IS NOT NULL
)
SELECT TRIM(r.customer_id)                                   AS customer_id,
       CONCAT_WS(' ', TRIM(r.first_name), TRIM(r.last_name)) AS full_name,
       NULLIF(LOWER(TRIM(r.email)), '')                       AS email,
       NULLIF(TRIM(r.phone), '')                              AS phone,
       TRIM(r.city)                                           AS city,
       CASE LOWER(TRIM(r.region))
           WHEN 'north' THEN 'North'   WHEN 'n.' THEN 'North'
           WHEN 'south' THEN 'South'   WHEN 'sth' THEN 'South'
           WHEN 'east' THEN 'East'     WHEN 'e.' THEN 'East'
           WHEN 'west' THEN 'West'
           WHEN 'central' THEN 'Central' WHEN 'centre' THEN 'Central' WHEN 'midlands' THEN 'Central'
           ELSE 'Unknown'
       END                                                    AS region,
       TRIM(r.segment)                                        AS segment,
       d.parsed                                               AS signup_date,
       CAST(CASE WHEN LOWER(TRIM(r.marketing_opt_in)) IN ('y', 'yes') THEN 1 ELSE 0 END AS bit) AS marketing_opt_in
FROM ranked AS r
CROSS APPLY stg.parse_date(r.signup_date) AS d
WHERE r.rn = 1;
GO

CREATE OR ALTER VIEW stg.v_products
AS
WITH category_by_subcategory AS (
    -- some products arrive with a blank category, so it is filled from other products in the same subcategory
    SELECT subcategory, MAX(category) AS category
    FROM (
        SELECT TRIM(subcategory) AS subcategory, NULLIF(TRIM(category), '') AS category FROM stg.products
        UNION ALL
        SELECT subcategory, category FROM dw.dim_product WHERE is_current = 1
    ) AS known
    WHERE category IS NOT NULL
    GROUP BY subcategory
)
SELECT TRIM(p.product_id)                                     AS product_id,
       TRIM(p.product_name)                                   AS product_name,
       COALESCE(NULLIF(TRIM(p.category), ''), cbs.category)   AS category,
       TRIM(p.subcategory)                                    AS subcategory,
       TRIM(p.brand)                                          AS brand,
       uc.amount                                              AS unit_cost,
       lp.amount                                              AS list_price,
       d.parsed                                               AS launch_date
FROM stg.products AS p
LEFT JOIN category_by_subcategory AS cbs ON cbs.subcategory = TRIM(p.subcategory)
CROSS APPLY stg.parse_money(p.unit_cost) AS uc
CROSS APPLY stg.parse_money(p.list_price) AS lp
CROSS APPLY stg.parse_date(p.launch_date) AS d;
GO

CREATE OR ALTER VIEW stg.v_stores
AS
SELECT TRIM(s.store_id)                     AS store_id,
       TRIM(s.store_name)                   AS store_name,
       TRIM(s.channel)                      AS channel,
       TRIM(s.city)                         AS city,
       TRIM(s.region)                       AS region,
       d.parsed                             AS open_date,
       TRY_CAST(s.floor_area_sqm AS int)    AS floor_area_sqm
FROM stg.stores AS s
CROSS APPLY stg.parse_date(s.open_date) AS d;
GO

CREATE OR ALTER VIEW stg.v_orders
AS
WITH ranked AS (
    SELECT o.*, ROW_NUMBER() OVER (PARTITION BY TRIM(o.order_id) ORDER BY o.order_date) AS rn
    FROM stg.orders AS o
)
SELECT TRIM(r.order_id)                                                    AS order_id,
       d.parsed                                                            AS order_date,
       TRIM(r.customer_id)                                                 AS customer_id,
       TRIM(r.store_id)                                                    AS store_id,
       UPPER(LEFT(TRIM(r.channel), 1)) + LOWER(SUBSTRING(TRIM(r.channel), 2, 50)) AS channel,
       TRIM(r.payment_method)                                              AS payment_method,
       TRIM(r.order_status)                                                AS order_status,
       sf.amount                                                           AS shipping_fee,
       -- an order is an orphan when its customer is in neither today's file nor the dimension
       CAST(CASE WHEN EXISTS (SELECT 1 FROM stg.customers AS c WHERE TRIM(c.customer_id) = TRIM(r.customer_id))
                   OR EXISTS (SELECT 1 FROM dw.dim_customer AS dc WHERE dc.customer_id = TRIM(r.customer_id))
                 THEN 0 ELSE 1 END AS bit)                                 AS is_orphan
FROM ranked AS r
CROSS APPLY stg.parse_date(r.order_date) AS d
CROSS APPLY stg.parse_money(r.shipping_fee) AS sf
WHERE r.rn = 1;
GO

CREATE OR ALTER VIEW stg.v_order_lines
AS
WITH typed AS (
    SELECT TRIM(l.order_id)                               AS order_id,
           TRY_CAST(l.line_number AS int)                 AS line_number,
           TRIM(l.product_id)                             AS product_id,
           TRY_CAST(l.quantity AS int)                    AS quantity,
           up.amount                                      AS unit_price,
           COALESCE(TRY_CAST(l.discount_pct AS decimal(4,2)), 0) AS discount_pct
    FROM stg.order_lines AS l
    CROSS APPLY stg.parse_money(l.unit_price) AS up
), ranked AS (
    SELECT t.*, ROW_NUMBER() OVER (PARTITION BY t.order_id, t.line_number ORDER BY t.product_id) AS rn
    FROM typed AS t
)
SELECT order_id, line_number, product_id, quantity, unit_price, discount_pct
FROM ranked
WHERE rn = 1 AND quantity > 0;
GO

CREATE OR ALTER VIEW stg.v_returns
AS
SELECT TRIM(r.return_id)                       AS return_id,
       TRIM(r.order_id)                        AS order_id,
       TRIM(r.product_id)                      AS product_id,
       d.parsed                                AS return_date,
       TRIM(r.return_reason)                   AS return_reason,
       TRY_CAST(r.quantity_returned AS int)    AS quantity_returned,
       ra.amount                               AS refund_amount
FROM stg.returns AS r
CROSS APPLY stg.parse_date(r.return_date) AS d
CROSS APPLY stg.parse_money(r.refund_amount) AS ra;
GO

CREATE OR ALTER VIEW stg.v_sales_targets
AS
SELECT TRIM(t.store_id)                                         AS store_id,
       TRY_CONVERT(date, TRIM(t.[month]) + '-01', 23)           AS month_start,
       TRY_CAST(t.target_amount AS decimal(12,2))               AS target_amount
FROM stg.sales_targets AS t;
GO
