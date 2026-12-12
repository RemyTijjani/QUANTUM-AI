ALTER TABLE app_private.referral_milestone_claims
  DROP CONSTRAINT IF EXISTS referral_milestone_claims_referral_threshold_check;
ALTER TABLE app_private.referral_milestone_claims
  ADD CONSTRAINT referral_milestone_claims_referral_threshold_check
  CHECK (referral_threshold IN (3, 10, 25, 50, 75, 100));

-- One ZAP-ledger entry per qualified referral from invite #25.
-- The ZAP ledger's idempotency key is the permanent duplicate-credit guard.
-- Invites #25-100 receive 1 ZAP each; invite #101 onward receive 6 ZAP each.
CREATE OR REPLACE FUNCTION app_private.process_referral_individual_rewards(
  p_referrer_id uuid,
  p_batch_size integer DEFAULT 50
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
SET statement_timeout TO '15s'
AS $function$
DECLARE
  v_item record;
  v_reward integer;
  v_processed integer := 0;
  v_total integer := 0;
  v_wallet jsonb;
BEGIN
  IF p_referrer_id IS NULL OR p_batch_size IS NULL OR p_batch_size < 1 OR p_batch_size > 50 THEN
    RAISE EXCEPTION 'Invalid referral reward processing request';
  END IF;
  PERFORM 1 FROM public.players WHERE id = p_referrer_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player account was not found'; END IF;

  SELECT count(DISTINCT rsn.recruit_id)::integer INTO v_total
  FROM public.referral_sub_nodes rsn
  WHERE rsn.referrer_id = p_referrer_id AND rsn.recruit_id IS NOT NULL
    AND app_private.player_qualifies_for_referral_milestones(rsn.recruit_id);

  FOR v_item IN
    WITH qualified AS MATERIALIZED (
      SELECT rsn.recruit_id,
        row_number() OVER (ORDER BY rsn.created_at ASC, rsn.recruit_id ASC)::integer AS referral_number
      FROM public.referral_sub_nodes rsn
      WHERE rsn.referrer_id = p_referrer_id AND rsn.recruit_id IS NOT NULL
        AND app_private.player_qualifies_for_referral_milestones(rsn.recruit_id)
    )
    SELECT q.recruit_id, q.referral_number
    FROM qualified q
    WHERE q.referral_number >= 25
      AND NOT EXISTS (
        SELECT 1 FROM app_private.zap_ledger zl
        WHERE zl.player_id = p_referrer_id
          AND zl.idempotency_key = 'referral-individual:' || q.recruit_id::text
      )
    ORDER BY q.referral_number
    LIMIT p_batch_size
  LOOP
    v_reward := CASE WHEN v_item.referral_number > 100 THEN 6 ELSE 1 END;
    PERFORM public.apply_player_zap_ledger_entry(
      p_referrer_id, 'credit', v_reward, 'referral_individual',
      v_item.recruit_id::text,
      'referral-individual:' || v_item.recruit_id::text,
      CASE WHEN v_item.referral_number > 100
        THEN 'Qualified referral reward: invite #' || v_item.referral_number::text || ' (6 ZAP)'
        ELSE 'Qualified referral reward: invite #' || v_item.referral_number::text || ' (1 ZAP)'
      END
    );
    v_processed := v_processed + 1;
  END LOOP;

  v_wallet := public.get_player_zap_wallet(p_referrer_id);
  RETURN jsonb_build_object(
    'success', true,
    'qualifiedReferralCount', v_total,
    'individualRewardsProcessed', v_processed,
    'hasMoreIndividualRewards', EXISTS (
      WITH qualified AS MATERIALIZED (
        SELECT rsn.recruit_id,
          row_number() OVER (ORDER BY rsn.created_at ASC, rsn.recruit_id ASC)::integer AS referral_number
        FROM public.referral_sub_nodes rsn
        WHERE rsn.referrer_id = p_referrer_id AND rsn.recruit_id IS NOT NULL
          AND app_private.player_qualifies_for_referral_milestones(rsn.recruit_id)
      )
      SELECT 1 FROM qualified q
      WHERE q.referral_number >= 25
        AND NOT EXISTS (
          SELECT 1 FROM app_private.zap_ledger zl
          WHERE zl.player_id = p_referrer_id
            AND zl.idempotency_key = 'referral-individual:' || q.recruit_id::text
        )
    ),
    'wallet', v_wallet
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
BEGIN
  IF p_player_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.players WHERE id = p_player_id) THEN
    RAISE EXCEPTION 'Player account was not found';
  END IF;
  v_individual := app_private.process_referral_individual_rewards(p_player_id, 50);

  SELECT count(DISTINCT recruit_id)::integer INTO v_count
  FROM public.referral_sub_nodes
  WHERE referrer_id = p_player_id AND recruit_id IS NOT NULL
    AND app_private.player_qualifies_for_referral_milestones(recruit_id);

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'threshold', m.threshold,
    'rewardZap', CASE WHEN c.claimed_at IS NOT NULL THEN c.reward_zap ELSE m.reward_zap END,
    'reached', v_count >= m.threshold,
    'claimedAt', c.claimed_at
  ) ORDER BY m.threshold), '[]'::jsonb)
  INTO v_milestones
  FROM (VALUES (25, 50::bigint), (50, 100::bigint), (75, 200::bigint), (100, 500::bigint))
    AS m(threshold, reward_zap)
  LEFT JOIN app_private.referral_milestone_claims c
    ON c.player_id = p_player_id AND c.referral_threshold = m.threshold;

  RETURN jsonb_build_object(
    'referralCount', v_count,
    'individualRewardPerReferral', 1,
    'individualRewardStartsAt', 25,
    'individualRewardAfter100', 6,
    'individualRewardsProcessed', coalesce((v_individual->>'individualRewardsProcessed')::integer, 0),
    'hasMoreIndividualRewards', coalesce((v_individual->>'hasMoreIndividualRewards')::boolean, false),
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
BEGIN
  IF p_player_id IS NULL THEN RAISE EXCEPTION 'Player account is required'; END IF;
  PERFORM 1 FROM public.players WHERE id = p_player_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player account was not found'; END IF;

  v_reward := CASE p_referral_threshold
    WHEN 25 THEN 50 WHEN 50 THEN 100 WHEN 75 THEN 200 WHEN 100 THEN 500 ELSE NULL END;
  IF v_reward IS NULL THEN RAISE EXCEPTION 'Unknown referral milestone'; END IF;

  SELECT count(DISTINCT recruit_id)::integer INTO v_count
  FROM public.referral_sub_nodes
  WHERE referrer_id = p_player_id AND recruit_id IS NOT NULL
    AND app_private.player_qualifies_for_referral_milestones(recruit_id);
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

GRANT EXECUTE ON FUNCTION public.get_player_referral_milestones(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.claim_player_referral_milestone(uuid, integer) TO authenticated, service_role;
