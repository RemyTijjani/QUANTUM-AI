REVOKE ALL ON FUNCTION public.claim_player_referral_kickbacks(uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION app_private.claim_player_referral_kickbacks(uuid, text) FROM PUBLIC, anon, authenticated;
