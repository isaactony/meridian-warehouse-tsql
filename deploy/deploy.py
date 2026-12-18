"""
Deploy wh_meridian from this repository into a Fabric workspace.

Run it from any Fabric notebook (Python or PySpark) in a workspace you can edit:

    import requests
    exec(requests.get("https://raw.githubusercontent.com/isaactony/meridian-warehouse-tsql/main/deploy/deploy.py").text)
    deploy(load=True)

What it does, in order:
  1. creates the workspace "Meridian Warehouse (T-SQL)" on the same capacity as the notebook, if missing
  2. creates the lakehouse lh_landing (file landing zone) and the warehouse wh_meridian, if missing
  3. uploads data/raw and data/incoming/<day> from GitHub into lh_landing/Files
  4. runs every file in sql/ in name order, batch by batch (batches are split on GO lines)
  5. writes meta.config (where the files are, the data-quality limit) and meta.incoming_folder
  6. creates or updates the pipeline pl_daily_load (a Stored procedure activity)
  7. with load=True, loads the history (raw) and then every pending daily folder

Nothing here holds a secret. The notebook's own identity signs every call, through notebookutils.
"""
import re
import struct
import time

REPO = "isaactony/meridian-warehouse-tsql"
WORKSPACE_NAME = "Meridian Warehouse (T-SQL)"
LAKEHOUSE = "lh_landing"
WAREHOUSE = "wh_meridian"
RAW_FILES = ["customers.csv", "products.csv", "stores.csv", "orders_2023.csv", "orders_2024.csv",
             "orders_2025.csv", "order_lines.csv", "returns.csv", "sales_targets.csv"]
MAX_ORPHAN_PCT = "5"

_GO = re.compile(r"^\s*GO\s*;?\s*$", re.IGNORECASE | re.MULTILINE)


def split_batches(sql_text):
    """Split a T-SQL script into batches on lines that hold only GO, the way SSMS and sqlcmd do."""
    return [b.strip() for b in _GO.split(sql_text) if b.strip() and not _only_comments(b)]


def _only_comments(batch):
    lines = [ln.strip() for ln in batch.strip().splitlines()]
    return all(not ln or ln.startswith("--") for ln in lines)


# ------------------------------------------------------------------ GitHub
def _gh(path, ref):
    import requests
    r = requests.get(f"https://api.github.com/repos/{REPO}/contents/{path}?ref={ref}", timeout=60)
    r.raise_for_status()
    return r.json()


def _raw(path, ref):
    import requests
    r = requests.get(f"https://raw.githubusercontent.com/{REPO}/{ref}/{path}", timeout=120)
    r.raise_for_status()
    return r.content.decode("utf-8")


def sql_files(ref="main"):
    """The deployable scripts: every .sql directly under sql/, in name order (demo/ is left out)."""
    names = sorted(i["name"] for i in _gh("sql", ref) if i["type"] == "file" and i["name"].endswith(".sql"))
    return [(n, _raw(f"sql/{n}", ref)) for n in names]


# ------------------------------------------------------------------ Fabric items
def _client():
    import sempy.fabric as fabric
    return fabric, fabric.FabricRestClient()


def _wait(client, response):
    """Follow a long-running create (HTTP 202) until it finishes."""
    if response.status_code != 202:
        response.raise_for_status()
        return
    import requests
    url = response.headers["Location"]
    token = notebookutils.credentials.getToken("pbi")  # noqa: F821 (exists inside Fabric)
    for _ in range(100):
        time.sleep(3)
        state = requests.get(url, headers={"Authorization": f"Bearer {token}"}).json()
        if state.get("status") in ("Succeeded", "Failed"):
            if state["status"] == "Failed":
                raise RuntimeError(state.get("error"))
            return


def ensure_workspace(client, fabric):
    for ws in client.get("/v1/workspaces").json()["value"]:
        if ws["displayName"] == WORKSPACE_NAME:
            return ws["id"]
    capacity = client.get(f"/v1/workspaces/{fabric.get_workspace_id()}").json()["capacityId"]
    body = {"displayName": WORKSPACE_NAME, "capacityId": capacity,
            "description": "Meridian Retail star schema built in a Fabric Warehouse with T-SQL"}
    return client.post("/v1/workspaces", json=body).json()["id"]


def ensure_item(client, ws, kind, name):
    def find():
        items = client.get(f"/v1/workspaces/{ws}/items?type={kind}").json()["value"]
        return next((i["id"] for i in items if i["displayName"] == name), None)

    item_id = find()
    if item_id:
        return item_id
    path = {"Lakehouse": "lakehouses", "Warehouse": "warehouses"}[kind]
    _wait(client, client.post(f"/v1/workspaces/{ws}/{path}", json={"displayName": name}))
    for _ in range(30):
        item_id = find()
        if item_id:
            return item_id
        time.sleep(3)
    raise RuntimeError(f"{kind} {name} was not created")


# ------------------------------------------------------------------ files
def upload_landing_files(ws, lh, ref="main"):
    """Copy the source CSVs into lh_landing/Files. Returns the daily folder names."""
    root = f"abfss://{ws}@onelake.dfs.fabric.microsoft.com/{lh}/Files"
    for name in RAW_FILES:
        notebookutils.fs.put(f"{root}/raw/{name}", _raw(f"data/raw/{name}", ref), True)  # noqa: F821
    days = sorted(i["name"] for i in _gh("data/incoming", ref) if i["type"] == "dir")
    for day in days:
        for f in _gh(f"data/incoming/{day}", ref):
            if f["name"].endswith(".csv"):
                notebookutils.fs.put(f"{root}/incoming/{day}/{f['name']}",  # noqa: F821
                                     _raw(f"data/incoming/{day}/{f['name']}", ref), True)
    return days


# ------------------------------------------------------------------ SQL
def connect(server, database=WAREHOUSE):
    """Open a pyodbc connection to the warehouse, signed in with the notebook's Entra token."""
    import pyodbc
    token = notebookutils.credentials.getToken("https://database.windows.net/").encode("utf-16-le")  # noqa: F821
    packed = struct.pack(f"<I{len(token)}s", len(token), token)
    conn = pyodbc.connect(
        f"Driver={{ODBC Driver 18 for SQL Server}};Server={server};Database={database};Encrypt=yes;",
        attrs_before={1256: packed},  # SQL_COPT_SS_ACCESS_TOKEN
        autocommit=True,
    )
    conn.timeout = 0
    return conn


def run_script(conn, name, text):
    cur = conn.cursor()
    batches = split_batches(text)
    for i, batch in enumerate(batches, 1):
        try:
            cur.execute(batch)
            while cur.nextset():
                pass
        except Exception as exc:
            first = batch.splitlines()[0][:100]
            raise RuntimeError(f"{name} batch {i} ({first}) failed: {exc}") from exc
    print(f"  {name}: {len(batches)} batches")


def set_config(conn, values):
    cur = conn.cursor()
    for key, value in values.items():
        cur.execute("DELETE FROM meta.config WHERE config_key = ?", key)
        cur.execute("INSERT INTO meta.config (config_key, config_value) VALUES (?, ?)", key, value)


def query(conn, sql):
    cur = conn.cursor()
    cur.execute(sql)
    cols = [c[0] for c in cur.description]
    return [dict(zip(cols, row)) for row in cur.fetchall()]


# ------------------------------------------------------------------ pipeline
PIPELINE = "pl_daily_load"


def pipeline_definition(ws, wh, server):
    """A Data Pipeline with one Stored procedure activity that runs dw.usp_run_pending on wh_meridian."""
    return {"properties": {
        "description": "Loads every daily folder in lh_landing that has not been loaded yet",
        "activities": [{
            "name": "Load pending daily files",
            "type": "SqlServerStoredProcedure",
            "dependsOn": [],
            "policy": {"timeout": "0.01:00:00", "retry": 1, "retryIntervalInSeconds": 60,
                       "secureOutput": False, "secureInput": False},
            "linkedService": {
                "name": WAREHOUSE,
                "properties": {
                    "annotations": [],
                    "type": "DataWarehouse",
                    "typeProperties": {"endpoint": server, "artifactId": wh, "workspaceId": ws},
                },
            },
            "typeProperties": {"storedProcedureName": "[dw].[usp_run_pending]"},
        }],
    }}


def ensure_pipeline(client, ws, wh, server):
    import base64
    import json
    payload = base64.b64encode(json.dumps(pipeline_definition(ws, wh, server)).encode()).decode()
    definition = {"parts": [{"path": "pipeline-content.json", "payload": payload, "payloadType": "InlineBase64"}]}
    items = client.get(f"/v1/workspaces/{ws}/items?type=DataPipeline").json()["value"]
    existing = next((i["id"] for i in items if i["displayName"] == PIPELINE), None)
    if existing:
        _wait(client, client.post(f"/v1/workspaces/{ws}/items/{existing}/updateDefinition",
                                  json={"definition": definition}))
        return existing
    _wait(client, client.post(f"/v1/workspaces/{ws}/items",
                              json={"displayName": PIPELINE, "type": "DataPipeline", "definition": definition}))
    items = client.get(f"/v1/workspaces/{ws}/items?type=DataPipeline").json()["value"]
    return next(i["id"] for i in items if i["displayName"] == PIPELINE)


def run_pipeline(client, ws, pipeline_id, timeout_s=900):
    """Start the pipeline and wait for it to finish. Returns the final job status."""
    r = client.post(f"/v1/workspaces/{ws}/items/{pipeline_id}/jobs/instances?jobType=Pipeline")
    url = r.headers["Location"]
    url = url[url.index("/v1/"):]
    for _ in range(timeout_s // 10):
        time.sleep(10)
        job = client.get(url).json()
        if job.get("status") in ("Completed", "Failed", "Cancelled", "Deduped"):
            return job
    return job


# ------------------------------------------------------------------ entry point
def deploy(load=False, ref="main", upload=True):
    fabric, client = _client()
    ws = ensure_workspace(client, fabric)
    lh = ensure_item(client, ws, "Lakehouse", LAKEHOUSE)
    wh = ensure_item(client, ws, "Warehouse", WAREHOUSE)
    server = client.get(f"/v1/workspaces/{ws}/warehouses/{wh}").json()["properties"]["connectionString"]
    print(f"workspace {ws}\nlakehouse {lh}\nwarehouse {wh}\nserver    {server}")

    if upload:
        days = upload_landing_files(ws, lh, ref)
        print(f"uploaded raw files and {len(days)} daily folders")
    else:
        days = sorted(i["name"] for i in _gh("data/incoming", ref) if i["type"] == "dir")

    conn = connect(server)
    for name, text in sql_files(ref):
        run_script(conn, name, text)
    set_config(conn, {
        "landing_root": f"https://onelake.dfs.fabric.microsoft.com/{ws}/{lh}/Files",
        "max_orphan_pct": MAX_ORPHAN_PCT,
    })

    if days:
        cur = conn.cursor()
        cur.execute("DELETE FROM meta.incoming_folder")
        for day in days:
            cur.execute("INSERT INTO meta.incoming_folder (folder_day) VALUES (?)", day)

    pipeline_id = ensure_pipeline(client, ws, wh, server)
    print(f"pipeline  {pipeline_id}")

    if load:
        t = time.time()
        conn.cursor().execute("EXEC dw.usp_run_load @folder = 'raw'")
        print(f"history load: {time.time() - t:.1f}s")
        t = time.time()
        conn.cursor().execute("EXEC dw.usp_run_pending")
        print(f"daily loads: {time.time() - t:.1f}s")
        for row in query(conn, "SELECT * FROM rpt.v_load_runs ORDER BY run_id"):
            print(row)
    return {"workspace": ws, "lakehouse": lh, "warehouse": wh, "server": server, "pipeline": pipeline_id,
            "conn": conn, "client": client}
