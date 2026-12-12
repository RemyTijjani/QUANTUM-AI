CREATE OR REPLACE FUNCTION app_private.process_matured_referral_kickbacks_batch(p_batch_size integer DEFAULT 200)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
SET statement_timeout = '15s'
AS $function$
DECLARE
  v_month date;
  v_budget app_private.referral_kickback_month_budgets%rowtype;
  v_remaining numeric(24,6);
  v_verified integer := 0;
  v_allocated numeric(24,6) := 0;
  v_settlement jsonb;
BEGIN
  IF p_batch_size IS NULL OR p_batch_size < 1 OR p_batch_size > 200 THEN
    RAISE EXCEPTION 'Batch size must be between 1 and 200';
  END IF;
  IF NOT pg_try_advisory_xact_lock(741852967) THEN
    RETURN jsonb_build_object('success', false, 'busy', true);
  END IF;

  v_month := app_private.ensure_referral_kickback_month();
  SELECT * INTO v_budget
  FROM app_private.referral_kickback_month_budgets
  WHERE month_start = v_month FOR UPDATE;
  v_remaining := GREATEST(v_budget.budget_zp - v_budget.allocated_zp, 0);

  WITH candidates AS MATERIALIZED (
    SELECT e.id
    FROM app_private.referral_kickback_entries e
    WHERE e.status = 'pending' AND e.eligible_at <= now()
      AND COALESCE((SELECT c.status FROM app_private.referral_kickback_account_controls c
                    WHERE c.player_id = e.recipient_player_id), 'active') = 'active'
    ORDER BY e.eligible_at, e.created_at, e.id
    LIMIT p_batch_size FOR UPDATE OF e SKIP LOCKED
  ),
  updated AS (
    UPDATE app_private.referral_kickback_entries e
    SET status = 'verified', updated_at = now()
    FROM candidates c
    WHERE e.id = c.id AND e.status = 'pending'
    RETURNING e.id, e.recipient_player_id, e.amount, e.source_mining_reward_id,
              e.source_event_type, e.source_event_id
  ),
  inserted AS (
    INSERT INTO app_private.referral_kickback_ledger (
      entry_id, player_id, event_type, amount, source_mining_reward_id,
      source_event_type, source_event_id, metadata
    )
    SELECT u.id, u.recipient_player_id, 'verified', u.amount,
           u.source_mining_reward_id, u.source_event_type, u.source_event_id,
           jsonb_build_object('method', 'bounded_pending_maturation', 'verified_at', now())
    FROM updated u
    WHERE NOT EXISTS (
      SELECT 1 FROM app_private.referral_kickback_ledger l
      WHERE l.entry_id = u.id AND l.event_type = 'verified'
    )
    RETURNING id
  )
  SELECT count(*)::integer INTO v_verified FROM updated;

  IF v_remaining > 0 THEN
    WITH candidates AS MATERIALIZED (
      SELECT e.id, e.eligible_at, e.created_at,
             (e.amount - e.allocated_amount)::numeric(24,6) AS available,
             e.recipient_player_id, e.source_mining_reward_id,
             e.source_event_type, e.source_event_id
      FROM app_private.referral_kickback_entries e
      WHERE e.status = 'verified' AND e.eligible_at <= now()
        AND e.allocated_amount < e.amount
        AND COALESCE((SELECT c.status FROM app_private.referral_kickback_account_controls c
                      WHERE c.player_id = e.recipient_player_id), 'active') = 'active'
      ORDER BY e.eligible_at, e.created_at, e.id
      LIMIT p_batch_size FOR UPDATE OF e SKIP LOCKED
    ),
    ranked AS (
      SELECT c.*,
        COALESCE(SUM(c.available) OVER (
          ORDER BY c.eligible_at, c.created_at, c.id
          ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
        ), 0)::numeric(24,6) AS amount_before
      FROM candidates c
    ),
    portions AS (
      SELECT r.*,
        LEAST(r.available, GREATEST(v_remaining - r.amount_before, 0))::numeric(24,6) AS take_amount
      FROM ranked r WHERE r.amount_before < v_remaining
    ),
    updated AS (
      UPDATE app_private.referral_kickback_entries e
      SET allocated_amount = e.allocated_amount + p.take_amount, updated_at = now()
      FROM portions p
      WHERE e.id = p.id AND p.take_amount > 0
      RETURNING e.id, e.recipient_player_id, e.source_mining_reward_id,
                e.source_event_type, e.source_event_id
    ),
    inserted AS (
      INSERT INTO app_private.referral_kickback_ledger (
        entry_id, player_id, event_type, amount, source_mining_reward_id,
        source_event_type, source_event_id, budget_month, metadata
      )
      SELECT u.id, u.recipient_player_id, 'allocated', p.take_amount,
             u.source_mining_reward_id, u.source_event_type, u.source_event_id,
             v_month, jsonb_build_object('method', 'bounded_pending_maturation')
      FROM updated u JOIN portions p ON p.id = u.id
      RETURNING amount
    )
    SELECT COALESCE(SUM(amount), 0)::numeric(24,6)
    INTO v_allocated FROM inserted;
  END IF;

  IF v_allocated > 0 THEN
    UPDATE app_private.referral_kickback_month_budgets
    SET allocated_zp = allocated_zp + v_allocated, updated_at = now()
    WHERE month_start = v_month;
  END IF;

  v_settlement := app_private.settle_verified_referral_kickbacks_batch(500);
  RETURN jsonb_build_object('success', true, 'verifiedEntries', v_verified,
    'allocatedZp', v_allocated, 'settlement', v_settlement,
    'batchLimit', p_batch_size, 'monthStart', v_month);
END;
$function$;

REVOKE ALL ON FUNCTION app_private.process_matured_referral_kickbacks_batch(integer)
  FROM PUBLIC, anon, authenticated, service_role;