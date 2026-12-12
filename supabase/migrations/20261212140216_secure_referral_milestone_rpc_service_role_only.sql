REVOKE ALL ON FUNCTION public.get_player_referral_milestones(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_player_referral_milestone(uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_player_referral_milestones(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_player_referral_milestone(uuid, integer) TO service_role;
ALTER TABLE app_private.referral_qualification_events ENABLE ROW LEVEL SECURITY;
