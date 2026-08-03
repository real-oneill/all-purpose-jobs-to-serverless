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
| `ONETIME` + `SUBMIT_RUN`, ratio ≈ 1.0 | External API submission — ADF, Airflow, custom REST | **Excellent.** Already non-interactive and job-shaped; the orchestrator doesn't care what compute runs it |
| `CRON` + `JOB_RUN` | Databricks-scheduled job | **Excellent.** Change the job's compute to serverless |
| `PERIODIC` / `CONTINUOUS` | Streaming or continuously-running | **Evaluate separately** — long-running streams have different economics |
| `ONETIME` + `JOB_RUN` | Someone clicked "Run now" | Fine, but check whether it's really ad-hoc |
| *No job runs at all* | Pure interactive/BI use | **Not a serverless-jobs target** |

The insight that usually matters most: **externally-triggered work is the easiest migration** because
nothing about the caller changes. ADF keeps submitting; only the compute target changes.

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

A sequencing pattern that works:

**Wave 1 — prove it (1–2 weeks).** Pick 2–3 clusters with high spend, high idle, ~100% external
triggering, and `blocker_count = 0`. Point their jobs at serverless. Measure cost and runtime before
and after. This produces the internal proof point for everything else.

**Wave 2 — the bulk.** Everything externally-triggered or CRON-scheduled with 0–1 blockers. Usually
the largest share of spend. Migrate in cluster-sized batches so rollback is easy.

**Wave 3 — the rework pile.** Init scripts, custom JARs, ML runtimes. Real engineering effort, so
sequence by spend: fix the expensive ones first.

**Leave alone (for now).** Interactive/BI clusters and GPU workloads. Revisit interactive with
serverless notebooks as a separate track.

## 5. Sanity checks before you present

- **Does billed spend roughly match your invoice** for the same window and workspace? If not, check
  the `workspace_id` filter and whether the 28-day window matches your billing period.
- **Any cluster with high spend but zero job runs?** Almost certainly interactive — don't call it a
  serverless-jobs candidate.
- **Are `cluster_name` / `dbr_version` NULL?** Your `workspace_id` filter and the
  `system.compute.clusters` data don't line up. `system.billing.usage` is account-wide while the
  clusters table is per-workspace, so both the filter and the join on `workspace_id` are required.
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
