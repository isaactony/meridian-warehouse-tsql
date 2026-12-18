# Meridian Retail warehouse in T-SQL

A star schema for the fictional Meridian Retail Co, built in a **Microsoft Fabric Warehouse with T-SQL only**.
CSV files land in OneLake, `COPY INTO` stages them, views clean them, and stored procedures load SCD Type 2
dimensions and the facts inside one transaction. A Data Pipeline runs the daily load with a Stored procedure activity.

It is the T-SQL twin of [meridian-retail-fabri](https://github.com/isaactony/meridian-retail-fabri), which builds the
same model in a lakehouse with PySpark notebooks. Both builds produce the same numbers to the penny, so the two can be
compared fairly (see [When I'd pick a warehouse over a lakehouse](#when-id-pick-a-warehouse-over-a-lakehouse)).

![Architecture](images/00_architecture.png)

## What is in the repo

| Path | What it does |
|---|---|
| `sql/010_schemas_and_tables.sql` | Schemas `stg`, `dw`, `rpt`, `meta` and every table. Safe to run again |
| `sql/020_cleaning_views.sql` | `stg.parse_date` and `stg.parse_money` inline functions and one cleaning view per source file |
| `sql/030_load_staging.sql` | `COPY INTO` from the landing lakehouse, one procedure per folder |
| `sql/040_load_dimensions.sql` | `dim_date`, `dim_store`, and SCD Type 2 `dim_product` and `dim_customer` |
| `sql/050_load_facts.sql` | `fact_sales` (one row per order line), `fact_returns`, `fact_sales_target` |
| `sql/060_quality_and_orchestration.sql` | Data-quality gate, `dw.usp_run_load` (one transaction per load) and `dw.usp_run_pending` |
| `sql/070_reporting_views.sql` | `rpt` views that Power BI and analysts read |
| `sql/demo/time_travel_and_clone.sql` | Time travel and zero-copy clone examples |
| `deploy/deploy.py` | Creates the workspace, lakehouse, warehouse and pipeline, uploads the files and runs the SQL |
| `tests/` | Static checks on the T-SQL and a plain-Python reference of the same rules |
| `generate_data.py`, `generate_increments.py` | The dirty source data (three years of history plus three daily files) |

## How a load works

`dw.usp_run_load @folder` does four things.

1. Empties `stg` and runs `COPY INTO` for each source file in the folder. A file that is not there loads 0 rows and is logged as `No file`.
2. Runs the data-quality checks into `meta.dq_log`. If orphan orders go above `max_orphan_pct` (5% by default) it stops here.
3. Opens a transaction and loads `dim_date`, `dim_store`, `dim_product`, `dim_customer`, then the three facts, then commits.
4. Writes one row to `meta.etl_run_log`. Any error rolls the transaction back, is logged as `Failed`, and is raised again so the pipeline fails too.

Every surrogate key in the facts is looked up as of the order date, so a sale points at the customer and product
versions that were true on the day it happened.

![SCD2 customer history](images/03_scd2_customer_history.png)

![Sales point at the version of the day](images/04_sales_point_in_time.png)

## Run it

From any Fabric notebook in a workspace on a Fabric or trial capacity:

```python
import requests
exec(requests.get("https://raw.githubusercontent.com/isaactony/meridian-warehouse-tsql/main/deploy/deploy.py").text)
r = deploy(load=True)
```

That creates the workspace "Meridian Warehouse (T-SQL)" with `lh_landing`, `wh_meridian` and `pl_daily_load`,
uploads the CSV files, deploys every SQL file, loads the history and then each daily folder. No secrets are involved:
the notebook's own Entra token signs the REST calls and the `pyodbc` connection.

![Deploy output](images/14_deploy_output.png)

To have the pipeline run the daily files instead, call `deploy(load=False)`, run `EXEC dw.usp_run_load @folder = 'raw'`
once, then run `pl_daily_load`.

![Pipeline with a Stored procedure activity](images/10_pipeline_stored_procedure.png)

![Pipeline run](images/11_pipeline_run.png)

## Results

| Year | Orders | Net sales | Gross profit |
|---|---:|---:|---:|
| 2023 | 14,436 | 7,894,233.03 | 2,832,212.62 |
| 2024 | 16,769 | 9,512,768.32 | 3,419,765.54 |
| 2025 | 19,450 | 10,745,565.22 | 3,670,516.02 |

The history load takes about 25 seconds and each daily file about 15. The three daily files add 122, 124 and 113 order
lines and update 7, 8 and 8 rows whose status changed, the same counts the lakehouse build's `MERGE` reports.

![Reconciliation](images/13_reconciliation.png)

![Load runs](images/06_load_runs.png)

## Fabric Warehouse things I hit

- **Constraints are informational.** `PRIMARY KEY ... NONCLUSTERED NOT ENFORCED` documents the model but stops nothing, so the load procedures check for existing rows themselves.
- **`IDENTITY` keys are large and not sequential.** They are unique `bigint` values, not 1, 2, 3, which is fine for surrogate keys.
- **No `MERGE` needed.** SCD2 is an `UPDATE` that closes the current version followed by an `INSERT` of new versions, which reads more clearly anyway.
- **Error 16546.** `SET @x = (SELECT ... WHERE col > @y)` fails with "Queries referencing variables are not supported in distributed processing mode". Assigning a variable from a query that also reads a variable is refused, so `usp_run_pending` uses a condition on tables only. A test in `tests/test_sql_files.py` catches the pattern.
- **Case-sensitive collation.** The default `Latin1_General_100_BIN2_UTF8` treats `north` and `North` as different, so cleaning compares `LOWER()` values.
- **A wildcard `COPY INTO` that matches no file does not fail.** It loads nothing, so the row count decides between `Loaded` and `No file`.
- **Types.** `varchar` instead of `nvarchar` for columns, `datetime2(6)` instead of `datetime`, and no triggers.

![Parsing functions](images/08_parse_functions.png)

## Time travel and clones

```sql
SELECT customer_id, city FROM dw.dim_customer WHERE customer_id = 'C00042'
OPTION (FOR TIMESTAMP AS OF '2026-12-18T17:12:06.081');

CREATE TABLE dw.fact_sales_before_change AS CLONE OF dw.fact_sales;
CREATE TABLE dw.dim_customer_at_history_load AS CLONE OF dw.dim_customer AT '2026-12-18T17:12:06.081';
```

![Time travel](images/05_time_travel.png)

![Zero-copy clone](images/09_zero_copy_clone.png)

## When I'd pick a warehouse over a lakehouse

Both store Delta tables in OneLake and both are read by Direct Lake, so the choice is about the people and the workload.

| | Warehouse (this repo) | Lakehouse ([meridian-retail-fabri](https://github.com/isaactony/meridian-retail-fabri)) |
|---|---|---|
| Language | T-SQL | PySpark, Spark SQL |
| Writes | Full read/write T-SQL, multi-table transactions | Spark writes, the SQL endpoint is read-only |
| Atomic load of several tables | One `BEGIN TRAN ... COMMIT` | Per table, so a failed run can leave the star half updated |
| Unstructured or semi-structured data | Not a fit | Files, JSON, images sit next to tables |
| Machine learning, Python libraries | No | Yes |
| Team that maintains it | SQL developers, BI teams, SSIS or Synapse migrations | Data engineers who live in notebooks |
| Testing | Static checks plus a reference model in CI | Unit tests with PySpark and Delta in CI |
| Restore points | Time travel, zero-copy clone, snapshots | Delta time travel, `RESTORE` |

I'd pick the warehouse when the team thinks in SQL, when several tables must change together or not at all, and when
the data is already tabular. I'd keep a lakehouse when the data is messy files, when Python does real work in the
pipeline, or when the same data also feeds data science. Many real platforms use both: a lakehouse to land and shape
raw data and a warehouse for the governed star the business reports on.

## CI

`pytest tests` checks that every SQL file is numbered, re-runnable and inside the project schemas, that it avoids types
and patterns Fabric Warehouse rejects (including the error 16546 pattern), that the load keeps the star inside one
transaction, and that the plain-Python reference still produces the expected totals.
