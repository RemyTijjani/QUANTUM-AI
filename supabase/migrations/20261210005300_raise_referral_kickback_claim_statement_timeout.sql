-- The claim RPC settles a large historical queue in one atomic transaction.
-- Give this function enough time to complete its indexed, set-based settlement.
ALTER FUNCTION app_private.claim_player_referral_kickbacks(uuid, text)
SET statement_timeout = '60s';
