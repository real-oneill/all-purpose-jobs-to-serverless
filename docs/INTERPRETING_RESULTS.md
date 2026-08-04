# Interpreting the results

A practical guide to turning the four pages into a migration plan.

---

## 1. Start with the money and the waste (Overview + Clusters)

Two numbers drive everything:

- **`billed_dbus` / `billed_list_dollars`** — what the cluster actually costs. This is real billing
  data, priced with `system.billing.list_prices` at list rates (your negotiated rate will differ).
- **`dbus_per_active_hour`** — the idle proxy. Because an always-on cluster bills continuously
  whether or not work is running, a high ratio means you're paying for uptime that produced little
  work. This is exactly the waste serverless jobs remove, since serverless bills per run.

On the Overview scatter, **top-right = migrate first**: high spend, high idle.

> **Caveat:** interactive/ad-hoc notebook work does not appear in `job_task_run_timeline`, so a
> cluster used mainly for exploratory analysis will show few active hours and look falsely idle.
> Always cross-check the Workloads page: if a cluster has almost no job runs, its "idle" is probably
> interactive usage, and it's a poor serverless-*jobs* candidate (consider serverless notebooks
> instead).

## 2. Check what triggers the work (Overview trigger mix + Workloads)

| Pattern | What it means | Serverless fit |
|---|---|---|
| `ONETIME` + `SUBMIT_RUN`, ratio ≈ 1.0 | External API submission — ADF, Airflow, custom REST | **Good target, but requires orchestrator rework** — see below |
| `CRON` + `JOB_RUN` | Databricks-scheduled job | **Easiest.** The job already exists; just switch its compute to serverless |
| `PERIODIC` / `CONTINUOUS` | Streaming or continuously-running | **Evaluate separately** — long-running streams have different economics |
| `ONETIME` + `JOB_RUN` | Someone clicked "Run now" | Fine, but check whether it's really ad-hoc |
| *No job runs at all* | Pure interactive/BI use | **Not a serverless-jobs target** |

### Important: externally-triggered work is NOT a drop-in migration

It's tempting to assume the orchestrator is indifferent to compute, so ADF "keeps submitting and only
the compute target changes." **That is not how ADF works.**

ADF's **Databricks Notebook activity** (`DatabricksNotebook`) defines the cluster *in the ADF linked
service* — either an existing all-purpose cluster or a job cluster spec that ADF creates. **It cannot
target serverless.** So for ADF-submitted workloads the migration is a two-part change:

1. **Wrap the workload in a Databricks (Lakeflow) job.** Today's ADF submit-runs are ephemeral —
   they have no persistent job definition (that's why they mint a new `job_id` per run). You must
   create an actual job whose task runs the notebook, with serverless as its compute.
2. **Change the ADF pipeline to call that job.** Replace the Notebook activity with the
   **Azure Databricks Job activity** (`type: "DatabricksJob"`), which takes a **required `jobId`** and
   runs whatever compute the job defines — including serverless. In the linked service you choose the
   **Serverless** option rather than specifying a cluster.
   ([MS Learn](https://learn.microsoft.com/en-us/azure/data-factory/transform-data-databricks-job))

Consequences for planning:

- **Effort is per-pipeline-activity, not per-cluster.** Every ADF activity pointing at an all-purpose
  cluster needs editing, plus a job created for it. Budget accordingly — with hundreds of activities
  this is the dominant cost of the migration, not the Databricks-side change.
- **Orchestration moves (partly) into Databricks.** Multi-step notebook chains in ADF are a chance to
  collapse into a single multi-task Lakeflow job, so ADF orchestrates one activity instead of many.
  Better long-term, but a design decision to make deliberately.
- **Auth/permissions change.** The ADF identity (ideally a Managed Service Identity registered as a
  Databricks service principal) needs **Can Manage Run** on the jobs, plus Unity Catalog grants on
  the data. Notebook-activity setups often only had *Can Run* on notebooks.
- **Alternative if you can't restructure yet:** a custom ADF pipeline template can submit a
  **one-time serverless notebook run** via the Jobs API, avoiding a persistent job definition. That
  still means changing the ADF pipeline, just not building jobs for everything up front.

So treat high-`SUBMIT_RUN` clusters as **high-value but non-trivial**: the Databricks side is easy,
the ADF side is real work. `CRON`+`JOB_RUN` clusters are the genuine quick wins, because the job
definition already exists and only its compute setting changes.

## 3. Screen for blockers (Serverless readiness)

`blocker_count = 0` means migrate now. Otherwise:

| Flag | Why it blocks | What to do |
|---|---|---|
| `has_init_scripts` | Cluster-scoped init scripts don't carry over the same way | Replace with environment/dependency config or a base environment; this is the most common real work |
| `gpu_runtime` | GPU not available on serverless jobs | Keep on classic compute for now |
| `ml_runtime` | ML runtime libraries aren't on serverless jobs | Move library installs into the job's environment spec, or keep classic |
| `not_uc_ready` (`NONE`, `LEGACY_*`) | Serverless requires Unity Catalog | Enable UC and migrate the workload's data access first |
| `uses_instance_pools` | Pools are a classic-compute concept | Simply drop the pool config; serverless provisions instantly |

`runtime_generation` of **LEGACY** (DBR ≤ 11) or **OLD** (12–13) is a double signal: it's a support
risk *and* it means the workload has been running untouched for a long time, so migrating also gets
it onto a current runtime for free.

## 4. Build the waves

A sequencing pattern that works. Note it's ordered by **effort**, not just spend — externally
triggered work needs orchestrator changes (see section 2), so it isn't the fastest win even though
it's often the biggest.

**Wave 1 — prove it, on already-defined jobs (1–2 weeks).** Pick 2–3 clusters with high spend, high
idle, `blocker_count = 0`, and work arriving as **`CRON` + `JOB_RUN`**. These already have a job
definition, so the only change is the job's compute setting → serverless. No orchestrator edits.
Measure cost and runtime before/after; this is your internal proof point.

**Wave 2 — the externally-triggered bulk.** The `ONETIME` + `SUBMIT_RUN` (ADF/Airflow/API) clusters.
Usually the largest share of spend and idle, but each one needs a Lakeflow job created *and* the
orchestrator activity repointed (for ADF: Notebook activity → **Job activity** with `jobId`). Do it in
batches per ADF pipeline so rollback is a single pipeline revert. Consider collapsing multi-step
notebook chains into one multi-task job while you're in there.

**Wave 3 — the rework pile.** Init scripts, custom JARs, ML runtimes. Real engineering effort, so
sequence by spend: fix the expensive ones first.

**Leave alone (for now).** Interactive/BI clusters and GPU workloads. Revisit interactive with
serverless notebooks as a separate track.

> **Sizing the ADF work:** count the distinct ADF activities to change, not the clusters. Use the
> Workloads page — each distinct `sample_run_name` / notebook path on a `SUBMIT_RUN` cluster is
> roughly one ADF activity needing an edit plus a job to wrap it.

## 5. Sanity checks before you present

- **Does billed spend roughly match your invoice** for the same window and workspace? If not, check
  the `workspace_id` filter and whether the 28-day window matches your billing period.
- **Any cluster with high spend but zero job runs?** Almost certainly interactive — don't call it a
  serverless-jobs candidate.
- **Are `cluster_name` / `dbr_version` NULL?** The `workspace_id` you filtered on has billing rows
  but no `system.compute.clusters` rows. Both tables cover all workspaces in the account, but
  billing/pricing are **global** while `compute`/`lakeflow` are **regional** — so a workspace in a
  different cloud region than your metastore appears in billing and not in compute. Query from a
  workspace in the same region as your target. Also always join on `workspace_id` as well as
  `cluster_id`, since cluster IDs aren't globally unique.
- **`n_init_scripts` NULL vs 0** — NULL means no config row was found for that cluster (deleted
  cluster, or outside the workspace); 0 means genuinely no init scripts.

## 6. What you cannot get (and how to talk about it)

**Per-notebook cost on all-purpose clusters does not exist in system tables.** For `ALL_PURPOSE`
SKUs, `system.billing.usage.usage_metadata.notebook_id` and `job_id` are always NULL, because the
platform bills the *cluster*, not the workload running on it.

This is rarely a problem in practice. To prioritize, you need to know *which workloads consume the
most compute* — and **execution hours** answer that just as well as DBUs, since everything on a given
cluster is billed at the same rate. So:

- Use **exec hours** (Workloads page) to rank workloads *within* a cluster.
- Use **billed DBUs/$** (Clusters page) to size the prize *per cluster*.

If someone insists on per-notebook dollars, the honest answer is to apportion a cluster's cost across
its workloads by their share of execution hours — a defensible estimate, but state clearly that it's
apportioned rather than metered.
