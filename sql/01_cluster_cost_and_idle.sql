-- =====================================================================================
-- Q1 — CLUSTER COST + IDLE
-- The headline query: what each always-on all-purpose cluster costs, and how much of
-- that spend is idle (cluster up, nothing running). Idle is the serverless savings.
--
-- Sources (all customer-owned): system.billing.usage, system.billing.list_prices,
--                               system.compute.clusters, system.lakeflow.job_task_run_timeline
--
-- SET :workspace_id BEFORE RUNNING.
--
-- SCOPE: all of these tables cover every workspace in the account (each has workspace_id).
-- The distinction is GLOBAL vs REGIONAL: billing/pricing are global (all regions), while
-- compute and lakeflow are regional — they only include workspaces deployed in the SAME
-- cloud region as the metastore you query from. In a multi-region account you will see
-- workspaces in billing.usage with no row in compute.clusters, which is why cluster config
-- columns can come back NULL. Run from a workspace in the same region as your target, and
-- always join on workspace_id as well as cluster_id (cluster_ids are not globally unique).
-- =====================================================================================

WITH billed AS (
  SELECT
    u.workspace_id,
    u.usage_metadata.cluster_id                 AS cluster_id,
    SUM(u.usage_quantity)                       AS billed_dbus,
    SUM(u.usage_quantity * p.pricing.default)   AS billed_list_dollars
  FROM system.billing.usage u
  LEFT JOIN system.billing.list_prices p
         ON u.sku_name = p.sku_name
        AND u.cloud    = p.cloud
        AND u.usage_start_time >= p.price_start_time
        AND (u.usage_end_time <= p.price_end_time OR p.price_end_time IS NULL)
  WHERE u.billing_origin_product = 'ALL_PURPOSE'
    AND u.usage_unit = 'DBU'
    AND u.usage_date >= current_date() - INTERVAL 28 DAYS
    AND u.workspace_id = :workspace_id
    AND u.usage_metadata.cluster_id IS NOT NULL
  GROUP BY ALL
),

-- latest known config per cluster (clusters table is change-tracked)
cfg AS (
  SELECT * FROM (
    SELECT c.*,
           row_number() OVER (PARTITION BY c.workspace_id, c.cluster_id
                              ORDER BY c.change_time DESC) AS rn
    FROM system.compute.clusters c
    WHERE c.workspace_id = :workspace_id
  ) WHERE rn = 1
),

-- actual task execution time landing on each cluster
active AS (
  SELECT
    t.workspace_id,
    explode(t.compute_ids)                      AS cluster_id,
    COUNT(DISTINCT t.job_run_id)                AS task_runs,
    SUM(t.execution_duration_seconds)/3600.0    AS active_hours
  FROM system.lakeflow.job_task_run_timeline t
  WHERE t.period_start_time >= current_date() - INTERVAL 28 DAYS
    AND t.workspace_id = :workspace_id
  GROUP BY ALL
)

SELECT
  b.cluster_id,
  cfg.cluster_name,
  cfg.dbr_version,
  CASE
    WHEN try_cast(split(cfg.dbr_version,'[.]')[0] AS INT) IS NULL THEN 'UNKNOWN'
    WHEN try_cast(split(cfg.dbr_version,'[.]')[0] AS INT) <= 11   THEN 'LEGACY'
    WHEN try_cast(split(cfg.dbr_version,'[.]')[0] AS INT) <= 13   THEN 'OLD'
    ELSE 'CURRENT'
  END                                            AS runtime_generation,
  cfg.worker_node_type,
  cfg.driver_node_type,
  cfg.data_security_mode,                        -- NONE / LEGACY_* => not UC-ready
  cfg.auto_termination_minutes,                  -- 0 or high => always-on
  cfg.min_autoscale_workers,
  cfg.max_autoscale_workers,
  size(cfg.init_scripts)                         AS n_init_scripts,   -- serverless blocker
  ROUND(b.billed_dbus, 1)                        AS billed_dbus,
  ROUND(b.billed_list_dollars, 2)                AS billed_list_dollars,
  a.task_runs,
  ROUND(a.active_hours, 2)                       AS active_task_hours,
  -- IDLE SIGNAL: DBUs are billed continuously while the cluster is up. Low active
  -- hours against high billed DBUs => idle-heavy => strongest serverless candidate.
  ROUND(try_divide(b.billed_dbus, NULLIF(a.active_hours,0)), 1) AS dbus_per_active_hour
FROM billed b
LEFT JOIN cfg    ON b.cluster_id = cfg.cluster_id AND b.workspace_id = cfg.workspace_id
LEFT JOIN active a ON b.cluster_id = a.cluster_id  AND b.workspace_id = a.workspace_id
ORDER BY billed_dbus DESC;
