-- Apply the longer timeout at the exposed PostgREST RPC boundary as well
-- as the private implementation, so the outer API statement inherits it.
ALTER FUNCTION public.claim_player_referral_kickbacks(uuid, text)
SET statement_timeout = '60s';
