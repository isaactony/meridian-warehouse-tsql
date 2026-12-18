-- Dimension loads.
-- dim_date and dim_store are simple: insert what is missing, overwrite what changed.
-- dim_product and dim_customer keep history with SCD Type 2. When a tracked column changes, the current
-- row is closed (valid_to = the load date, is_current = 0) and a new row opens from that date.
-- valid_to is exclusive, so a fact belongs to the version where valid_from <= date < valid_to.

CREATE OR ALTER PROCEDURE dw.usp_load_dim_date
AS
BEGIN
    SET NOCOUNT ON;

    WITH digits AS (
        SELECT n FROM (VALUES (0), (1), (2), (3), (4), (5), (6), (7), (8), (9)) AS v(n)
    ), numbers AS (
        SELECT a.n + 10 * b.n + 100 * c.n + 1000 * d.n AS n
        FROM digits AS a CROSS JOIN digits AS b CROSS JOIN digits AS c CROSS JOIN digits AS d
    ), days AS (
        SELECT DATEADD(day, n, CAST('2023-01-01' AS date)) AS d
        FROM numbers
        WHERE n <= DATEDIFF(day, '2023-01-01', '2026-12-31')
    )
    INSERT INTO dw.dim_date (date_key, [date], [year], [quarter], month_num, month_name, year_month,
                             week_of_year, day_name, is_weekend)
    SELECT YEAR(d) * 10000 + MONTH(d) * 100 + DAY(d),
           d,
           YEAR(d),
           'Q' + CAST(DATEPART(quarter, d) AS varchar(1)),
           MONTH(d),
           LEFT(DATENAME(month, d), 3),
           CONVERT(char(7), d, 23),
           DATEPART(iso_week, d),
           LEFT(DATENAME(weekday, d), 3),
           CAST(CASE WHEN DATENAME(weekday, d) IN ('Saturday', 'Sunday') THEN 1 ELSE 0 END AS bit)
    FROM days
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_date AS x WHERE x.[date] = days.d);
END;
GO

CREATE OR ALTER PROCEDURE dw.usp_load_dim_store
AS
BEGIN
    SET NOCOUNT ON;

    UPDATE d
    SET store_name = s.store_name, channel = s.channel, city = s.city, region = s.region,
        open_date = s.open_date, floor_area_sqm = s.floor_area_sqm, updated_at = SYSUTCDATETIME()
    FROM dw.dim_store AS d
    JOIN stg.v_stores AS s ON s.store_id = d.store_id
    WHERE d.store_name <> s.store_name OR d.channel <> s.channel
       OR ISNULL(d.city, '') <> ISNULL(s.city, '') OR ISNULL(d.region, '') <> ISNULL(s.region, '')
       OR ISNULL(d.floor_area_sqm, -1) <> ISNULL(s.floor_area_sqm, -1);

    INSERT INTO dw.dim_store (store_id, store_name, channel, city, region, open_date, floor_area_sqm, updated_at)
    SELECT s.store_id, s.store_name, s.channel, s.city, s.region, s.open_date, s.floor_area_sqm, SYSUTCDATETIME()
    FROM stg.v_stores AS s
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_store AS d WHERE d.store_id = s.store_id);
END;
GO

-- Tracked (type 2): unit_cost, list_price, category, subcategory. Overwritten (type 1): name, brand, launch date.
CREATE OR ALTER PROCEDURE dw.usp_load_dim_product
    @effective_date date
AS
BEGIN
    SET NOCOUNT ON;

    -- type 1: corrections that should not create history
    UPDATE d
    SET product_name = s.product_name, brand = s.brand, launch_date = s.launch_date
    FROM dw.dim_product AS d
    JOIN stg.v_products AS s ON s.product_id = d.product_id
    WHERE d.product_name <> s.product_name
       OR ISNULL(d.brand, '') <> ISNULL(s.brand, '')
       OR ISNULL(d.launch_date, '1900-01-01') <> ISNULL(s.launch_date, '1900-01-01');

    -- type 2, step 1: close the current version when a tracked column changed
    UPDATE d
    SET valid_to = @effective_date, is_current = 0
    FROM dw.dim_product AS d
    JOIN stg.v_products AS s ON s.product_id = d.product_id
    WHERE d.is_current = 1
      AND (   ISNULL(d.unit_cost, -1)    <> ISNULL(s.unit_cost, -1)
           OR ISNULL(d.list_price, -1)   <> ISNULL(s.list_price, -1)
           OR ISNULL(d.category, '')     <> ISNULL(s.category, '')
           OR ISNULL(d.subcategory, '')  <> ISNULL(s.subcategory, ''));

    -- type 2, step 2: open a version for every product that now has no current row (new or just closed)
    INSERT INTO dw.dim_product (product_id, product_name, category, subcategory, brand, unit_cost, list_price,
                                price_band, launch_date, valid_from, valid_to, is_current)
    SELECT s.product_id, s.product_name, s.category, s.subcategory, s.brand, s.unit_cost, s.list_price,
           CASE WHEN s.list_price < 25 THEN 'Under 25'
                WHEN s.list_price < 100 THEN '25-99'
                WHEN s.list_price < 500 THEN '100-499'
                ELSE '500+' END,
           s.launch_date, @effective_date, '9999-12-31', 1
    FROM stg.v_products AS s
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_product AS d WHERE d.product_id = s.product_id AND d.is_current = 1);
END;
GO

-- Tracked (type 2): city, region, segment. Overwritten on every version (type 1): name, email, phone, opt-in.
CREATE OR ALTER PROCEDURE dw.usp_load_dim_customer
    @effective_date date
AS
BEGIN
    SET NOCOUNT ON;

    -- the member that orphan orders point at
    IF NOT EXISTS (SELECT 1 FROM dw.dim_customer WHERE customer_id = 'UNKNOWN')
        INSERT INTO dw.dim_customer (customer_id, full_name, email, phone, city, region, segment, signup_date,
                                     marketing_opt_in, valid_from, valid_to, is_current)
        VALUES ('UNKNOWN', 'Unknown customer', NULL, NULL, 'Unknown', 'Unknown', 'Unknown', NULL,
                0, '1900-01-01', '9999-12-31', 1);

    -- type 1: update every version, so a corrected email shows on old sales too
    UPDATE d
    SET full_name = s.full_name, email = s.email, phone = s.phone, signup_date = s.signup_date,
        marketing_opt_in = s.marketing_opt_in
    FROM dw.dim_customer AS d
    JOIN stg.v_customers AS s ON s.customer_id = d.customer_id
    WHERE d.full_name <> s.full_name
       OR ISNULL(d.email, '') <> ISNULL(s.email, '')
       OR ISNULL(d.phone, '') <> ISNULL(s.phone, '')
       OR ISNULL(d.signup_date, '1900-01-01') <> ISNULL(s.signup_date, '1900-01-01')
       OR d.marketing_opt_in <> s.marketing_opt_in;

    -- type 2, step 1: close the current version when the customer moved or changed segment
    UPDATE d
    SET valid_to = @effective_date, is_current = 0
    FROM dw.dim_customer AS d
    JOIN stg.v_customers AS s ON s.customer_id = d.customer_id
    WHERE d.is_current = 1
      AND (   ISNULL(d.city, '')    <> ISNULL(s.city, '')
           OR ISNULL(d.region, '')  <> ISNULL(s.region, '')
           OR ISNULL(d.segment, '') <> ISNULL(s.segment, ''));

    -- type 2, step 2: open a version for every customer without a current row
    INSERT INTO dw.dim_customer (customer_id, full_name, email, phone, city, region, segment, signup_date,
                                 marketing_opt_in, valid_from, valid_to, is_current)
    SELECT s.customer_id, s.full_name, s.email, s.phone, s.city, s.region, s.segment, s.signup_date,
           s.marketing_opt_in, @effective_date, '9999-12-31', 1
    FROM stg.v_customers AS s
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_customer AS d WHERE d.customer_id = s.customer_id AND d.is_current = 1);
END;
GO
