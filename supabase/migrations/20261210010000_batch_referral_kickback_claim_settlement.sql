ALTER TABLE app_private.referral_kickback_claims
  ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'completed',
  ADD COLUMN IF NOT EXISTS processed_amount numeric(24,6) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS processed_entries integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS completed_at timestamptz;

UPDATE app_private.referral_kickback_claims
SET processed_amount = amount,
    status = 'completed',
    completed_at = coalesce(completed_at, created_at)
WHERE status = 'completed'
  AND processed_amount = 0;

ALTER TABLE app_private.referral_kickback_claims
  ADD CONSTRAINT referral_kickback_claims_status_check
    CHECK (status IN ('processing', 'completed')),
  ADD CONSTRAINT referral_kickback_claims_processed_amount_check
    CHECK (processed_amount >= 0 AND processed_amount <= amount),
  ADD CONSTRAINT referral_kickback_claims_processed_entries_check
    CHECK (processed_entries >= 0);

CREATE UNIQUE INDEX referral_kickback_claims_one_active_per_player_idx
  ON app_private.referral_kickback_claims (player_id)
  WHERE status = 'processing';

CREATE OR REPLACE FUNCTION app_private.claim_player_referral_kickbacks(
  p_player_id uuid,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
SET statement_timeout TO '15s'
AS $function$
DECLARE
  v_claim app_private.referral_kickback_claims%rowtype;
  v_claim_id uuid;
  v_batch_amount numeric(24,6) := 0;
  v_batch_entries integer := 0;
  v_processed_amount numeric(24,6);
  v_processed_entries integer;
  v_balance numeric(18,2);
BEGIN
  IF p_player_id IS NULL
     OR nullif(trim(p_idempotency_key), '') IS NULL
     OR length(p_idempotency_key) > 128 THEN
    RAISE EXCEPTION 'A valid claim request is required';
  END IF;

  INSERT INTO public.player_economy (player_id, zp_balance, lifetime_zp, pending_kickback)
  VALUES (p_player_id, 0, 0, 0)
  ON CONFLICT (player_id) DO NOTHING;

  PERFORM 1
  FROM public.player_economy
  WHERE player_id = p_player_id
  FOR UPDATE;

  SELECT *
  INTO v_claim
  FROM app_private.referral_kickback_claims
  WHERE player_id = p_player_id
    AND idempotency_key = trim(p_idempotency_key)
  FOR UPDATE;

  IF FOUND AND v_claim.status = 'completed' THEN
    SELECT zp_balance INTO v_balance
    FROM public.player_economy
    WHERE player_id = p_player_id;

    RETURN jsonb_build_object(
      'success', true,
      'alreadyClaimed', true,
      'claimId', v_claim.id,
      'claimedZp', v_claim.amount,
      'zpBalance', v_balance
    );
  END IF;

  IF NOT FOUND THEN
    SELECT *
    INTO v_claim
    FROM app_private.referral_kickback_claims
    WHERE player_id = p_player_id
      AND status = 'processing'
    ORDER BY created_at ASC
    LIMIT 1
    FOR UPDATE;
  END IF;

  IF v_claim.id IS NULL THEN
    SELECT floor(coalesce(sum(allocated_amount - claimed_amount), 0))
    INTO v_processed_amount
    FROM app_private.referral_kickback_entries
    WHERE recipient_player_id = p_player_id
      AND status <> 'reversed'
      AND allocated_amount > claimed_amount;

    IF coalesce(v_processed_amount, 0) < 1 THEN
      RETURN jsonb_build_object('success', false, 'reason', 'no_whole_zp_available');
    END IF;

    INSERT INTO app_private.referral_kickback_claims (
      player_id, idempotency_key, amount, status, processed_amount, processed_entries
    )
    VALUES (
      p_player_id, trim(p_idempotency_key), v_processed_amount, 'processing', 0, 0
    )
    RETURNING * INTO v_claim;
  END IF;

  v_claim_id := v_claim.id;

  WITH locked_entries AS MATERIALIZED (
    SELECT e.id, e.eligible_at, e.created_at,
           (e.allocated_amount - e.claimed_amount) AS available,
           e.source_mining_reward_id, e.source_event_type, e.source_event_id
    FROM app_private.referral_kickback_entries e
    WHERE e.recipient_player_id = p_player_id
      AND e.status <> 'reversed'
      AND e.allocated_amount > e.claimed_amount
    ORDER BY e.eligible_at ASC, e.created_at ASC, e.id ASC
    LIMIT 500
    FOR UPDATE
  ),
  ranked_entries AS (
    SELECT id, available, source_mining_reward_id, source_event_type, source_event_id,
      coalesce(sum(available) OVER (
        ORDER BY eligible_at ASC, created_at ASC, id ASC
        ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
      ), 0) AS amount_before
    FROM locked_entries
  ),
  claim_portions AS MATERIALIZED (
    SELECT id, source_mining_reward_id, source_event_type, source_event_id,
      least(available, v_claim.amount - v_claim.processed_amount - amount_before) AS take_amount
    FROM ranked_entries
    WHERE amount_before < v_claim.amount - v_claim.processed_amount
  ),
  updated_entries AS (
    UPDATE app_private.referral_kickback_entries e
    SET claimed_amount = e.claimed_amount + p.take_amount,
        updated_at = now()
    FROM claim_portions p
    WHERE e.id = p.id
      AND p.take_amount > 0
    RETURNING e.id, e.source_mining_reward_id, e.source_event_type, e.source_event_id
  ),
  inserted_ledger AS (
    INSERT INTO app_private.referral_kickback_ledger (
      entry_id, player_id, event_type, amount, source_mining_reward_id,
      source_event_type, source_event_id, claim_id
    )
    SELECT u.id, p_player_id, 'claimed', p.take_amount, u.source_mining_reward_id,
           u.source_event_type, u.source_event_id, v_claim_id
    FROM updated_entries u
    JOIN claim_portions p ON p.id = u.id
    WHERE p.take_amount > 0
    RETURNING amount
  )
  SELECT coalesce(sum(amount), 0), count(*)::integer
  INTO v_batch_amount, v_batch_entries
  FROM inserted_ledger;

  IF v_batch_entries = 0 AND v_claim.processed_amount < v_claim.amount THEN
    RAISE EXCEPTION 'Referral claim batch found no remaining eligible entries';
  END IF;

  UPDATE app_private.referral_kickback_claims
  SET processed_amount = processed_amount + v_batch_amount,
      processed_entries = processed_entries + v_batch_entries
  WHERE id = v_claim_id
  RETURNING processed_amount, processed_entries
  INTO v_processed_amount, v_processed_entries;

  IF v_processed_amount >= v_claim.amount THEN
    UPDATE app_private.referral_kickback_claims
    SET status = 'completed',
        completed_at = now()
    WHERE id = v_claim_id;

    UPDATE public.player_economy
    SET zp_balance = zp_balance + v_claim.amount,
        lifetime_zp = lifetime_zp + v_claim.amount,
        updated_at = now()
    WHERE player_id = p_player_id
    RETURNING zp_balance INTO v_balance;

    INSERT INTO public.economy_ledger (
      player_id, transaction_type, amount, balance_after, reference_id, description
    )
    VALUES (
      p_player_id, 'referral_kickback_claim', v_claim.amount, v_balance,
      v_claim_id::text, 'Manually claimed verified referral kickbacks'
    );

    RETURN jsonb_build_object(
      'success', true,
      'alreadyClaimed', false,
      'claimId', v_claim_id,
      'claimedZp', v_claim.amount,
      'zpBalance', v_balance,
      'processedEntries', v_processed_entries
    );
  END IF;

  RETURN jsonb_build_object(
    'success', false,
    'processing', true,
    'claimId', v_claim_id,
    'processedZp', v_processed_amount,
    'totalZp', v_claim.amount,
    'processedEntries', v_processed_entries
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.claim_player_referral_kickbacks(
  p_player_id uuid,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
SET statement_timeout TO '15s'
AS $function$
BEGIN
  RETURN app_private.claim_player_referral_kickbacks(p_player_id, p_idempotency_key);
END;
$function$;

REVOKE ALL ON FUNCTION app_private.claim_player_referral_kickbacks(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_player_referral_kickbacks(uuid, text) TO service_role;
