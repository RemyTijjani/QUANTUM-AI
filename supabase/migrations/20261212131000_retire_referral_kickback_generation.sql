-- Retire recurring referral kickback generation and budget allocation.
-- Existing entries, claims, balances, and the 24-hour eligibility timestamps are preserved.
-- New referral milestone rewards remain independent of this legacy kickback pipeline.

CREATE OR REPLACE FUNCTION app_private.record_referral_kickbacks_for_source(
  p_source_event_type text,
  p_source_event_id uuid,
  p_credited_at timestamptz
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
AS $function$
BEGIN
  -- Intentionally retired. Mining and rental accrual continue normally;
  -- they no longer create recurring referral kickback rows.
  RETURN;
END;
$function$;

CREATE OR REPLACE FUNCTION app_private.allocate_referral_kickbacks()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'app_private', 'pg_temp'
AS $function$
BEGIN
  -- Intentionally retired. Existing referral balances are settled separately.
  RETURN jsonb_build_object(
    'success', true,
    'retired', true,
    'reason', 'referral_kickback_system_retired'
  );
END;
$function$;

DO $retire$
BEGIN
  IF EXISTS (
    SELECT 1 FROM cron.job
    WHERE jobid = 3
      AND jobname = 'allocate-referral-kickback-budget'
  ) THEN
    PERFORM cron.unschedule(3);
  END IF;
END;
$retire$;
