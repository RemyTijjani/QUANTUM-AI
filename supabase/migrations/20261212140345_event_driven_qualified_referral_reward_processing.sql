CREATE OR REPLACE FUNCTION app_private.process_referral_rewards_for_recruit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
AS $function$
DECLARE
  v_referrer_id uuid;
BEGIN
  IF NEW.player_id IS NULL THEN RETURN NEW; END IF;
  SELECT rsn.referrer_id INTO v_referrer_id
  FROM public.referral_sub_nodes rsn
  WHERE rsn.recruit_id = NEW.player_id LIMIT 1;

  IF v_referrer_id IS NULL
     OR EXISTS (SELECT 1 FROM app_private.referral_qualification_events qe WHERE qe.recruit_id = NEW.player_id)
     OR NOT app_private.player_qualifies_for_referral_milestones(NEW.player_id) THEN
    RETURN NEW;
  END IF;

  BEGIN
    PERFORM app_private.process_referral_individual_rewards(v_referrer_id, 50);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'Referral reward processing deferred for recruit %: %', NEW.player_id, SQLERRM;
  END;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION app_private.process_referral_rewards_for_recruit() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION app_private.process_referral_rewards_for_new_relationship()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
AS $function$
BEGIN
  IF NEW.referrer_id IS NOT NULL AND NEW.recruit_id IS NOT NULL
     AND app_private.player_qualifies_for_referral_milestones(NEW.recruit_id)
     AND NOT EXISTS (SELECT 1 FROM app_private.referral_qualification_events qe WHERE qe.recruit_id = NEW.recruit_id) THEN
    BEGIN
      PERFORM app_private.process_referral_individual_rewards(NEW.referrer_id, 50);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'Referral reward processing deferred for new relationship %: %', NEW.recruit_id, SQLERRM;
    END;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION app_private.process_referral_rewards_for_new_relationship() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS referral_rewards_after_registration ON public.referral_sub_nodes;
CREATE TRIGGER referral_rewards_after_registration
AFTER INSERT ON public.referral_sub_nodes
FOR EACH ROW EXECUTE FUNCTION app_private.process_referral_rewards_for_new_relationship();

DROP TRIGGER IF EXISTS referral_reward_after_mission_claim ON public.telegram_mission_claims;
CREATE TRIGGER referral_reward_after_mission_claim
AFTER INSERT ON public.telegram_mission_claims
FOR EACH ROW EXECUTE FUNCTION app_private.process_referral_rewards_for_recruit();

DROP TRIGGER IF EXISTS referral_reward_after_active_day ON app_private.referral_mining_active_days;
CREATE TRIGGER referral_reward_after_active_day
AFTER INSERT ON app_private.referral_mining_active_days
FOR EACH ROW EXECUTE FUNCTION app_private.process_referral_rewards_for_recruit();

CREATE OR REPLACE FUNCTION app_private.sync_referral_verification_on_fragment_unlock()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'app_private', 'pg_temp'
AS $function$
DECLARE
  v_referrer_id uuid;
BEGIN
  IF NEW.status = 'completed' AND OLD.status IS DISTINCT FROM NEW.status THEN
    PERFORM app_private.refresh_referral_verification(NEW.player_id);
    SELECT rsn.referrer_id INTO v_referrer_id
    FROM public.referral_sub_nodes rsn
    WHERE rsn.recruit_id = NEW.player_id LIMIT 1;

    IF v_referrer_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM app_private.referral_qualification_events qe WHERE qe.recruit_id = NEW.player_id)
       AND app_private.player_qualifies_for_referral_milestones(NEW.player_id) THEN
      BEGIN
        PERFORM app_private.process_referral_individual_rewards(v_referrer_id, 50);
      EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'Referral reward processing deferred after fragment unlock for recruit %: %', NEW.player_id, SQLERRM;
      END;
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
