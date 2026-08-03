-- =====================================================================================
-- Q4 — SERVERLESS BLOCKERS / MIGRATION READINESS per all-purpose cluster
-- Flags the things that require rework before a workload can run on serverless jobs.
--
-- Blocker reference:
--   init scripts        -> cluster-scoped init scripts aren't supported the same way
--   GPU / ML runtime    -> not available on serverless jobs
--   not UC-ready        -> NONE / LEGACY_* security modes need UC enablement first
--   instance pools      -> pool-based provisioning is a classic-compute concept
--   custom Spark confs  -> many classic-only confs are unsupported on serverless
-- =====================================================================================

WITH cfg AS (
  SELECT * FROM (
    SELECT c.*,
           row_number() OVER (PARTITION BY c.workspace_id, c.cluster_id
                              ORDER BY c.change_time DESC) AS rn
    FROM system.compute.clusters c
    WHERE c.workspace_id = :workspace_id
  ) WHERE rn = 1
),

ap AS (
  SELECT
    workspace_id,
    usage_metadata.cluster_id AS cluster_id,
    SUM(usage_quantity)       AS billed_dbus
  FROM system.billing.usage
  WHERE billing_origin_product = 'ALL_PURPOSE'
    AND usage_unit = 'DBU'
    AND usage_date >= current_date() - INTERVAL 28 DAYS
    AND workspace_id = :workspace_id
    AND usage_metadata.cluster_id IS NOT NULL
  GROUP BY ALL
)

SELECT
  ap.cluster_id,
  cfg.cluster_name,
  cfg.dbr_version,
  cfg.worker_node_type,
  ROUND(ap.billed_dbus, 1)                       AS billed_dbus,

  -- blocker / effort flags
  COALESCE(size(cfg.init_scripts), 0) > 0        AS has_init_scripts,
  lower(cfg.dbr_version) LIKE '%gpu%'            AS gpu_runtime,
  lower(cfg.dbr_version) LIKE '%ml%'             AS ml_runtime,
  lower(cfg.dbr_version) LIKE '%photon%'         AS photon_enabled,
  cfg.data_security_mode IN ('NONE','LEGACY_PASSTHROUGH','LEGACY_TABLE_ACL','LEGACY_SINGLE_USER')
                                                 AS not_uc_ready,
  (cfg.driver_instance_pool_id IS NOT NULL
   OR cfg.worker_instance_pool_id IS NOT NULL)   AS uses_instance_pools,
  cfg.policy_id                                  AS cluster_policy_id,

  -- readiness score: 0 blockers = move first
  (CASE WHEN COALESCE(size(cfg.init_scripts),0) > 0 THEN 1 ELSE 0 END
   + CASE WHEN lower(cfg.dbr_version) LIKE '%gpu%' THEN 1 ELSE 0 END
   + CASE WHEN lower(cfg.dbr_version) LIKE '%ml%'  THEN 1 ELSE 0 END
   + CASE WHEN cfg.data_security_mode IN
            ('NONE','LEGACY_PASSTHROUGH','LEGACY_TABLE_ACL','LEGACY_SINGLE_USER')
          THEN 1 ELSE 0 END
   + CASE WHEN (cfg.driver_instance_pool_id IS NOT NULL
                OR cfg.worker_instance_pool_id IS NOT NULL) THEN 1 ELSE 0 END
  )                                              AS blocker_count
FROM ap
LEFT JOIN cfg ON ap.cluster_id = cfg.cluster_id AND ap.workspace_id = cfg.workspace_id
ORDER BY billed_dbus DESC;
