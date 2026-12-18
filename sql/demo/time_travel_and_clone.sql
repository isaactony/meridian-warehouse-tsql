-- Time travel and zero-copy clone. Not part of the deploy: run by hand after the daily loads.
-- Replace the timestamp with a moment between two loads (meta.etl_run_log shows when each one ended).

-- 1. Where did customer C00042 live before the daily loads ran?
SELECT customer_id, city, region, valid_from, valid_to, is_current
FROM dw.dim_customer
WHERE customer_id = 'C00042'
OPTION (FOR TIMESTAMP AS OF '2026-12-18T17:00:00.000');

-- 2. The same question now
SELECT customer_id, city, region, valid_from, valid_to, is_current
FROM dw.dim_customer
WHERE customer_id = 'C00042';

-- 3. A zero-copy clone: a new table that points at the same Parquet files, so it costs no storage
--    until one of the two tables changes. Useful as a restore point before a risky change.
DROP TABLE IF EXISTS dw.fact_sales_before_change;
CREATE TABLE dw.fact_sales_before_change AS CLONE OF dw.fact_sales;

-- 4. A clone of the table as it was at a point in time
DROP TABLE IF EXISTS dw.dim_customer_at_history_load;
CREATE TABLE dw.dim_customer_at_history_load AS CLONE OF dw.dim_customer AT '2026-12-18T17:00:00.000';
