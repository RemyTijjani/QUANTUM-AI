CREATE TABLE app_private.referral_qualification_events (
  recruit_id uuid PRIMARY KEY,
  referrer_id uuid NOT NULL,
  referral_number integer NOT NULL CHECK (referral_number > 0),
  qualified_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT referral_qualification_events_referrer_number_key UNIQUE (referrer_id, referral_number)
);
CREATE INDEX referral_qualification_events_referrer_number_idx
  ON app_private.referral_qualification_events (referrer_id, referral_number);
REVOKE ALL ON app_private.referral_qualification_events FROM PUBLIC, anon, authenticated;

-- Assign each referred player a stable qualification sequence exactly once.
-- This avoids re-ranking previously rewarded invites if an older invite qualifies later.
CREATE OR REPLACE FUNCTION app_private.process_referral_individual_rewards(
  p_referrer_id uuid, p_batch_size integer DEFAULT 50
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
SET statement_timeout TO '15s'
AS $function$
DECLARE
  v_item record;
  v_reward integer;
  v_processed integer := 0;
  v_qualified_added integer := 0;
  v_sequence_count integer := 0;
  v_total integer := 0;
BEGIN
  IF p_referrer_id IS NULL OR p_batch_size IS NULL OR p_batch_size < 1 OR p_batch_size > 50 THEN
    RAISE EXCEPTION 'Invalid referral reward processing request';
  END IF;
  PERFORM 1 FROM public.players WHERE id = p_referrer_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player account was not found'; END IF;

  SELECT count(*)::integer INTO v_sequence_count
  FROM app_private.referral_qualification_events WHERE referrer_id = p_referrer_id;

  WITH new_qualified AS MATERIALIZED (
    SELECT rsn.recruit_id, rsn.created_at
    FROM public.referral_sub_nodes rsn
    WHERE rsn.referrer_id = p_referrer_id AND rsn.recruit_id IS NOT NULL
      AND app_private.player_qualifies_for_referral_milestones(rsn.recruit_id)
      AND NOT EXISTS (
        SELECT 1 FROM app_private.referral_qualification_events qe WHERE qe.recruit_id = rsn.recruit_id
      )
    ORDER BY rsn.created_at ASC, rsn.recruit_id ASC
    LIMIT p_batch_size
  ),
  numbered AS (
    SELECT recruit_id,
      (v_sequence_count + row_number() OVER (ORDER BY created_at ASC, recruit_id ASC))::integer AS referral_number
    FROM new_qualified
  ),
  inserted AS (
    INSERT INTO app_private.referral_qualification_events (recruit_id, referrer_id, referral_number)
    SELECT recruit_id, p_referrer_id, referral_number FROM numbered
    ON CONFLICT (recruit_id) DO NOTHING
    RETURNING recruit_id
  )
  SELECT count(*)::integer INTO v_qualified_added FROM inserted;

  SELECT count(*)::integer INTO v_total
  FROM app_private.referral_qualification_events WHERE referrer_id = p_referrer_id;

  FOR v_item IN
    SELECT qe.recruit_id, qe.referral_number
    FROM app_private.referral_qualification_events qe
    WHERE qe.referrer_id = p_referrer_id AND qe.referral_number >= 25
      AND NOT EXISTS (
        SELECT 1 FROM app_private.zap_ledger zl
        WHERE zl.player_id = p_referrer_id
          AND zl.idempotency_key = 'referral-individual:' || qe.recruit_id::text
      )
    ORDER BY qe.referral_number
    LIMIT p_batch_size
  LOOP
    v_reward := CASE WHEN v_item.referral_number > 100 THEN 6 ELSE 1 END;
    PERFORM public.apply_player_zap_ledger_entry(
      p_referrer_id, 'credit', v_reward, 'referral_individual', v_item.recruit_id::text,
      'referral-individual:' || v_item.recruit_id::text,
      CASE WHEN v_item.referral_number > 100
        THEN 'Qualified referral reward: invite #' || v_item.referral_number::text || ' (6 ZAP)'
        ELSE 'Qualified referral reward: invite #' || v_item.referral_number::text || ' (1 ZAP)'
      END
    );
    v_processed := v_processed + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'success', true, 'qualifiedReferralCount', v_total,
    'qualifiedReferralsRecorded', v_qualified_added,
    'individualRewardsProcessed', v_processed,
    'hasMoreQualifiedReferrals', EXISTS (
      SELECT 1 FROM public.referral_sub_nodes rsn
      WHERE rsn.referrer_id = p_referrer_id AND rsn.recruit_id IS NOT NULL
        AND app_private.player_qualifies_for_referral_milestones(rsn.recruit_id)
        AND NOT EXISTS (SELECT 1 FROM app_private.referral_qualification_events qe WHERE qe.recruit_id = rsn.recruit_id)
    ),
    'hasMoreIndividualRewards', EXISTS (
      SELECT 1 FROM app_private.referral_qualification_events qe
      WHERE qe.referrer_id = p_referrer_id AND qe.referral_number >= 25
        AND NOT EXISTS (
          SELECT 1 FROM app_private.zap_ledger zl
          WHERE zl.player_id = p_referrer_id
            AND zl.idempotency_key = 'referral-individual:' || qe.recruit_id::text
        )
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION app_private.process_referral_individual_rewards(uuid, integer) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.get_player_referral_milestones(p_player_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
SET statement_timeout TO '15s'
AS $function$
DECLARE
  v_count integer;
  v_milestones jsonb;
  v_individual jsonb;
  v_pass integer;
BEGIN
  IF p_player_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.players WHERE id = p_player_id) THEN
    RAISE EXCEPTION 'Player account was not found';
  END IF;
  FOR v_pass IN 1..4 LOOP
    v_individual := app_private.process_referral_individual_rewards(p_player_id, 50);
    EXIT WHEN coalesce((v_individual->>'hasMoreQualifiedReferrals')::boolean, false) = false
      AND coalesce((v_individual->>'hasMoreIndividualRewards')::boolean, false) = false;
  END LOOP;

  SELECT count(*)::integer INTO v_count
  FROM app_private.referral_qualification_events WHERE referrer_id = p_player_id;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'threshold', m.threshold,
    'rewardZap', CASE WHEN c.claimed_at IS NOT NULL THEN c.reward_zap ELSE m.reward_zap END,
    'reached', v_count >= m.threshold, 'claimedAt', c.claimed_at
  ) ORDER BY m.threshold), '[]'::jsonb)
  INTO v_milestones
  FROM (VALUES (25, 50::bigint), (50, 100::bigint), (75, 200::bigint), (100, 500::bigint))
    AS m(threshold, reward_zap)
  LEFT JOIN app_private.referral_milestone_claims c
    ON c.player_id = p_player_id AND c.referral_threshold = m.threshold;

  RETURN jsonb_build_object(
    'referralCount', v_count, 'individualRewardPerReferral', 1,
    'individualRewardStartsAt', 25, 'individualRewardAfter100', 6,
    'individualRewardsProcessed', coalesce((v_individual->>'individualRewardsProcessed')::integer, 0),
    'hasMoreIndividualRewards', coalesce((v_individual->>'hasMoreIndividualRewards')::boolean, false),
    'hasMoreQualifiedReferrals', coalesce((v_individual->>'hasMoreQualifiedReferrals')::boolean, false),
    'milestones', v_milestones
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.claim_player_referral_milestone(
  p_player_id uuid, p_referral_threshold integer
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
SET statement_timeout TO '15s'
AS $function$
DECLARE
  v_count integer;
  v_reward bigint;
  v_claimed_reward bigint;
  v_claimed_at timestamptz;
  v_credit jsonb;
  v_wallet jsonb;
  v_pass integer;
  v_processing jsonb;
BEGIN
  IF p_player_id IS NULL THEN RAISE EXCEPTION 'Player account is required'; END IF;
  PERFORM 1 FROM public.players WHERE id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player account was not found'; END IF;

  v_reward := CASE p_referral_threshold
    WHEN 25 THEN 50 WHEN 50 THEN 100 WHEN 75 THEN 200 WHEN 100 THEN 500 ELSE NULL END;
  IF v_reward IS NULL THEN RAISE EXCEPTION 'Unknown referral milestone'; END IF;

  FOR v_pass IN 1..4 LOOP
    v_processing := app_private.process_referral_individual_rewards(p_player_id, 50);
    EXIT WHEN coalesce((v_processing->>'hasMoreQualifiedReferrals')::boolean, false) = false
      AND coalesce((v_processing->>'hasMoreIndividualRewards')::boolean, false) = false;
  END LOOP;

  SELECT count(*)::integer INTO v_count
  FROM app_private.referral_qualification_events WHERE referrer_id = p_player_id;
  IF v_count < p_referral_threshold THEN RAISE EXCEPTION 'Referral milestone has not been reached'; END IF;

  SELECT claimed_at, reward_zap INTO v_claimed_at, v_claimed_reward
  FROM app_private.referral_milestone_claims
  WHERE player_id = p_player_id AND referral_threshold = p_referral_threshold;
  IF FOUND THEN
    v_wallet := public.get_player_zap_wallet(p_player_id);
    RETURN jsonb_build_object('success', true, 'alreadyClaimed', true,
      'threshold', p_referral_threshold, 'rewardZap', v_claimed_reward,
      'referralCount', v_count, 'claimedAt', v_claimed_at, 'wallet', v_wallet);
  END IF;

  v_credit := public.apply_player_zap_ledger_entry(
    p_player_id, 'credit', v_reward, 'referral_milestone',
    'referral-milestone:' || p_referral_threshold::text,
    'referral-milestone:' || p_player_id::text || ':' || p_referral_threshold::text,
    'Referral milestone bonus: ' || p_referral_threshold::text || ' qualified invites'
  );
  INSERT INTO app_private.referral_milestone_claims (player_id, referral_threshold, reward_zap)
  VALUES (p_player_id, p_referral_threshold, v_reward)
  ON CONFLICT (player_id, referral_threshold) DO NOTHING
  RETURNING claimed_at INTO v_claimed_at;
  IF v_claimed_at IS NULL THEN
    SELECT claimed_at, reward_zap INTO v_claimed_at, v_claimed_reward
    FROM app_private.referral_milestone_claims
    WHERE player_id = p_player_id AND referral_threshold = p_referral_threshold;
  ELSE
    v_claimed_reward := v_reward;
  END IF;

  v_wallet := public.get_player_zap_wallet(p_player_id);
  RETURN jsonb_build_object('success', true, 'alreadyClaimed', false,
    'threshold', p_referral_threshold, 'rewardZap', v_claimed_reward,
    'referralCount', v_count, 'claimedAt', v_claimed_at,
    'ledgerEntry', v_credit, 'wallet', v_wallet);
END;
$function$;
