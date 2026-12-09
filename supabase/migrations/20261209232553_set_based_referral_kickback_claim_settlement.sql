-- Set-based referral kickback settlement. A single account can have thousands of
-- tiny earned entries; processing each row in a PL/pgSQL loop made claims exceed
-- the production statement timeout. This keeps the same FIFO allocation, exact
-- amounts, immutable claim/ledger history, and idempotency behavior.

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
  v_balance numeric(18,2);
BEGIN
  IF p_player_id IS NULL
     OR nullif(trim(p_idempotency_key), '') IS NULL
     OR length(p_idempotency_key) > 128 THEN
    RAISE EXCEPTION 'A valid claim request is required';
  END IF;

  -- Never run the global allocator from a player claim. Allocation is a
  -- separate queue operation; claim only settles ZP already allocated.
  INSERT INTO public.player_economy (player_id, zp_balance, lifetime_zp, pending_kickback)
  VALUES (p_player_id, 0, 0, 0)
  ON CONFLICT (player_id) DO NOTHING;

  -- Serialize claims for this player, including retries with a different key.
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

  -- Lock claimable entries in FIFO order, calculate each entry's share with a
  -- running total, then update all rows and append their ledger events in one
  -- set-based operation instead of thousands of per-row PL/pgSQL iterations.
  WITH locked_entries AS MATERIALIZED (
    SELECT
      e.id,
      e.eligible_at,
      e.created_at,
      (e.allocated_amount - e.claimed_amount) AS available
    FROM app_private.referral_kickback_entries e
    WHERE e.recipient_player_id = p_player_id
      AND e.status <> 'reversed'
      AND e.allocated_amount > e.claimed_amount
    ORDER BY e.eligible_at ASC, e.created_at ASC, e.id ASC
    FOR UPDATE
  ),
  ranked_entries AS (
    SELECT
      id,
      available,
      coalesce(
        sum(available) OVER (
          ORDER BY eligible_at ASC, created_at ASC, id ASC
          ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
        ),
        0
      ) AS amount_before
    FROM locked_entries
  ),
  claim_portions AS (
    SELECT
      id,
      least(available, v_claim_amount - amount_before) AS take_amount
    FROM ranked_entries
    WHERE amount_before < v_claim_amount
  ),
  updated_entries AS (
    UPDATE app_private.referral_kickback_entries e
    SET claimed_amount = e.claimed_amount + p.take_amount,
        updated_at = now()
    FROM claim_portions p
    WHERE e.id = p.id
      AND p.take_amount > 0
    RETURNING
      e.id,
      e.recipient_player_id,
      e.source_mining_reward_id,
      e.source_event_type,
      e.source_event_id,
      (SELECT p2.take_amount FROM claim_portions p2 WHERE p2.id = e.id) AS claimed_piece
  )
  INSERT INTO app_private.referral_kickback_ledger (
    entry_id, player_id, event_type, amount, source_mining_reward_id,
    source_event_type, source_event_id, claim_id
  )
  SELECT
    u.id, p_player_id, 'claimed', u.claimed_piece,
    u.source_mining_reward_id, u.source_event_type, u.source_event_id, v_claim_id
  FROM updated_entries u;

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
