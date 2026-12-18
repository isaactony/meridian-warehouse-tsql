"""Static checks on the T-SQL, so mistakes that Fabric Warehouse would reject are caught in CI."""
import os
import re
import sys

import pytest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "deploy"))
from deploy import split_batches  # noqa: E402

SQL_DIR = os.path.join(ROOT, "sql")
FILES = sorted(f for f in os.listdir(SQL_DIR) if f.endswith(".sql"))
SCHEMAS = {"stg", "dw", "rpt", "meta"}


def read(name):
    with open(os.path.join(SQL_DIR, name), encoding="utf-8") as f:
        return f.read()


def code_only(text):
    """The script without -- comments and string literals, so keyword checks only look at code."""
    text = re.sub(r"--[^\n]*", "", text)
    return re.sub(r"'[^']*'", "''", text)


def test_files_are_numbered_in_deploy_order():
    assert FILES, "no SQL files found"
    assert all(re.match(r"^\d{3}_[a-z_]+\.sql$", f) for f in FILES), FILES


def test_split_batches_on_go_lines():
    script = "SELECT 1;\nGO\n-- only a comment\nGO\nSELECT 2\n  go  \nSELECT 'GO'"
    assert split_batches(script) == ["SELECT 1;", "SELECT 2", "SELECT 'GO'"]


@pytest.mark.parametrize("name", FILES)
def test_every_object_lives_in_a_project_schema(name):
    pattern = r"CREATE\s+(?:OR\s+ALTER\s+)?(?:TABLE|VIEW|PROCEDURE|FUNCTION)\s+([A-Za-z_]+)\.([A-Za-z_]+)"
    for schema, obj in re.findall(pattern, code_only(read(name)), re.IGNORECASE):
        assert schema in SCHEMAS, f"{name}: {schema}.{obj} is outside {SCHEMAS}"


@pytest.mark.parametrize("name", FILES)
def test_no_features_fabric_warehouse_rejects(name):
    code = code_only(read(name)).upper()
    # column types the warehouse does not support, triggers, and table variables
    for bad in (r"\bDATETIME\b", r"\bSMALLDATETIME\b", r"\bMONEY\b", r"\bTEXT\b", r"\bNTEXT\b", r"\bIMAGE\b",
                r"CREATE\s+TRIGGER", r"DECLARE\s+@\w+\s+TABLE"):
        assert not re.search(bad, code), f"{name} uses {bad}"


@pytest.mark.parametrize("name", FILES)
def test_table_columns_do_not_use_nvarchar(name):
    # nvarchar is fine for variables, but the warehouse stores text columns as varchar
    for body in re.findall(r"CREATE TABLE [^(]+\((.*?)\n\);", read(name), re.S):
        assert "nvarchar" not in body.lower(), name


@pytest.mark.parametrize("name", FILES)
def test_every_batch_is_rerunnable(name):
    for batch in split_batches(read(name)):
        code = code_only(batch)
        for match in re.finditer(r"\bCREATE\s+(VIEW|PROCEDURE|FUNCTION|TABLE|SCHEMA)\b", code, re.I):
            kind = match.group(1).upper()
            before = code[:match.start()]
            if kind in ("VIEW", "PROCEDURE", "FUNCTION"):
                continue  # these must be CREATE OR ALTER, checked below
            assert re.search(r"IF\s+(NOT\s+EXISTS|OBJECT_ID)", before, re.I) or "EXEC (" in before, \
                f"{name}: CREATE {kind} is not guarded:\n{batch[:200]}"
        assert not re.search(r"\bCREATE\s+(VIEW|PROCEDURE|FUNCTION)\b", code, re.I), \
            f"{name}: use CREATE OR ALTER so the script can run again"


def test_run_load_wraps_star_schema_changes_in_one_transaction():
    text = code_only(read("060_quality_and_orchestration.sql"))
    body = text[text.index("PROCEDURE dw.usp_run_load"):]
    begin, commit = body.index("BEGIN TRANSACTION"), body.index("COMMIT TRANSACTION")
    for proc in ("usp_load_dim_customer", "usp_load_dim_product", "usp_load_fact_sales"):
        assert begin < body.index(proc) < commit, proc
    assert "ROLLBACK TRANSACTION" in body and "THROW" in body


@pytest.mark.parametrize("name", FILES)
def test_no_variable_assigned_from_a_query_that_reads_a_variable(name):
    # Fabric Warehouse fails these with error 16546 ("Queries referencing variables are not supported
    # in distributed processing mode"): SET @a = (SELECT ... WHERE x = @b) or SELECT @a = ... WHERE x = @b
    code = code_only(read(name))
    for m in re.finditer(r"SET\s+@\w+\s*=\s*\((\s*SELECT\b.*?)\);", code, re.I | re.S):
        assert "@" not in m.group(1), f"{name}: {m.group(0)[:120]}"
    for m in re.finditer(r"SELECT\s+@\w+\s*=([^;]*?\bFROM\b[^;]*)", code, re.I | re.S):
        assert "@" not in m.group(1), f"{name}: {m.group(0)[:120]}"
