-- =====================================================================================
-- Q2 — WORKLOAD INVENTORY (notebooks & jobs running on all-purpose clusters)
-- Aggregated by task + whether ADF/API-triggered + cluster, with runs and duration.
--
-- ADF DETECTION: Azure Data Factory submits work through the Jobs REST API as
-- one-time submit runs, so it appears as:
--        trigger_type = 'ONETIME' AND run_type = 'SUBMIT_RUN'
-- ADF also mints a NEW ephemeral job_id per submission, so distinct_job_ids will be
-- nearly equal to run count for ADF traffic (a useful fingerprint — see Q4).
--
-- NOTE ON COST: per-notebook cost is NOT available for all-purpose clusters —
-- system.billing.usage.usage_metadata.notebook_id/job_id is NULL on ALL_PURPOSE SKUs
-- because billing attributes to the CLUSTER. Rank workloads by duration/exec hours
-- here, and get cost at the cluster level from Q1.
-- =====================================================================================

WITH ap_clusters AS (   -- restrict to all-purpose clusters in this workspace
  SELECT DISTINCT usage_metadata.cluster_id AS cluster_id
  FROM system.billing.usage
  WHERE billing_origin_product = 'ALL_PURPOSE'
    AND usage_date >= current_date() - INTERVAL 28 DAYS
    AND workspace_id = :workspace_id
    AND usage_metadata.cluster_id IS NOT NULL
),

-- readable cluster names (latest config row per cluster). Cluster IDs alone are
-- unreadable in a report; the name is usually self-documenting.
cfg AS (
  SELECT * FROM (
    SELECT c.cluster_id, c.cluster_name, c.dbr_version,
           row_number() OVER (PARTITION BY c.workspace_id, c.cluster_id
                              ORDER BY c.change_time DESC) AS rn
    FROM system.compute.clusters c
    WHERE c.workspace_id = :workspace_id
  ) WHERE rn = 1
),

runs AS (
  SELECT
    r.job_id,
    r.run_id,
    r.run_name,
    CASE WHEN r.trigger_type = 'ONETIME' AND r.run_type = 'SUBMIT_RUN'
         THEN true ELSE false END                AS adf_or_api_triggered,
    r.trigger_type,
    r.run_type,
    r.result_state,
    MAX(r.run_duration_seconds)                  AS run_duration_s
  FROM system.lakeflow.job_run_timeline r
  WHERE r.period_start_time >= current_date() - INTERVAL 28 DAYS
    AND r.workspace_id = :workspace_id
  GROUP BY ALL
),

tasks AS (
  SELECT
    t.job_run_id,
    t.task_key,
    explode(t.compute_ids)                       AS cluster_id,
    SUM(t.execution_duration_seconds)            AS task_exec_s
  FROM system.lakeflow.job_task_run_timeline t
  WHERE t.period_start_time >= current_date() - INTERVAL 28 DAYS
    AND t.workspace_id = :workspace_id
  GROUP BY ALL
)

SELECT
  -- task_key is NULL for ADF single-task submit runs; run_name usually holds the
  -- notebook path, which is the practical workload label in that case.
  COALESCE(tk.task_key, 'submit_run')            AS task_key,
  any_value(rn.run_name)                         AS sample_run_name,
  rn.adf_or_api_triggered,
  tk.cluster_id,
  any_value(cfg.cluster_name)                    AS cluster_name,
  any_value(cfg.dbr_version)                     AS dbr_version,
  COUNT(DISTINCT rn.run_id)                      AS total_runs,
  COUNT(DISTINCT rn.job_id)                      AS distinct_job_ids,
  ROUND(AVG(rn.run_duration_s), 1)               AS avg_run_duration_s,
  ROUND(SUM(rn.run_duration_s)/3600.0, 2)        AS total_run_hours,
  ROUND(SUM(tk.task_exec_s)/3600.0, 2)           AS total_exec_hours,
  SUM(CASE WHEN rn.result_state = 'SUCCEEDED' THEN 1 ELSE 0 END) AS succeeded,
  SUM(CASE WHEN rn.result_state <> 'SUCCEEDED' THEN 1 ELSE 0 END) AS not_succeeded
FROM runs rn
JOIN tasks tk       ON rn.run_id = tk.job_run_id
JOIN ap_clusters ap ON tk.cluster_id = ap.cluster_id      -- all-purpose only
LEFT JOIN cfg       ON tk.cluster_id = cfg.cluster_id
GROUP BY tk.task_key, rn.adf_or_api_triggered, tk.cluster_id
ORDER BY total_exec_hours DESC;
