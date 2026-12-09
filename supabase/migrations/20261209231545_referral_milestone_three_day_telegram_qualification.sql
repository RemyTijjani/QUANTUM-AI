-- Referral milestone qualification: published Telegram social missions, all four Fragments,
-- and server-observed Fragment mining on three distinct UTC calendar days.
-- Mining-day evidence is generated inside the trusted accrual function, never by the client.

CREATE TABLE IF NOT EXISTS app_private.referral_mining_active_days (
  player_id uuid NOT NULL REFERENCES public.players(id) ON DELETE CASCADE,
  active_date date NOT NULL,
  verified_seconds numeric(14,2) NOT NULL CHECK (verified_seconds > 0),
  first_observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (player_id, active_date)
);

CREATE INDEX IF NOT EXISTS referral_mining_active_days_player_idx
  ON app_private.referral_mining_active_days (player_id, active_date DESC);

REVOKE ALL ON app_private.referral_mining_active_days
  FROM PUBLIC, anon, authenticated, service_role;

INSERT INTO app_private.referral_mining_active_days (
  player_id, active_date, verified_seconds
)
SELECT player_id, (earned_at AT TIME ZONE 'UTC')::date, 0.01
FROM public.fragment_mining_accruals
WHERE amount > 0
GROUP BY player_id, (earned_at AT TIME ZONE 'UTC')::date
ON CONFLICT (player_id, active_date) DO NOTHING;

CREATE OR REPLACE FUNCTION app_private.player_has_all_telegram_social_missions(p_player_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
  SELECT p_player_id IS NOT NULL
     AND EXISTS (
       SELECT 1 FROM public.mission_tasks mt
       WHERE mt.kind = 'social' AND mt.status = 'published'
         AND mt.deleted_at IS NULL AND mt.telegram_chat_id IS NOT NULL
     )
     AND NOT EXISTS (
       SELECT 1 FROM public.mission_tasks mt
       WHERE mt.kind = 'social' AND mt.status = 'published'
         AND mt.deleted_at IS NULL AND mt.telegram_chat_id IS NOT NULL
         AND NOT EXISTS (
           SELECT 1 FROM public.telegram_mission_claims mc
           WHERE mc.player_id = p_player_id AND mc.mission_id = mt.id
         )
     );
$function$;

CREATE OR REPLACE FUNCTION app_private.player_has_three_mining_days(p_player_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
  SELECT p_player_id IS NOT NULL
     AND (SELECT count(*) FROM app_private.referral_mining_active_days d
          WHERE d.player_id = p_player_id) >= 3;
$function$;

CREATE OR REPLACE FUNCTION app_private.player_qualifies_for_referral_milestones(p_player_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
  SELECT p_player_id IS NOT NULL
     AND app_private.player_has_all_fragments(p_player_id)
     AND app_private.player_has_all_telegram_social_missions(p_player_id)
     AND app_private.player_has_three_mining_days(p_player_id);
$function$;

REVOKE ALL ON FUNCTION app_private.player_has_all_telegram_social_missions(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION app_private.player_has_three_mining_days(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION app_private.player_qualifies_for_referral_milestones(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.accrue_fragment_mining_pending_zp(p_player_id uuid DEFAULT NULL::uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
AS $function$
DECLARE
  v_state public.player_fragment_gameplay_state%rowtype;
  v_end timestamptz;
  v_start timestamptz;
  v_agent_ranges tstzmultirange;
  v_boost_ranges tstzmultirange;
  v_fragment_ranges tstzmultirange;
  v_boosted_ranges tstzmultirange;
  v_active_seconds numeric;
  v_boosted_seconds numeric;
  v_amount numeric(18,2);
  v_rows integer := 0;
  v_enabled boolean := true;
  v_rate_multiplier numeric := 1.00;
  v_base_rate numeric;
  v_day date;
  v_day_seconds numeric;
BEGIN
  SELECT fragment_mining_enabled, fragment_mining_rate_multiplier
    INTO v_enabled, v_rate_multiplier
  FROM public.global_gameplay_settings
  WHERE id = 'global';

  IF NOT coalesce(v_enabled, true) THEN RETURN 0; END IF;

  FOR v_state IN
    SELECT * FROM public.player_fragment_gameplay_state
    WHERE status = 'fixed'
      AND mining_started_at IS NOT NULL
      AND mining_accrued_until IS NOT NULL
      AND core_mining_until > mining_accrued_until
      AND (p_player_id IS NULL OR player_id = p_player_id)
    ORDER BY player_id, fragment_id
    FOR UPDATE
  LOOP
    v_start := v_state.mining_accrued_until;
    v_end := least(clock_timestamp(), v_state.core_mining_until);
    IF v_end <= v_start THEN CONTINUE; END IF;

    SELECT coalesce(
      range_agg(tstzrange(greatest(starts_at, v_start), least(expires_at, v_end), '[)')),
      '{}'::tstzmultirange
    )
    INTO v_agent_ranges
    FROM public.player_agent_rentals
    WHERE player_id = v_state.player_id AND status = 'active'
      AND starts_at < v_end AND expires_at > v_start;

    v_fragment_ranges := tstzmultirange(tstzrange(v_start, v_end, '[)')) - v_agent_ranges;

    FOR v_day IN
      SELECT gs::date
      FROM generate_series(
        (v_start AT TIME ZONE 'UTC')::date::timestamp,
        ((v_end - interval '1 microsecond') AT TIME ZONE 'UTC')::date::timestamp,
        interval '1 day'
      ) AS gs
    LOOP
      SELECT coalesce(sum(extract(epoch FROM upper(r) - lower(r))), 0)
        INTO v_day_seconds
      FROM unnest(
        v_fragment_ranges * tstzmultirange(
          tstzrange(
            v_day::timestamp AT TIME ZONE 'UTC',
            (v_day + 1)::timestamp AT TIME ZONE 'UTC',
            '[)'
          )
        )
      ) AS r;

      IF v_day_seconds > 0 THEN
        INSERT INTO app_private.referral_mining_active_days (
          player_id, active_date, verified_seconds
        ) VALUES (v_state.player_id, v_day, v_day_seconds)
        ON CONFLICT (player_id, active_date)
        DO UPDATE SET verified_seconds = greatest(
          app_private.referral_mining_active_days.verified_seconds,
          EXCLUDED.verified_seconds
        );
      END IF;
    END LOOP;

    SELECT coalesce(
      range_agg(tstzrange(greatest(activated_at, v_start), least(expires_at, v_end), '[)')),
      '{}'::tstzmultirange
    )
    INTO v_boost_ranges
    FROM app_private.player_reward_entitlements
    WHERE player_id = v_state.player_id
      AND reward_type = 'fragment_mining_boost'
      AND reward_code = 'fragment_mining_2x_6h'
      AND status = 'active' AND activated_at IS NOT NULL
      AND expires_at > v_start AND activated_at < v_end;

    v_boosted_ranges := v_fragment_ranges * v_boost_ranges;

    SELECT coalesce(sum(extract(epoch FROM upper(r) - lower(r))), 0)
      INTO v_active_seconds FROM unnest(v_fragment_ranges) AS r;
    SELECT coalesce(sum(extract(epoch FROM upper(r) - lower(r))), 0)
      INTO v_boosted_seconds FROM unnest(v_boosted_ranges) AS r;

    v_base_rate := CASE
      WHEN v_state.fragment_id IN ('bottom', 'right') THEN 0.05
      ELSE 0.02
    END;

    v_amount := round(
      (v_active_seconds + v_boosted_seconds)
      * v_base_rate * coalesce(v_rate_multiplier, 1.00), 2
    );

    IF v_amount > 0 THEN
      INSERT INTO public.fragment_mining_accruals (
        player_id, fragment_id, mining_started_at, earned_at, amount, release_at
      ) VALUES (
        v_state.player_id, v_state.fragment_id, v_state.mining_started_at,
        v_end, v_amount, v_end + interval '6 hours'
      )
      ON CONFLICT (player_id, fragment_id, mining_started_at, earned_at) DO NOTHING;
      v_rows := v_rows + 1;
    END IF;

    UPDATE public.player_fragment_gameplay_state
    SET mining_accrued_until = v_end, updated_at = clock_timestamp()
    WHERE player_id = v_state.player_id AND fragment_id = v_state.fragment_id;
  END LOOP;
  RETURN v_rows;
END;
$function$;

REVOKE ALL ON FUNCTION public.accrue_fragment_mining_pending_zp(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.accrue_fragment_mining_pending_zp(uuid)
  TO service_role;

CREATE OR REPLACE FUNCTION public.get_player_referral_milestones(p_player_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
DECLARE
  v_count integer;
  v_milestones jsonb;
BEGIN
  IF p_player_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.players WHERE id = p_player_id
  ) THEN RAISE EXCEPTION 'Player account was not found'; END IF;

  SELECT count(DISTINCT recruit_id)::integer INTO v_count
  FROM public.referral_sub_nodes
  WHERE referrer_id = p_player_id AND recruit_id IS NOT NULL
    AND app_private.player_qualifies_for_referral_milestones(recruit_id);

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'threshold', m.threshold, 'rewardZap', m.reward_zap,
    'reached', v_count >= m.threshold, 'claimedAt', c.claimed_at
  ) ORDER BY m.threshold), '[]'::jsonb)
  INTO v_milestones
  FROM (VALUES (3, 10::bigint), (10, 25::bigint), (25, 50::bigint))
    AS m(threshold, reward_zap)
  LEFT JOIN app_private.referral_milestone_claims c
    ON c.player_id = p_player_id AND c.referral_threshold = m.threshold;

  RETURN jsonb_build_object('referralCount', v_count, 'milestones', v_milestones);
END;
$function$;

CREATE OR REPLACE FUNCTION public.claim_player_referral_milestone(
  p_player_id uuid, p_referral_threshold integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
DECLARE
  v_count integer;
  v_reward bigint;
  v_claimed_at timestamptz;
  v_credit jsonb;
  v_wallet jsonb;
BEGIN
  IF p_player_id IS NULL THEN RAISE EXCEPTION 'Player account is required'; END IF;

  PERFORM 1 FROM public.players WHERE id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player account was not found'; END IF;

  v_reward := CASE p_referral_threshold
    WHEN 3 THEN 10 WHEN 10 THEN 25 WHEN 25 THEN 50 ELSE NULL END;
  IF v_reward IS NULL THEN RAISE EXCEPTION 'Unknown referral milestone'; END IF;

  SELECT count(DISTINCT recruit_id)::integer INTO v_count
  FROM public.referral_sub_nodes
  WHERE referrer_id = p_player_id AND recruit_id IS NOT NULL
    AND app_private.player_qualifies_for_referral_milestones(recruit_id);

  IF v_count < p_referral_threshold THEN
    RAISE EXCEPTION 'Referral milestone has not been reached';
  END IF;

  SELECT claimed_at INTO v_claimed_at
  FROM app_private.referral_milestone_claims
  WHERE player_id = p_player_id AND referral_threshold = p_referral_threshold;

  IF FOUND THEN
    v_wallet := public.get_player_zap_wallet(p_player_id);
    RETURN jsonb_build_object(
      'success', true, 'alreadyClaimed', true,
      'threshold', p_referral_threshold, 'rewardZap', v_reward,
      'referralCount', v_count, 'claimedAt', v_claimed_at, 'wallet', v_wallet
    );
  END IF;

  v_credit := public.apply_player_zap_ledger_entry(
    p_player_id, 'credit', v_reward, 'referral_milestone',
    'referral-milestone:' || p_referral_threshold::text,
    'referral-milestone:' || p_player_id::text || ':' || p_referral_threshold::text,
    'Referral milestone reward: ' || p_referral_threshold::text || ' qualified referrals'
  );

  INSERT INTO app_private.referral_milestone_claims (
    player_id, referral_threshold, reward_zap
  ) VALUES (p_player_id, p_referral_threshold, v_reward)
  RETURNING claimed_at INTO v_claimed_at;

  v_wallet := public.get_player_zap_wallet(p_player_id);
  RETURN jsonb_build_object(
    'success', true, 'alreadyClaimed', false,
    'threshold', p_referral_threshold, 'rewardZap', v_reward,
    'referralCount', v_count, 'claimedAt', v_claimed_at,
    'ledgerEntry', v_credit, 'wallet', v_wallet
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_player_referral_milestones(uuid)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_player_referral_milestone(uuid, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_player_referral_milestones(uuid)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_player_referral_milestone(uuid, integer)
  TO service_role;
