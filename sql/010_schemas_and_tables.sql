-- Schemas and tables for wh_meridian.
--   stg   raw CSV text, loaded as-is with COPY INTO and emptied before every load
--   dw    the star schema (dimensions keep SCD Type 2 history)
--   rpt   views for reporting
--   meta  configuration, run log, data-quality log and load history
-- Safe to run again: every object is created only when it is missing.

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'stg')  EXEC ('CREATE SCHEMA stg');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'dw')   EXEC ('CREATE SCHEMA dw');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'rpt')  EXEC ('CREATE SCHEMA rpt');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'meta') EXEC ('CREATE SCHEMA meta');
GO

------------------------------------------------------------------ meta
IF OBJECT_ID('meta.config') IS NULL
CREATE TABLE meta.config (
    config_key   varchar(100)  NOT NULL,
    config_value varchar(1000) NOT NULL
);
GO
IF OBJECT_ID('meta.load_history') IS NULL
CREATE TABLE meta.load_history (
    folder    varchar(100) NOT NULL,
    load_date date         NULL,
    loaded_at datetime2(6) NOT NULL
);
GO
-- the daily folders that exist in lh_landing/Files/incoming, written by the deploy script
-- (T-SQL cannot list a OneLake folder, so the list has to be handed to it)
IF OBJECT_ID('meta.incoming_folder') IS NULL
CREATE TABLE meta.incoming_folder (
    folder_day varchar(20) NOT NULL
);
GO
IF OBJECT_ID('meta.etl_run_log') IS NULL
CREATE TABLE meta.etl_run_log (
    run_id            bigint IDENTITY,
    folder            varchar(100)  NOT NULL,
    started_at        datetime2(6)  NOT NULL,
    ended_at          datetime2(6)  NOT NULL,
    status            varchar(20)   NOT NULL,
    staged_orders     int           NULL,
    fact_rows_added   int           NULL,
    fact_rows_updated int           NULL,
    message           varchar(4000) NULL
);
GO
IF OBJECT_ID('meta.dq_log') IS NULL
CREATE TABLE meta.dq_log (
    folder        varchar(100) NOT NULL,
    check_name    varchar(200) NOT NULL,
    rows_affected int          NOT NULL,
    pct_affected  decimal(9,4) NULL,
    is_blocking   bit          NOT NULL,
    passed        bit          NOT NULL,
    checked_at    datetime2(6) NOT NULL
);
GO
IF OBJECT_ID('meta.copy_log') IS NULL
CREATE TABLE meta.copy_log (
    folder     varchar(100)  NOT NULL,
    table_name varchar(100)  NOT NULL,
    file_path  varchar(1000) NOT NULL,
    rows_in    int           NULL,
    status     varchar(20)   NOT NULL,
    message    varchar(4000) NULL,
    copied_at  datetime2(6)  NOT NULL
);
GO

------------------------------------------------------------------ stg (all text, exactly the CSV columns)
IF OBJECT_ID('stg.customers') IS NULL
CREATE TABLE stg.customers (
    customer_id varchar(50), first_name varchar(100), last_name varchar(100), email varchar(200),
    phone varchar(50), city varchar(100), region varchar(50), segment varchar(50),
    signup_date varchar(30), marketing_opt_in varchar(10)
);
GO
IF OBJECT_ID('stg.products') IS NULL
CREATE TABLE stg.products (
    product_id varchar(50), product_name varchar(200), category varchar(100), subcategory varchar(100),
    brand varchar(100), unit_cost varchar(30), list_price varchar(30), launch_date varchar(30)
);
GO
IF OBJECT_ID('stg.stores') IS NULL
CREATE TABLE stg.stores (
    store_id varchar(20), store_name varchar(100), channel varchar(20), city varchar(100),
    region varchar(50), open_date varchar(30), floor_area_sqm varchar(20)
);
GO
IF OBJECT_ID('stg.orders') IS NULL
CREATE TABLE stg.orders (
    order_id varchar(20), order_date varchar(30), customer_id varchar(50), store_id varchar(20),
    channel varchar(20), payment_method varchar(50), order_status varchar(20), shipping_fee varchar(30)
);
GO
IF OBJECT_ID('stg.order_lines') IS NULL
CREATE TABLE stg.order_lines (
    order_id varchar(20), line_number varchar(10), product_id varchar(50), quantity varchar(10),
    unit_price varchar(30), discount_pct varchar(10)
);
GO
IF OBJECT_ID('stg.returns') IS NULL
CREATE TABLE stg.returns (
    return_id varchar(20), order_id varchar(20), product_id varchar(50), return_date varchar(30),
    return_reason varchar(100), quantity_returned varchar(10), refund_amount varchar(30)
);
GO
IF OBJECT_ID('stg.sales_targets') IS NULL
CREATE TABLE stg.sales_targets (
    store_id varchar(20), [month] varchar(10), target_amount varchar(30)
);
GO

------------------------------------------------------------------ dw dimensions
IF OBJECT_ID('dw.dim_date') IS NULL
CREATE TABLE dw.dim_date (
    date_key     int         NOT NULL,
    [date]       date        NOT NULL,
    [year]       int         NOT NULL,
    [quarter]    varchar(2)  NOT NULL,
    month_num    int         NOT NULL,
    month_name   varchar(3)  NOT NULL,
    year_month   varchar(7)  NOT NULL,
    week_of_year int         NOT NULL,
    day_name     varchar(3)  NOT NULL,
    is_weekend   bit         NOT NULL
);
GO
IF OBJECT_ID('dw.dim_store') IS NULL
CREATE TABLE dw.dim_store (
    store_sk       bigint IDENTITY,
    store_id       varchar(20)  NOT NULL,
    store_name     varchar(100) NOT NULL,
    channel        varchar(20)  NOT NULL,
    city           varchar(100) NULL,
    region         varchar(50)  NULL,
    open_date      date         NULL,
    floor_area_sqm int          NULL,
    updated_at     datetime2(6) NOT NULL
);
GO
IF OBJECT_ID('dw.dim_product') IS NULL
CREATE TABLE dw.dim_product (
    product_sk   bigint IDENTITY,
    product_id   varchar(50)   NOT NULL,
    product_name varchar(200)  NOT NULL,
    category     varchar(100)  NULL,
    subcategory  varchar(100)  NULL,
    brand        varchar(100)  NULL,
    unit_cost    decimal(10,2) NULL,
    list_price   decimal(10,2) NULL,
    price_band   varchar(10)   NULL,
    launch_date  date          NULL,
    valid_from   date          NOT NULL,
    valid_to     date          NOT NULL,
    is_current   bit           NOT NULL
);
GO
IF OBJECT_ID('dw.dim_customer') IS NULL
CREATE TABLE dw.dim_customer (
    customer_sk      bigint IDENTITY,
    customer_id      varchar(50)  NOT NULL,
    full_name        varchar(200) NOT NULL,
    email            varchar(200) NULL,
    phone            varchar(50)  NULL,
    city             varchar(100) NULL,
    region           varchar(50)  NULL,
    segment          varchar(50)  NULL,
    signup_date      date         NULL,
    marketing_opt_in bit          NOT NULL,
    valid_from       date         NOT NULL,
    valid_to         date         NOT NULL,
    is_current       bit          NOT NULL
);
GO

------------------------------------------------------------------ dw facts
IF OBJECT_ID('dw.fact_sales') IS NULL
CREATE TABLE dw.fact_sales (
    order_id        varchar(20)   NOT NULL,
    line_number     int           NOT NULL,
    date_key        int           NOT NULL,
    order_date      date          NOT NULL,
    customer_sk     bigint        NULL,
    product_sk      bigint        NULL,
    store_sk        bigint        NULL,
    channel         varchar(20)   NULL,
    payment_method  varchar(50)   NULL,
    order_status    varchar(20)   NOT NULL,
    quantity        int           NOT NULL,
    unit_price      decimal(10,2) NOT NULL,
    discount_pct    decimal(4,2)  NOT NULL,
    gross_sales     decimal(14,2) NOT NULL,
    discount_amount decimal(14,2) NOT NULL,
    net_sales       decimal(14,2) NOT NULL,
    cost_amount     decimal(14,2) NULL,
    gross_profit    decimal(14,2) NULL,
    is_returned     bit           NOT NULL,
    loaded_from     varchar(100)  NOT NULL
);
GO
IF OBJECT_ID('dw.fact_returns') IS NULL
CREATE TABLE dw.fact_returns (
    return_id         varchar(20)   NOT NULL,
    order_id          varchar(20)   NOT NULL,
    date_key          int           NULL,
    return_date       date          NULL,
    customer_sk       bigint        NULL,
    product_sk        bigint        NULL,
    store_sk          bigint        NULL,
    return_reason     varchar(100)  NULL,
    quantity_returned int           NULL,
    refund_amount     decimal(10,2) NULL
);
GO
IF OBJECT_ID('dw.fact_sales_target') IS NULL
CREATE TABLE dw.fact_sales_target (
    store_sk      bigint        NOT NULL,
    date_key      int           NOT NULL,
    month_start   date          NOT NULL,
    target_amount decimal(12,2) NOT NULL
);
GO

------------------------------------------------------------------ keys (informational: Fabric Warehouse does not enforce them)
IF NOT EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = 'pk_dim_date')
    ALTER TABLE dw.dim_date ADD CONSTRAINT pk_dim_date PRIMARY KEY NONCLUSTERED (date_key) NOT ENFORCED;
IF NOT EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = 'pk_dim_store')
    ALTER TABLE dw.dim_store ADD CONSTRAINT pk_dim_store PRIMARY KEY NONCLUSTERED (store_sk) NOT ENFORCED;
IF NOT EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = 'pk_dim_product')
    ALTER TABLE dw.dim_product ADD CONSTRAINT pk_dim_product PRIMARY KEY NONCLUSTERED (product_sk) NOT ENFORCED;
IF NOT EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = 'pk_dim_customer')
    ALTER TABLE dw.dim_customer ADD CONSTRAINT pk_dim_customer PRIMARY KEY NONCLUSTERED (customer_sk) NOT ENFORCED;
GO
