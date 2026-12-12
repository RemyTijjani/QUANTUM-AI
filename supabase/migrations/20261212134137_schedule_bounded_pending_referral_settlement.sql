CREATE OR REPLACE FUNCTION app_private.run_pending_referral_kickback_worker()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, app_private, pg_temp
SET statement_timeout = '15s'
AS $function$
DECLARE
  v_job_id bigint;
BEGIN
  IF EXISTS (
    SELECT 1 FROM app_private.referral_kickback_entries WHERE status = 'pending'
  ) THEN
    RETURN app_private.process_matured_referral_kickbacks_batch(200);
  END IF;

  SELECT jobid INTO v_job_id
  FROM cron.job
  WHERE jobname = 'process-matured-referral-kickbacks'
  LIMIT 1;

  IF v_job_id IS NOT NULL THEN
    PERFORM cron.unschedule(v_job_id);
  END IF;

  RETURN jsonb_build_object('success', true, 'complete', true, 'worker', 'unscheduled');
END;
$function$;

REVOKE ALL ON FUNCTION app_private.run_pending_referral_kickback_worker()
  FROM PUBLIC, anon, authenticated, service_role;

DO $schedule$
DECLARE
  v_job_id bigint;
BEGIN
  SELECT jobid INTO v_job_id
  FROM cron.job
  WHERE jobname = 'process-matured-referral-kickbacks'
  LIMIT 1;

  IF v_job_id IS NOT NULL THEN
    PERFORM cron.unschedule(v_job_id);
  END IF;

  PERFORM cron.schedule(
    'process-matured-referral-kickbacks',
    '* * * * *',
    'select app_private.run_pending_referral_kickback_worker();'
  );
END;
$schedule$;