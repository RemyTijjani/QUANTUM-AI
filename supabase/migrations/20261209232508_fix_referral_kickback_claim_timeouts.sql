-- Keep referral kickback claims independent from the global allocation queue.
-- The allocator processes the shared queue and must run from its own background/admin
-- workflow; invoking it on every player claim caused statement timeouts at production scale.
-- Preserve claim idempotency, player row locking, ledger writes, and existing balances.

CREATE INDEX IF NOT EXISTS referral_kickback_entries_claimable_player_idx
  ON app_private.referral_kickback_entries
    (recipient_player_id, eligible_at, created_at, id)
  WHERE status <> 'reversed'
    AND allocated_amount > claimed_amount;

CREATE OR REPLACE FUNCTION app_private.claim_player_referral_kickbacks(
  p_player_id uuid,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
AS $function$
DECLARE
  v_existing app_private.referral_kickback_claims%rowtype;
  v_claim_id uuid;
  v_claim_amount numeric(24,6);
  v_remaining numeric(24,6);
  v_take numeric(24,6);
  v_entry app_private.referral_kickback_entries%rowtype;
  v_balance numeric(18,2);
BEGIN
  IF p_player_id IS NULL
     OR nullif(trim(p_idempotency_key), '') IS NULL
     OR length(p_idempotency_key) > 128 THEN
    RAISE EXCEPTION 'A valid claim request is required';
  END IF;

  -- Do not run the global allocator here. It may scan hundreds of thousands of
  -- shared entries and is not required to claim amounts already allocated to
  -- this player. Allocation remains handled by the existing allocator workflow.

  INSERT INTO public.player_economy (player_id, zp_balance, lifetime_zp, pending_kickback)
  VALUES (p_player_id, 0, 0, 0)
  ON CONFLICT (player_id) DO NOTHING;

  PERFORM 1
  FROM public.player_economy
  WHERE player_id = p_player_id
  FOR UPDATE;

  SELECT *
  INTO v_existing
  FROM app_private.referral_kickback_claims
  WHERE player_id = p_player_id
    AND idempotency_key = trim(p_idempotency_key);

  IF FOUND THEN
    SELECT zp_balance
    INTO v_balance
    FROM public.player_economy
    WHERE player_id = p_player_id;

    RETURN jsonb_build_object(
      'success', true,
      'alreadyClaimed', true,
      'claimId', v_existing.id,
      'claimedZp', v_existing.amount,
      'zpBalance', v_balance
    );
  END IF;

  SELECT floor(coalesce(sum(allocated_amount - claimed_amount), 0))
  INTO v_claim_amount
  FROM app_private.referral_kickback_entries
  WHERE recipient_player_id = p_player_id
    AND status <> 'reversed'
    AND allocated_amount > claimed_amount;

  IF v_claim_amount < 1 THEN
    RETURN jsonb_build_object('success', false, 'reason', 'no_whole_zp_available');
  END IF;

  INSERT INTO app_private.referral_kickback_claims (
    player_id, idempotency_key, amount
  )
  VALUES (
    p_player_id, trim(p_idempotency_key), v_claim_amount
  )
  RETURNING id INTO v_claim_id;

  v_remaining := v_claim_amount;

  FOR v_entry IN
    SELECT *
    FROM app_private.referral_kickback_entries
    WHERE recipient_player_id = p_player_id
      AND status <> 'reversed'
      AND allocated_amount > claimed_amount
    ORDER BY eligible_at ASC, created_at ASC, id ASC
    FOR UPDATE
  LOOP
    EXIT WHEN v_remaining <= 0;

    v_take := least(
      v_entry.allocated_amount - v_entry.claimed_amount,
      v_remaining
    );

    IF v_take <= 0 THEN
      CONTINUE;
    END IF;

    UPDATE app_private.referral_kickback_entries
    SET claimed_amount = claimed_amount + v_take,
        updated_at = now()
    WHERE id = v_entry.id;

    INSERT INTO app_private.referral_kickback_ledger (
      entry_id, player_id, event_type, amount, source_mining_reward_id,
      source_event_type, source_event_id, claim_id
    )
    VALUES (
      v_entry.id, p_player_id, 'claimed', v_take,
      v_entry.source_mining_reward_id, v_entry.source_event_type,
      v_entry.source_event_id, v_claim_id
    );

    v_remaining := v_remaining - v_take;
  END LOOP;

  UPDATE public.player_economy
  SET zp_balance = zp_balance + v_claim_amount,
      lifetime_zp = lifetime_zp + v_claim_amount,
      updated_at = now()
  WHERE player_id = p_player_id
  RETURNING zp_balance INTO v_balance;

  INSERT INTO public.economy_ledger (
    player_id, transaction_type, amount, balance_after, reference_id, description
  )
  VALUES (
    p_player_id, 'referral_kickback_claim', v_claim_amount, v_balance,
    v_claim_id::text, 'Manually claimed verified referral kickbacks'
  );

  RETURN jsonb_build_object(
    'success', true,
    'alreadyClaimed', false,
    'claimId', v_claim_id,
    'claimedZp', v_claim_amount,
    'zpBalance', v_balance
  );
END;
$function$;
