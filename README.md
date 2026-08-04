# All-Purpose → Serverless Jobs Migration Inventory

A ready-to-run Databricks dashboard and SQL pack that answers one question:

> **Which of my always-on all-purpose cluster workloads should I move to serverless jobs first?**

It inventories every job/notebook running on all-purpose (interactive) clusters, flags which are
triggered externally (e.g. **Azure Data Factory**), measures runs and duration, attributes **cost at
the cluster level**, estimates **idle waste**, and scores each cluster for **serverless readiness**.

**Everything here runs on your own `system.*` tables. No Databricks-internal data, no vendor access
required.**

---

## Why this exists

Always-on all-purpose clusters are usually the most expensive and least efficient compute in a
Databricks account: you pay for uptime, not for work done. Serverless jobs bill only for what runs.
But before migrating you need to know *what's actually running there*, *what triggers it*, and
*what will break*. This repo produces that inventory from system tables in a few minutes.

## What you get

| Page | Answers |
|---|---|
| **Overview** | Total billed DBUs and $, active hours, spend by DBR generation, trigger mix, and a "spend vs idle" scatter to spot targets |
| **Clusters** | Per-cluster cost, idle proxy, DBR version, VM types, auto-termination, security mode, init scripts |
| **Workloads** | Every notebook/job task on all-purpose clusters: runs, avg/total duration, ADF-vs-scheduled, success rate |
| **Serverless readiness** | Blocker scoring per cluster (init scripts, GPU/ML runtime, non-UC security mode, instance pools) |

---

## Requirements

1. **Unity Catalog** enabled.
2. **System schemas enabled** — `billing`, `compute`, `lakeflow`. Check what's on:
   ```sql
   SELECT schema_name FROM system.information_schema.schemata WHERE catalog_name = 'system';
   ```
   An account admin can enable missing ones (see [docs](https://docs.databricks.com/admin/system-tables/)):
   ```bash
   databricks api post /api/2.0/unity-catalog/metastores/<metastore-id>/systemschemas/lakeflow
   databricks api post /api/2.0/unity-catalog/metastores/<metastore-id>/systemschemas/compute
   databricks api post /api/2.0/unity-catalog/metastores/<metastore-id>/systemschemas/billing
   ```
3. **Grants** — you need `SELECT` on those system schemas.
4. A **SQL warehouse** to run the dashboard.

> **All of these tables cover every workspace in your account** — they each have a `workspace_id`
> column, and none are limited to the workspace you happen to be querying from.
>
> The difference that matters is **global vs regional scope**
> ([docs](https://docs.databricks.com/aws/en/admin/system-tables/)):
> billable usage and pricing are **global** tables (all regions), while `compute` and `lakeflow` are
> **regional** — they only contain workspaces "deployed within the same cloud region" as the
> metastore you're querying from. So a multi-region account will see workspaces in
> `system.billing.usage` that have no matching rows in `system.compute.clusters`.
>
> Every query is therefore scoped by a `:workspace_id` parameter and joins on `workspace_id`.
> Run it once per workspace you care about, from a workspace **in the same region** as the target —
> otherwise cluster config columns come back NULL.

---

## Setup — Option A: import the dashboard (recommended)

1. Download [`dashboard/all_purpose_to_serverless.lvdash.json`](dashboard/all_purpose_to_serverless.lvdash.json).
2. In your Databricks workspace: **Dashboards → Create dashboard → ⋮ (kebab menu) → Import dashboard from file**.
3. Pick the file, then choose a **SQL warehouse** when prompted.
4. Set the **`workspace_id`** parameter to the workspace you want to analyze. Find it in your
   workspace URL (`adb-<workspace_id>.<n>.azuredatabricks.net`) or run:
   ```sql
   SELECT current_metastore(), current_catalog();
   SELECT DISTINCT workspace_id FROM system.billing.usage ORDER BY workspace_id;
   ```
5. Click through the four pages.

### Or import via CLI

```bash
databricks api post /api/2.0/lakeview/dashboards --json "$(jq -n \
  --arg name "All-Purpose to Serverless Jobs Migration" \
  --arg wh   "<your_warehouse_id>" \
  --arg path "/Users/<you>@company.com" \
  --rawfile dash dashboard/all_purpose_to_serverless.lvdash.json \
  '{display_name:$name, warehouse_id:$wh, parent_path:$path, serialized_dashboard:$dash}')"
```

Then publish it:
```bash
databricks api post /api/2.0/lakeview/dashboards/<dashboard_id>/published \
  --json '{"warehouse_id":"<your_warehouse_id>"}'
```

## Setup — Option B: just run the SQL

The four files in [`sql/`](sql/) are standalone. Replace `:workspace_id` with your workspace ID
(or pass it as a query parameter) and run them in a SQL editor or notebook.

| File | Purpose |
|---|---|
| [`01_cluster_cost_and_idle.sql`](sql/01_cluster_cost_and_idle.sql) | Billed DBUs + $ per cluster, active hours, idle proxy, config |
| [`02_workload_inventory.sql`](sql/02_workload_inventory.sql) | Notebook/job inventory with runs, duration, ADF flag |
| [`03_trigger_mix.sql`](sql/03_trigger_mix.sql) | ADF/API vs scheduled vs manual breakdown |
| [`04_serverless_blockers.sql`](sql/04_serverless_blockers.sql) | Per-cluster blocker scoring |

---

## How to read the results

See [`docs/INTERPRETING_RESULTS.md`](docs/INTERPRETING_RESULTS.md) for the full guide. The short version:

**Quickest wins** — high `billed_dbus`, high `dbus_per_active_hour` (idle waste), `blocker_count = 0`,
and work arriving as **`CRON` + `JOB_RUN`**. A job definition already exists, so you only change its
compute to serverless. No orchestrator changes.

**Biggest prize, but more work** — the same cost/idle profile with a high share of
**`ONETIME` + `SUBMIT_RUN`** (externally triggered: ADF, Airflow, custom API). These usually hold the
most spend, but they have *no persistent job definition*, so each needs a Lakeflow job created and the
orchestrator repointed. See the ADF section below.

**Also weigh:** `runtime_generation` = LEGACY/OLD — an EOL runtime is both a support risk and a reason
to move (you get a current runtime for free).

**Defer / handle specially:** interactive-heavy clusters (few job runs, mostly ad-hoc analysis),
GPU/ML-runtime clusters, and anything with `not_uc_ready = true`.

## How ADF is detected

Azure Data Factory submits work through the Jobs REST API as **one-time submit runs**, so it appears
in `system.lakeflow.job_run_timeline` as:

```sql
trigger_type = 'ONETIME' AND run_type = 'SUBMIT_RUN'
```

ADF also creates a **new ephemeral `job_id` for every submission**, so its `job_per_run_ratio`
(in `03_trigger_mix.sql`) sits at ~1.0 — a reliable fingerprint that distinguishes it from
scheduled jobs, which reuse a stable `job_id`. Note this pattern also captures other API submitters
(Airflow, custom REST clients); use `run_name` to tell them apart if needed.

## Migrating ADF-triggered workloads (this is not a drop-in change)

ADF's **Databricks Notebook activity** defines the cluster in the **ADF linked service** — an existing
all-purpose cluster or a job-cluster spec ADF creates. **It cannot target serverless.** Moving these
workloads is therefore a two-part change:

1. **Wrap the workload in a Databricks (Lakeflow) job** with serverless as its compute. Today's ADF
   submit-runs are ephemeral and have no persistent job definition — that's exactly why they mint a new
   `job_id` per run.
2. **Repoint the ADF pipeline** from the Notebook activity to the **Azure Databricks Job activity**
   (`type: "DatabricksJob"`), which takes a **required `jobId`** and runs whatever compute the job
   defines, including serverless. Choose **Serverless** in the linked service instead of naming a
   cluster. ([MS Learn](https://learn.microsoft.com/en-us/azure/data-factory/transform-data-databricks-job))

Planning implications:

- **Effort scales with ADF activities, not clusters.** Each activity pointing at an all-purpose cluster
  needs an edit plus a job to wrap it. At hundreds of activities, this is the dominant cost of the
  migration — the Databricks-side change is trivial by comparison.
- **Some orchestration moves into Databricks.** Multi-step notebook chains are an opportunity to
  collapse into one multi-task Lakeflow job, so ADF calls a single activity. Better long-term, but a
  deliberate design choice.
- **Permissions change.** The ADF identity (ideally an MSI registered as a Databricks service
  principal) needs **Can Manage Run** on the jobs and Unity Catalog grants on the data — Notebook-
  activity setups often only had *Can Run* on notebooks.
- **Lighter-weight alternative:** a custom ADF pipeline template can submit a **one-time serverless
  notebook run** through the Jobs API, avoiding persistent job definitions. Still an ADF change, but no
  up-front job-building for every notebook.

So sequence `CRON`+`JOB_RUN` clusters first (compute-setting change only), and treat ADF-heavy clusters
as high-value but genuinely effortful.

## Known limitations

- **No per-notebook cost on all-purpose clusters.** `system.billing.usage.usage_metadata.notebook_id`
  / `job_id` are **NULL** for `ALL_PURPOSE` SKUs — billing attributes usage to the *cluster*, not the
  workload. Rank workloads by **duration / exec hours** (page 3) and read **cost at the cluster
  level** (page 2). This is a platform behavior, not a gap in these queries.
- **`task_key` is NULL for ADF submit runs** (they're single-task ephemeral submissions).
  `sample_run_name` usually carries the notebook path and is the practical label.
- **`dbus_per_active_hour` is a proxy, not exact idle.** It compares billed DBUs to measured task
  execution hours. Interactive/ad-hoc notebook work isn't in `job_task_run_timeline`, so
  interactive-heavy clusters will look artificially idle — cross-check page 3 before concluding.
- **Photon/ML/GPU detection is name-based** (`dbr_version LIKE`), which is how these are exposed in
  `system.compute.clusters`.
- **28-day window** is hardcoded as `current_date() - INTERVAL 28 DAYS`; edit the SQL to change it.

## Validation

Every query and the dashboard JSON were executed against **real `system.*` tables** in a live
Databricks workspace (not internal tables): all four queries return populated rows, the dashboard
JSON imports and publishes via the Lakeview API, and the `:workspace_id` parameter binding works
end to end.

Two Lakeview authoring gotchas encoded in the JSON:

- Table widgets use **table spec `version: 2`** with minimal column encodings. `version: 1` with extra
  per-column attributes (`type`, `displayAs`, `order`, `alignContent`) renders a **blank table**.
- Scatter points are anonymous unless you add an **`extra` encoding** array (not `tooltip`) listing the
  identity fields, *and* include those fields in the widget query. The Overview scatter uses this to
  surface `cluster_id` / `cluster_name` / DBR / runs on hover.

## License

Provided as-is for use with Databricks. No warranty.
