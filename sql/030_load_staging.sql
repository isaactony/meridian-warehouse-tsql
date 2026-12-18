-- Loading raw files into stg with COPY INTO.
-- The files sit in the lh_landing lakehouse. Its OneLake address is kept in meta.config (landing_root),
-- so the same procedures work in any workspace without editing the code.

-- Copies every file that matches @file_pattern in one landing folder into one stg table.
-- A folder does not always have every file (products only arrive on days when a product changed).
-- A pattern that matches nothing loads 0 rows without an error, so that is logged as 'No file',
-- and any other COPY error is logged as 'Failed' and raised so the load stops.
CREATE OR ALTER PROCEDURE stg.usp_copy_file
    @folder       varchar(100),
    @table_name   varchar(100),
    @file_pattern varchar(200)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @root varchar(1000) = (SELECT MAX(config_value) FROM meta.config WHERE config_key = 'landing_root');
    IF @root IS NULL
        THROW 50010, 'meta.config has no landing_root. Run the deploy script first.', 1;

    DECLARE @path varchar(1000) = @root + '/' + @folder + '/' + @file_pattern;
    DECLARE @copy nvarchar(4000) =
        N'COPY INTO stg.' + QUOTENAME(@table_name) + N' FROM ''' + @path + N''''
      + N' WITH (FILE_TYPE = ''CSV'', FIRSTROW = 2, ENCODING = ''UTF8'')';
    DECLARE @count nvarchar(400) = N'SELECT @n = COUNT(*) FROM stg.' + QUOTENAME(@table_name);
    DECLARE @rows int = 0;

    BEGIN TRY
        EXEC sp_executesql @copy;
        EXEC sp_executesql @count, N'@n int OUTPUT', @n = @rows OUTPUT;
        INSERT INTO meta.copy_log (folder, table_name, file_path, rows_in, status, message, copied_at)
        VALUES (@folder, @table_name, @path, @rows, CASE WHEN @rows = 0 THEN 'No file' ELSE 'Loaded' END, NULL, SYSUTCDATETIME());
    END TRY
    BEGIN CATCH
        INSERT INTO meta.copy_log (folder, table_name, file_path, rows_in, status, message, copied_at)
        VALUES (@folder, @table_name, @path, 0, 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSUTCDATETIME());
        THROW;
    END CATCH
END;
GO

-- Empties stg and loads one landing folder: 'raw' for the history, or 'incoming/2026-01-01' for one day.
CREATE OR ALTER PROCEDURE stg.usp_load_folder
    @folder varchar(100)
AS
BEGIN
    SET NOCOUNT ON;

    TRUNCATE TABLE stg.customers;
    TRUNCATE TABLE stg.products;
    TRUNCATE TABLE stg.stores;
    TRUNCATE TABLE stg.orders;
    TRUNCATE TABLE stg.order_lines;
    TRUNCATE TABLE stg.returns;
    TRUNCATE TABLE stg.sales_targets;

    -- 'orders*.csv' matches orders_2023.csv in raw and orders.csv in a daily folder, but not order_lines.csv
    EXEC stg.usp_copy_file @folder, 'customers',     'customers*.csv';
    EXEC stg.usp_copy_file @folder, 'products',      'products*.csv';
    EXEC stg.usp_copy_file @folder, 'stores',        'stores*.csv';
    EXEC stg.usp_copy_file @folder, 'orders',        'orders*.csv';
    EXEC stg.usp_copy_file @folder, 'order_lines',   'order_lines*.csv';
    EXEC stg.usp_copy_file @folder, 'returns',       'returns*.csv';
    EXEC stg.usp_copy_file @folder, 'sales_targets', 'sales_targets*.csv';
END;
GO
