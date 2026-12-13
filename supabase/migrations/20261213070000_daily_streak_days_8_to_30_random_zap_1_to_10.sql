-- Production Daily Streak reward update.
-- Days 1-7 retain their existing 100-700 ZP rewards.
-- Days 8-30 award a uniform random 1-10 whole ZAP once per UTC day.

CREATE OR REPLACE FUNCTION public.claim_daily_streak(p_player_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'app_private', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_today date := (now() at time zone 'utc')::date;
  v_yesterday date := ((now() at time zone 'utc')::date - 1);
  v_state app_private.player_daily_streak_state%rowtype;
  v_claim app_private.daily_streak_claims%rowtype;
  v_economy public.player_economy%rowtype;
  v_day integer;
  v_roll bigint;
  v_bytes bytea;
  v_amount integer;
  v_reward_type text;
  v_reward_metadata jsonb := '{}'::jsonb;
  v_balance numeric(20,0);
BEGIN
  IF p_player_id IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.players p WHERE p.id = p_player_id)
  THEN
    RAISE EXCEPTION 'Player profile not found';
  END IF;

  INSERT INTO app_private.player_daily_streak_state (player_id)
  VALUES (p_player_id)
  ON CONFLICT (player_id) DO NOTHING;

  SELECT * INTO v_state
  FROM app_private.player_daily_streak_state
  WHERE player_id = p_player_id
  FOR UPDATE;

  IF v_state.last_claim_date = v_today THEN
    SELECT * INTO v_claim
    FROM app_private.daily_streak_claims
    WHERE player_id = p_player_id AND claim_date = v_today;

    RETURN jsonb_build_object(
      'success', true, 'alreadyClaimed', true,
      'claimDate', v_claim.claim_date, 'streakDay', v_claim.streak_day,
      'rewardType', v_claim.reward_type, 'rewardAmount', v_claim.reward_amount,
      'rewardMetadata', v_claim.reward_metadata,
      'claimedAt', v_claim.claimed_at,
      'currentStreakDay', v_state.current_streak_day,
      'bestStreakDay', v_state.best_streak_day
    );
  END IF;

  IF v_state.last_claim_date IS NULL
     OR v_state.last_claim_date < v_yesterday
     OR v_state.current_streak_day >= 30
  THEN
    v_day := 1;
  ELSE
    v_day := v_state.current_streak_day + 1;
  END IF;

  IF v_day BETWEEN 1 AND 7 THEN
    -- Preserve the existing guaranteed ZP rewards exactly.
    v_reward_type := 'zp';
    v_amount := v_day * 100;

    INSERT INTO public.player_economy (player_id, zp_balance, lifetime_zp, pending_kickback)
    VALUES (p_player_id, 0, 0, 0)
    ON CONFLICT (player_id) DO NOTHING;

    SELECT * INTO v_economy
    FROM public.player_economy
    WHERE player_id = p_player_id
    FOR UPDATE;

    v_balance := coalesce(v_economy.zp_balance, 0) + v_amount;

    UPDATE public.player_economy
    SET zp_balance = v_balance,
        lifetime_zp = coalesce(lifetime_zp, 0) + v_amount,
        updated_at = now()
    WHERE player_id = p_player_id;

    INSERT INTO public.economy_ledger
      (player_id, transaction_type, amount, balance_after, reference_id, description)
    VALUES
      (p_player_id, 'daily_streak_reward', v_amount, v_balance,
       'daily-streak:' || v_today::text,
       'Daily Streak Day ' || v_day::text || ' reward: ' || v_amount::text || ' ZP');

    v_reward_metadata := jsonb_build_object('zpBalanceAfter', v_balance);
  ELSE
    -- Days 8–30: one uniformly random whole-number reward from 1 to 10 ZAP.
    -- Rejection sampling avoids modulo bias over the 2^32 random-byte range.
    LOOP
      v_bytes := extensions.gen_random_bytes(4);
      v_roll :=
          get_byte(v_bytes, 0)::bigint * 16777216
        + get_byte(v_bytes, 1)::bigint * 65536
        + get_byte(v_bytes, 2)::bigint * 256
        + get_byte(v_bytes, 3)::bigint;
      EXIT WHEN v_roll < 4294967290;
    END LOOP;
    v_amount := 1 + (v_roll % 10)::integer;
    v_reward_type := 'zap';

    INSERT INTO app_private.player_zap_wallets (player_id)
    VALUES (p_player_id)
    ON CONFLICT (player_id) DO NOTHING;

    SELECT balance INTO v_balance
    FROM app_private.player_zap_wallets
    WHERE player_id = p_player_id
    FOR UPDATE;

    v_balance := v_balance + v_amount;

    UPDATE app_private.player_zap_wallets
    SET balance = v_balance,
        lifetime_earned = lifetime_earned + v_amount,
        updated_at = now()
    WHERE player_id = p_player_id;

    INSERT INTO app_private.zap_ledger
      (player_id, entry_type, amount, balance_after, source,
       source_reference, idempotency_key, description)
    VALUES
      (p_player_id, 'credit', v_amount, v_balance, 'daily_streak',
       v_today::text, 'daily-streak-zap:' || v_today::text,
       'Daily Streak Day ' || v_day::text || ' reward');
    
    v_reward_metadata := jsonb_build_object('zapBalanceAfter', v_balance);
  END IF;

  INSERT INTO app_private.daily_streak_claims
    (player_id, claim_date, streak_day, reward_type, reward_amount, reward_metadata)
  VALUES
    (p_player_id, v_today, v_day, v_reward_type, v_amount, v_reward_metadata)
  RETURNING * INTO v_claim;

  UPDATE app_private.player_daily_streak_state
  SET current_streak_day = v_day,
      best_streak_day = greatest(best_streak_day, v_day),
      last_claim_date = v_today,
      cycle_completed_at = CASE WHEN v_day = 30 THEN now() ELSE cycle_completed_at END,
      updated_at = now()
  WHERE player_id = p_player_id
  RETURNING * INTO v_state;

  RETURN jsonb_build_object(
    'success', true, 'alreadyClaimed', false,
    'claimId', v_claim.id, 'claimDate', v_today,
    'streakDay', v_day, 'rewardType', v_reward_type,
    'rewardAmount', v_amount, 'rewardMetadata', v_reward_metadata,
    'claimedAt', v_claim.claimed_at,
    'currentStreakDay', v_state.current_streak_day,
    'bestStreakDay', v_state.best_streak_day
  );
END;
$function$
;
