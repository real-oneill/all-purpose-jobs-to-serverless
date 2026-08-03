-- =====================================================================================
-- Q3 — TRIGGER MIX
-- How much of the job workload is ADF/API-submitted vs scheduled (CRON) vs UI/manual.
-- ADF-heavy, non-interactive work is the cleanest serverless-jobs migration candidate.
--
-- Interpretation:
--   ONETIME + SUBMIT_RUN   -> external/API submissions (ADF, Airflow, custom REST)
--                             ADF fingerprint: distinct_job_ids ≈ runs (new job per run)
--   CRON     + JOB_RUN     -> Databricks-scheduled jobs (easy serverless move)
--   CONTINUOUS/PERIODIC    -> streaming / continuous jobs (evaluate separately)
--   ONETIME  + JOB_RUN     -> manual "Run now" of a defined job
-- =====================================================================================

SELECT
  trigger_type,
  run_type,
  COUNT(DISTINCT run_id)                        AS runs,
  COUNT(DISTINCT job_id)                        AS distinct_job_ids,
  ROUND(try_divide(COUNT(DISTINCT job_id), COUNT(DISTINCT run_id)), 3)
                                                AS job_per_run_ratio,  -- ~1.0 => ephemeral (ADF)
  ROUND(SUM(run_duration_seconds)/3600.0, 1)    AS total_run_hours,
  ROUND(AVG(run_duration_seconds), 1)           AS avg_run_duration_s
FROM system.lakeflow.job_run_timeline
WHERE period_start_time >= current_date() - INTERVAL 28 DAYS
  AND workspace_id = :workspace_id
GROUP BY ALL
ORDER BY runs DESC;
