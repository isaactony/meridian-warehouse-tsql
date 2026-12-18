-- Data-quality checks and the procedure that runs a whole load.

-- Records what the cleaning views threw away or flagged, and fails the load when orphan orders
-- go above max_orphan_pct (kept in meta.config so each environment can set its own limit).
CREATE OR ALTER PROCEDURE meta.usp_check_quality
    @folder varchar(100)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @now datetime2(6) = SYSUTCDATETIME();
    DECLARE @max_orphan_pct decimal(9,4) =
        COALESCE((SELECT TRY_CAST(MAX(config_value) AS decimal(9,4)) FROM meta.config WHERE config_key = 'max_orphan_pct'), 5);
    DECLARE @orders int = (SELECT COUNT(*) FROM stg.v_orders);
    DECLARE @orphans int = (SELECT COUNT(*) FROM stg.v_orders WHERE is_orphan = 1);
    DECLARE @orphan_pct decimal(9,4) = CASE WHEN @orders = 0 THEN 0 ELSE 100.0 * @orphans / @orders END;

    INSERT INTO meta.dq_log (folder, check_name, rows_affected, pct_affected, is_blocking, passed, checked_at)
    SELECT @folder, check_name, rows_affected, NULL, 0, 1, @now
    FROM (
        SELECT 'customers: duplicate rows removed' AS check_name,
               (SELECT COUNT(*) FROM stg.customers) - (SELECT COUNT(*) FROM stg.v_customers) AS rows_affected
        UNION ALL SELECT 'customers: region not recognised',
               (SELECT COUNT(*) FROM stg.v_customers WHERE region = 'Unknown')
        UNION ALL SELECT 'customers: blank email',
               (SELECT COUNT(*) FROM stg.v_customers WHERE email IS NULL)
        UNION ALL SELECT 'products: price could not be read',
               (SELECT COUNT(*) FROM stg.v_products WHERE list_price IS NULL OR unit_cost IS NULL)
        UNION ALL SELECT 'orders: duplicate rows removed',
               (SELECT COUNT(*) FROM stg.orders) - @orders
        UNION ALL SELECT 'orders: date could not be read',
               (SELECT COUNT(*) FROM stg.v_orders WHERE order_date IS NULL)
        UNION ALL SELECT 'order lines: dropped (duplicate or quantity <= 0)',
               (SELECT COUNT(*) FROM stg.order_lines) - (SELECT COUNT(*) FROM stg.v_order_lines)
    ) AS checks;

    INSERT INTO meta.dq_log (folder, check_name, rows_affected, pct_affected, is_blocking, passed, checked_at)
    VALUES (@folder, 'orders: orphan customer ids', @orphans, @orphan_pct, 1,
            CASE WHEN @orphan_pct <= @max_orphan_pct THEN 1 ELSE 0 END, @now);

    IF @orphan_pct > @max_orphan_pct
    BEGIN
        DECLARE @msg nvarchar(400) = CONCAT('Data-quality gate failed: ', @orphan_pct, '% orphan orders is above the limit of ',
                                            @max_orphan_pct, '%');
        THROW 50020, @msg, 1;
    END
END;
GO

-- Loads one landing folder end to end.
--   EXEC dw.usp_run_load @folder = 'raw';                                       -- the history, once
--   EXEC dw.usp_run_load @folder = 'incoming/2026-01-01', @load_date = '2026-01-01';   -- a daily file
--
-- Staging and the quality gate run first. If the gate passes, every dimension and fact change happens in
-- one transaction, so a failure halfway leaves the star schema exactly as it was. Either way the outcome
-- is written to meta.etl_run_log, and the error is raised again so the calling pipeline fails too.
CREATE OR ALTER PROCEDURE dw.usp_run_load
    @folder    varchar(100),
    @load_date date = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @started datetime2(6) = SYSUTCDATETIME();
    -- the history load opens every first version at 1900-01-01 so all past orders find a match
    DECLARE @effective date = COALESCE(@load_date, '1900-01-01');
    DECLARE @staged int, @before int, @after int, @updated int;

    IF EXISTS (SELECT 1 FROM meta.load_history WHERE folder = @folder)
    BEGIN
        INSERT INTO meta.etl_run_log (folder, started_at, ended_at, status, message)
        VALUES (@folder, @started, SYSUTCDATETIME(), 'Skipped', 'Folder was already loaded');
        RETURN;
    END

    BEGIN TRY
        EXEC stg.usp_load_folder @folder;
        SET @staged = (SELECT COUNT(*) FROM stg.v_orders);
        EXEC meta.usp_check_quality @folder;

        SET @before = (SELECT COUNT(*) FROM dw.fact_sales);
        SET @updated = (SELECT COUNT(*) FROM dw.fact_sales AS f JOIN stg.v_orders AS o ON o.order_id = f.order_id
                        WHERE o.order_status <> f.order_status);

        BEGIN TRANSACTION;
            EXEC dw.usp_load_dim_date;
            EXEC dw.usp_load_dim_store;
            EXEC dw.usp_load_dim_product  @effective_date = @effective;
            EXEC dw.usp_load_dim_customer @effective_date = @effective;
            EXEC dw.usp_load_fact_sales   @folder = @folder;
            EXEC dw.usp_load_fact_returns;
            EXEC dw.usp_load_fact_sales_target;
            INSERT INTO meta.load_history (folder, load_date, loaded_at) VALUES (@folder, @load_date, SYSUTCDATETIME());
        COMMIT TRANSACTION;

        SET @after = (SELECT COUNT(*) FROM dw.fact_sales);
        INSERT INTO meta.etl_run_log (folder, started_at, ended_at, status, staged_orders, fact_rows_added,
                                      fact_rows_updated, message)
        VALUES (@folder, @started, SYSUTCDATETIME(), 'Succeeded', @staged, @after - @before, @updated, NULL);
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        DECLARE @err nvarchar(4000) = ERROR_MESSAGE();
        INSERT INTO meta.etl_run_log (folder, started_at, ended_at, status, staged_orders, message)
        VALUES (@folder, @started, SYSUTCDATETIME(), 'Failed', @staged, LEFT(@err, 4000));
        THROW;
    END CATCH
END;
GO

-- Loads every daily folder under incoming/ that has not been loaded yet, oldest first.
-- The folder names come from meta.incoming_folder, which the deploy script fills from the files it uploads.
CREATE OR ALTER PROCEDURE dw.usp_run_pending
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @day varchar(20), @folder varchar(100), @load_date date;

    WHILE 1 = 1
    BEGIN
        -- the oldest folder not loaded yet. A successful load adds it to meta.load_history, which moves
        -- the loop on, and a failed load raises an error, which stops it.
        -- (Fabric Warehouse refuses a query that reads a variable while assigning one, so the
        -- condition here deliberately uses only tables.)
        SET @day = (SELECT MIN(i.folder_day)
                    FROM meta.incoming_folder AS i
                    WHERE NOT EXISTS (SELECT 1 FROM meta.load_history AS h WHERE h.folder = 'incoming/' + i.folder_day));
        IF @day IS NULL BREAK;
        SET @folder = 'incoming/' + @day;
        SET @load_date = TRY_CONVERT(date, @day, 23);
        EXEC dw.usp_run_load @folder = @folder, @load_date = @load_date;
    END
END;
GO
