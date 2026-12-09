-- Preserve the exact reward previously credited for already-claimed milestones.
-- New, unclaimed 10-referral milestones pay 25 ZAP; historical 20-ZAP claims remain unchanged.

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
    'threshold', m.threshold,
    'rewardZap', CASE WHEN c.claimed_at IS NOT NULL THEN c.reward_zap ELSE m.reward_zap END,
    'reached', v_count >= m.threshold,
    'claimedAt', c.claimed_at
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
  v_claimed_reward bigint;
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

  SELECT claimed_at, reward_zap INTO v_claimed_at, v_claimed_reward
  FROM app_private.referral_milestone_claims
  WHERE player_id = p_player_id AND referral_threshold = p_referral_threshold;

  IF FOUND THEN
    v_wallet := public.get_player_zap_wallet(p_player_id);
    RETURN jsonb_build_object(
      'success', true, 'alreadyClaimed', true,
      'threshold', p_referral_threshold, 'rewardZap', v_claimed_reward,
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
