CREATE TABLE IF NOT EXISTS app_private.referral_kickback_auto_settlements (
  entry_id uuid PRIMARY KEY REFERENCES app_private.referral_kickback_entries(id),
  player_id uuid NOT NULL,
  amount numeric(24,6) NOT NULL CHECK (amount > 0),
  batch_id uuid NOT NULL,
  settled_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS referral_kickback_auto_settlements_batch_idx
  ON app_private.referral_kickback_auto_settlements(batch_id);

CREATE OR REPLACE FUNCTION app_private.settle_verified_referral_kickbacks_batch(p_batch_size integer DEFAULT 500)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
SET statement_timeout = '15s'
AS $function$
DECLARE
  v_batch_id uuid := gen_random_uuid();
  v_rows integer := 0;
  v_total numeric(24,6) := 0;
  v_players integer := 0;
BEGIN
  IF p_batch_size < 1 OR p_batch_size > 500 THEN
    RAISE EXCEPTION 'Batch size must be between 1 and 500';
  END IF;
  IF NOT pg_try_advisory_xact_lock(741852966) THEN
    RETURN jsonb_build_object('success', false, 'busy', true);
  END IF;
  WITH candidates AS MATERIALIZED (
    SELECT e.id, e.recipient_player_id AS player_id,
           (e.allocated_amount-e.claimed_amount)::numeric(24,6) AS amount,
           e.source_mining_reward_id,e.source_event_type,e.source_event_id
    FROM app_private.referral_kickback_entries e
    WHERE e.status='verified' AND e.allocated_amount>e.claimed_amount
    ORDER BY e.eligible_at,e.created_at,e.id
    LIMIT p_batch_size FOR UPDATE SKIP LOCKED
  ), marked AS (
    INSERT INTO app_private.referral_kickback_auto_settlements(entry_id,player_id,amount,batch_id)
    SELECT id,player_id,amount,v_batch_id FROM candidates
    ON CONFLICT(entry_id) DO NOTHING RETURNING entry_id,player_id,amount
  ), updated AS (
    UPDATE app_private.referral_kickback_entries e
    SET claimed_amount=e.claimed_amount+m.amount,updated_at=now()
    FROM marked m WHERE e.id=m.entry_id
    RETURNING e.id,e.recipient_player_id,e.source_mining_reward_id,e.source_event_type,e.source_event_id
  ), referral_events AS (
    INSERT INTO app_private.referral_kickback_ledger(entry_id,player_id,event_type,amount,source_mining_reward_id,source_event_type,source_event_id,metadata)
    SELECT u.id,u.recipient_player_id,'auto_settled',m.amount,u.source_mining_reward_id,u.source_event_type,u.source_event_id,
      jsonb_build_object('batch_id',v_batch_id,'method','automatic_verified_reward_settlement')
    FROM updated u JOIN marked m ON m.entry_id=u.id RETURNING amount
  ), totals AS (
    SELECT player_id,sum(amount)::numeric(24,6) AS amount FROM marked GROUP BY player_id
  ), balances AS (
    INSERT INTO public.player_economy(player_id,zp_balance,lifetime_zp,pending_kickback)
    SELECT player_id,amount,amount,0 FROM totals
    ON CONFLICT(player_id) DO UPDATE SET
      zp_balance=public.player_economy.zp_balance+EXCLUDED.zp_balance,
      lifetime_zp=public.player_economy.lifetime_zp+EXCLUDED.lifetime_zp,updated_at=now()
    RETURNING player_id,zp_balance
  ), economy_events AS (
    INSERT INTO public.economy_ledger(player_id,transaction_type,amount,balance_after,reference_id,description)
    SELECT t.player_id,'referral_kickback_auto_settlement',t.amount,b.zp_balance,v_batch_id::text,
      'Automatically credited verified referral rewards'
    FROM totals t JOIN balances b USING(player_id) RETURNING amount
  )
  SELECT count(*)::integer,coalesce(sum(amount),0),count(DISTINCT player_id)::integer
  INTO v_rows,v_total,v_players FROM marked;
  RETURN jsonb_build_object('success',true,'batchId',v_batch_id,'entriesSettled',v_rows,
    'playersCredited',v_players,'zpCredited',v_total,'complete',v_rows<p_batch_size);
END;
$function$;

REVOKE ALL ON FUNCTION app_private.settle_verified_referral_kickbacks_batch(integer)
  FROM PUBLIC, anon, authenticated;