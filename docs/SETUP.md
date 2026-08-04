# Setup checklist

## 1. Verify system schemas are enabled

```sql
SELECT schema_name
FROM system.information_schema.schemata
WHERE catalog_name = 'system'
ORDER BY schema_name;
```

You need: **`billing`**, **`compute`**, **`lakeflow`**.

If any are missing, an **account admin** must enable them. Get your metastore ID, then enable:

```bash
databricks unity-catalog metastores list          # find your metastore id
databricks api get /api/2.0/unity-catalog/metastores/<metastore-id>/systemschemas

databricks api post /api/2.0/unity-catalog/metastores/<metastore-id>/systemschemas/billing
databricks api post /api/2.0/unity-catalog/metastores/<metastore-id>/systemschemas/compute
databricks api post /api/2.0/unity-catalog/metastores/<metastore-id>/systemschemas/lakeflow
```

> `billing` is usually enabled by default and cannot be disabled. `compute` and `lakeflow`
> often need enabling. After enabling, allow time for backfill before data appears.

## 2. Confirm you can read them

```sql
SELECT count(*) FROM system.billing.usage               WHERE usage_date >= current_date() - INTERVAL 7 DAYS;
SELECT count(*) FROM system.compute.clusters;
SELECT count(*) FROM system.lakeflow.job_run_timeline   WHERE period_start_time >= current_date() - INTERVAL 7 DAYS;
SELECT count(*) FROM system.lakeflow.job_task_run_timeline WHERE period_start_time >= current_date() - INTERVAL 7 DAYS;
```

All four must return rows. If you get `INSUFFICIENT_PERMISSIONS`, ask a metastore admin for
`SELECT` on the system schemas.

## 3. Find your workspace_id

From the workspace URL:
- Azure: `https://adb-<WORKSPACE_ID>.<n>.azuredatabricks.net`
- AWS/GCP: check **Settings → Workspace details**, or:

```sql
-- workspaces that have all-purpose spend in the last 28 days
SELECT workspace_id,
       count(DISTINCT usage_metadata.cluster_id) AS all_purpose_clusters,
       ROUND(SUM(usage_quantity), 0)             AS dbus
FROM system.billing.usage
WHERE billing_origin_product = 'ALL_PURPOSE'
  AND usage_unit = 'DBU'
  AND usage_date >= current_date() - INTERVAL 28 DAYS
GROUP BY workspace_id
ORDER BY dbus DESC;
```

Run the dashboard once per workspace_id you want to analyze.

## 4. Import the dashboard

**UI:** Dashboards → Create dashboard → ⋮ → **Import dashboard from file** →
select `dashboard/all_purpose_to_serverless.lvdash.json` → pick a SQL warehouse →
set the `workspace_id` parameter.

**CLI:**
```bash
WAREHOUSE_ID=<your_warehouse_id>
PARENT=/Users/<you>@company.com

DASH=$(cat dashboard/all_purpose_to_serverless.lvdash.json)
databricks api post /api/2.0/lakeview/dashboards --json "$(jq -n \
  --arg n "All-Purpose to Serverless Jobs Migration" \
  --arg w "$WAREHOUSE_ID" --arg p "$PARENT" --arg d "$DASH" \
  '{display_name:$n, warehouse_id:$w, parent_path:$p, serialized_dashboard:$d}')"

# then publish (use the dashboard_id returned above)
databricks api post /api/2.0/lakeview/dashboards/<dashboard_id>/published \
  --json "{\"warehouse_id\":\"$WAREHOUSE_ID\"}"
```

## 5. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `cluster_name` / `dbr_version` all NULL | The target workspace has billing rows but no `system.compute.clusters` rows. Both tables cover all workspaces in the account, but billing/pricing are **global** (all regions) while `compute`/`lakeflow` are **regional** (same cloud region as your metastore). Query from a workspace in the **same region** as the target, and keep the `workspace_id` join (cluster IDs aren't globally unique). |
| Empty tables on a page | Confirm the widget uses table spec `version: 2`. `version: 1` with extra column attributes renders blank. |
| `TABLE_OR_VIEW_NOT_FOUND: system.lakeflow...` | Schema not enabled — see step 1. |
| `INSUFFICIENT_PERMISSIONS` | Need `SELECT` on the system schema — see step 2. |
| No rows anywhere | No all-purpose usage in the last 28 days for that workspace, or the window predates system-table backfill. |
| Costs look wrong | These are **list** prices from `system.billing.list_prices`, not your negotiated rate. |
