-- A referral is verified only after the referred player has completed all four trusted Fragment unlocks.
-- Fragment unlock sessions are durable evidence and remain completed after later mining/cooldown state changes.

ALTER TABLE public.referral_sub_nodes
  ADD COLUMN IF NOT EXISTS verification_status text NOT NULL DEFAULT 'pending',
  ADD COLUMN IF NOT EXISTS verified_at timestamptz;

ALTER TABLE public.referral_sub_nodes
  DROP CONSTRAINT IF EXISTS referral_sub_nodes_verification_status_check;
ALTER TABLE public.referral_sub_nodes
  ADD CONSTRAINT referral_sub_nodes_verification_status_check
  CHECK (verification_status IN ('pending', 'verified'));

CREATE INDEX IF NOT EXISTS referral_sub_nodes_verified_referrer_idx
  ON public.referral_sub_nodes (referrer_id, verification_status, created_at DESC);

CREATE OR REPLACE FUNCTION app_private.player_has_all_fragments(p_player_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
  SELECT p_player_id IS NOT NULL
     AND (
       SELECT count(DISTINCT s.fragment_id) = 4
       FROM public.fragment_unlock_sessions s
       WHERE s.player_id = p_player_id
         AND s.status = 'completed'
         AND s.fragment_id IN ('top', 'bottom', 'left', 'right')
     );
$function$;

REVOKE ALL ON FUNCTION app_private.player_has_all_fragments(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION app_private.refresh_referral_verification(p_player_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
BEGIN
  IF p_player_id IS NULL OR NOT app_private.player_has_all_fragments(p_player_id) THEN
    RETURN;
  END IF;

  UPDATE public.referral_sub_nodes
  SET verification_status = 'verified',
      verified_at = COALESCE(verified_at, now())
  WHERE recruit_id = p_player_id
    AND verification_status <> 'verified';
END;
$function$;

REVOKE ALL ON FUNCTION app_private.refresh_referral_verification(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION app_private.sync_referral_verification_on_registration()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
BEGIN
  PERFORM app_private.refresh_referral_verification(NEW.recruit_id);
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION app_private.sync_referral_verification_on_registration()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS referral_verify_after_registration ON public.referral_sub_nodes;
CREATE TRIGGER referral_verify_after_registration
AFTER INSERT ON public.referral_sub_nodes
FOR EACH ROW
EXECUTE FUNCTION app_private.sync_referral_verification_on_registration();

CREATE OR REPLACE FUNCTION app_private.sync_referral_verification_on_fragment_unlock()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
BEGIN
  IF NEW.status = 'completed' AND OLD.status IS DISTINCT FROM NEW.status THEN
    PERFORM app_private.refresh_referral_verification(NEW.player_id);
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION app_private.sync_referral_verification_on_fragment_unlock()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS referral_verify_after_fragment_unlock ON public.fragment_unlock_sessions;
CREATE TRIGGER referral_verify_after_fragment_unlock
AFTER UPDATE OF status ON public.fragment_unlock_sessions
FOR EACH ROW
WHEN (NEW.status = 'completed' AND OLD.status IS DISTINCT FROM NEW.status)
EXECUTE FUNCTION app_private.sync_referral_verification_on_fragment_unlock();

-- Backfill referrals whose recruits had already completed all four unlocks.
UPDATE public.referral_sub_nodes
SET verification_status = 'verified',
    verified_at = COALESCE(verified_at, now())
WHERE verification_status <> 'verified'
  AND app_private.player_has_all_fragments(recruit_id);

-- New direct and second-level kickbacks are generated only after the mining source
-- has completed all four trusted Fragment unlocks.
CREATE OR REPLACE FUNCTION app_private.record_referral_kickbacks_for_source(
  p_source_event_type text,
  p_source_event_id uuid,
  p_credited_at timestamptz
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
AS $function$
declare
  v_source_player_id uuid;
  v_source_amount numeric(30,9);
  v_earned_at timestamptz;
  v_direct_id uuid;
  v_second_id uuid;
  v_source_status text;
  v_config app_private.referral_kickback_config%rowtype;
  v_recipient record;
  v_recipient_status text;
  v_multiplier numeric(8,4);
  v_amount numeric(24,6);
  v_entry_id uuid;
  v_entry_status text;
  v_source_mining_reward_id uuid;
  v_credited_at timestamptz;
begin
  if p_source_event_id is null or p_credited_at is null then
    return;
  end if;

  case p_source_event_type
    when 'legacy_fragment' then
      select player_id, amount, earned_at
      into v_source_player_id, v_source_amount, v_earned_at
      from public.fragment_mining_rewards
      where id = p_source_event_id and credited_at is not null;
      v_source_mining_reward_id := p_source_event_id;
    when 'fragment_accrual' then
      select player_id, amount, earned_at
      into v_source_player_id, v_source_amount, v_earned_at
      from public.fragment_mining_accruals
      where id = p_source_event_id and credited_at is not null;
    when 'agent_rental' then
      select player_id, amount, period_end
      into v_source_player_id, v_source_amount, v_earned_at
      from public.agent_rental_zp_accruals
      where id = p_source_event_id;
    when 'temporary_agent' then
      select player_id, amount, period_end
      into v_source_player_id, v_source_amount, v_earned_at
      from app_private.player_reward_agent_zp_accruals
      where id = p_source_event_id;
    else
      raise exception 'Unsupported referral mining source';
  end case;

  if not found or v_source_player_id is null or v_source_amount <= 0 or v_earned_at is null then
    return;
  end if;

  -- A recruit must finish Top, Bottom, Left and Right before their mining
  -- can generate either direct or second-level referral kickbacks.
  if not app_private.player_has_all_fragments(v_source_player_id) then
    return;
  end if;

  v_credited_at := greatest(p_credited_at, v_earned_at);

  select status into v_source_status
  from app_private.referral_kickback_account_controls
  where player_id = v_source_player_id;
  if coalesce(v_source_status, 'active') <> 'active' then
    return;
  end if;

  select referrer_id into v_direct_id
  from public.referral_sub_nodes
  where recruit_id = v_source_player_id
    and created_at <= v_earned_at
  order by created_at asc
  limit 1;

  if v_direct_id is null or v_direct_id = v_source_player_id then
    return;
  end if;

  select referrer_id into v_second_id
  from public.referral_sub_nodes
  where recruit_id = v_direct_id
    and created_at <= v_earned_at
  order by created_at asc
  limit 1;

  select * into v_config
  from app_private.referral_kickback_config
  where singleton = true;

  if not found then
    return;
  end if;

  for v_recipient in
    select 1 as referral_level, v_direct_id as recipient_id, v_config.direct_rate as rate
    union all
    select 2, v_second_id, v_config.second_level_rate
    where v_second_id is not null and v_second_id <> v_direct_id
  loop
    if v_recipient.recipient_id is null
       or v_recipient.recipient_id = v_source_player_id then
      continue;
    end if;

    select status into v_recipient_status
    from app_private.referral_kickback_account_controls
    where player_id = v_recipient.recipient_id;

    if coalesce(v_recipient_status, 'active') = 'suspended' then
      continue;
    end if;
    v_entry_status := case when coalesce(v_recipient_status, 'active') = 'active'
      then 'pending' else 'held' end;

    v_multiplier := case when exists (
      select 1
      from public.player_agent_rentals r
      where r.player_id = v_recipient.recipient_id
        and r.agent_type = 'overclocked_core'
        and r.status = 'active'
        and r.starts_at <= v_earned_at
        and r.expires_at > v_earned_at
    ) then v_config.overclock_multiplier else 1 end;

    v_amount := round(v_source_amount * v_recipient.rate * v_multiplier, 6);
    if v_amount <= 0 then
      continue;
    end if;

    insert into app_private.referral_kickback_entries (
      recipient_player_id, source_player_id, source_mining_reward_id,
      source_event_type, source_event_id,
      referral_level, base_rate, overclock_multiplier, amount,
      eligible_at, status
    ) values (
      v_recipient.recipient_id, v_source_player_id, v_source_mining_reward_id,
      p_source_event_type, p_source_event_id,
      v_recipient.referral_level, v_recipient.rate, v_multiplier, v_amount,
      v_credited_at + make_interval(hours => v_config.pending_hours),
      v_entry_status
    )
    on conflict (source_event_type, source_event_id, recipient_player_id, referral_level)
    do nothing
    returning id into v_entry_id;

    if v_entry_id is not null then
      insert into app_private.referral_kickback_ledger (
        entry_id, player_id, event_type, amount, source_mining_reward_id,
        source_event_type, source_event_id, metadata
      ) values (
        v_entry_id, v_recipient.recipient_id,
        case when v_entry_status = 'held' then 'held' else 'accrued' end,
        v_amount, v_source_mining_reward_id,
        p_source_event_type, p_source_event_id,
        jsonb_build_object(
          'sourceEventType', p_source_event_type,
          'sourceEventId', p_source_event_id,
          'referralLevel', v_recipient.referral_level,
          'baseRate', v_recipient.rate,
          'overclockMultiplier', v_multiplier,
          'miningEarnedAt', v_earned_at,
          'miningCreditedAt', v_credited_at,
          'eligibleAt', v_credited_at + make_interval(hours => v_config.pending_hours)
        )
      );
    end if;
    v_entry_id := null;
  end loop;
end;
$function$;

REVOKE ALL ON FUNCTION app_private.record_referral_kickbacks_for_source(text,uuid,timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;

-- Referral milestone totals and claims count only recruits whose four unlocks are complete.
CREATE OR REPLACE FUNCTION public.get_player_referral_milestones(p_player_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
declare
  v_count integer;
  v_milestones jsonb;
begin
  if p_player_id is null or not exists (
    select 1 from public.players where id = p_player_id
  ) then
    raise exception 'Player account was not found';
  end if;

  select count(distinct recruit_id)::integer
    into v_count
  from public.referral_sub_nodes
  where referrer_id = p_player_id
    and recruit_id is not null
    and verification_status = 'verified'
    and app_private.player_has_all_fragments(recruit_id);

  select coalesce(jsonb_agg(jsonb_build_object(
    'threshold', m.threshold,
    'rewardZap', m.reward_zap,
    'reached', v_count >= m.threshold,
    'claimedAt', c.claimed_at
  ) order by m.threshold), '[]'::jsonb)
  into v_milestones
  from (values (3, 10::bigint), (10, 20::bigint), (25, 50::bigint))
    as m(threshold, reward_zap)
  left join app_private.referral_milestone_claims c
    on c.player_id = p_player_id
   and c.referral_threshold = m.threshold;

  return jsonb_build_object(
    'referralCount', v_count,
    'milestones', v_milestones
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.claim_player_referral_milestone(
  p_player_id uuid,
  p_referral_threshold integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, app_private, pg_temp
AS $function$
declare
  v_count integer;
  v_reward bigint;
  v_claimed_at timestamptz;
  v_credit jsonb;
  v_wallet jsonb;
begin
  if p_player_id is null then
    raise exception 'Player account is required';
  end if;

  perform 1
  from public.players
  where id = p_player_id
  for update;
  if not found then
    raise exception 'Player account was not found';
  end if;

  v_reward := case p_referral_threshold
    when 3 then 10
    when 10 then 20
    when 25 then 50
    else null
  end;
  if v_reward is null then
    raise exception 'Unknown referral milestone';
  end if;

  select count(distinct recruit_id)::integer
    into v_count
  from public.referral_sub_nodes
  where referrer_id = p_player_id
    and recruit_id is not null
    and verification_status = 'verified'
    and app_private.player_has_all_fragments(recruit_id);

  if v_count < p_referral_threshold then
    raise exception 'Referral milestone has not been reached';
  end if;

  select claimed_at into v_claimed_at
  from app_private.referral_milestone_claims
  where player_id = p_player_id
    and referral_threshold = p_referral_threshold;

  if found then
    v_wallet := public.get_player_zap_wallet(p_player_id);
    return jsonb_build_object(
      'success', true,
      'alreadyClaimed', true,
      'threshold', p_referral_threshold,
      'rewardZap', v_reward,
      'referralCount', v_count,
      'claimedAt', v_claimed_at,
      'wallet', v_wallet
    );
  end if;

  v_credit := public.apply_player_zap_ledger_entry(
    p_player_id,
    'credit',
    v_reward,
    'referral_milestone',
    'referral-milestone:' || p_referral_threshold::text,
    'referral-milestone:' || p_player_id::text || ':' || p_referral_threshold::text,
    'Referral milestone reward: ' || p_referral_threshold::text || ' verified referrals'
  );

  insert into app_private.referral_milestone_claims (
    player_id, referral_threshold, reward_zap
  ) values (
    p_player_id, p_referral_threshold, v_reward
  )
  returning claimed_at into v_claimed_at;

  v_wallet := public.get_player_zap_wallet(p_player_id);
  return jsonb_build_object(
    'success', true,
    'alreadyClaimed', false,
    'threshold', p_referral_threshold,
    'rewardZap', v_reward,
    'referralCount', v_count,
    'claimedAt', v_claimed_at,
    'ledgerEntry', v_credit,
    'wallet', v_wallet
  );
end;
$function$;

REVOKE ALL ON FUNCTION public.get_player_referral_milestones(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_player_referral_milestone(uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_player_referral_milestones(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_player_referral_milestone(uuid, integer) TO service_role;
