import { useEffect, useState } from 'react';
import { Copy, Gift, Share2, Users } from 'lucide-react';
import { buildReferralLink } from '@/lib/referral';
import { openTelegramLink } from '@/lib/telegram';
import { supabase } from '@/lib/supabase';
import type { GameState } from '@/lib/game/state';
import type { Notify } from '@/hooks/useToast';
import MilestonesList from '@/components/network/MilestonesList';
import { claimReferralMilestone, fetchReferralMilestones } from '@/lib/economy/referralMilestones';
import type { ReferralMilestoneSummary } from '@/lib/economy/referralMilestones';

interface NetworkTabProps {
  state: GameState;
  notify: Notify;
  onRefreshVerifiedEconomy?: () => Promise<void>;
}

interface VerifiedReferral {
  id: string;
  recruit_code: string;
  recruit_name: string;
  created_at: string;
  verification_status: 'pending' | 'verified';
}

const SHARE_TEXT = 'Mine ZP with me in ZORD Autonomous Agent — Total Group Dominion';

export default function NetworkTab({ state, notify, onRefreshVerifiedEconomy }: NetworkTabProps) {
  const link = buildReferralLink(state.referralCode);
  const [referrals, setReferrals] = useState<VerifiedReferral[]>([]);
  const [loadingReferrals, setLoadingReferrals] = useState(true);
  const [referralError, setReferralError] = useState(false);
  const [milestoneSummary, setMilestoneSummary] = useState<ReferralMilestoneSummary | null>(null);
  const [milestoneLoading, setMilestoneLoading] = useState(true);
  const [milestoneError, setMilestoneError] = useState(false);
  const [claimingMilestone, setClaimingMilestone] = useState<number | null>(null);

  useEffect(() => {
    let cancelled = false;
    const loadReferrals = async () => {
      setLoadingReferrals(true);
      try {
        const { data, error } = await supabase
          .from('referral_sub_nodes')
          .select('id, recruit_code, recruit_name, created_at, verification_status')
          .order('created_at', { ascending: false });
        if (cancelled) return;
        if (error) {
          setReferralError(true);
          setReferrals([]);
        } else {
          setReferralError(false);
          setReferrals((data ?? []) as VerifiedReferral[]);
        }
      } catch {
        if (cancelled) return;
        setReferralError(true);
        setReferrals([]);
      } finally {
        if (!cancelled) setLoadingReferrals(false);
      }
    };
    void loadReferrals();
    return () => { cancelled = true; };
  }, []);

  useEffect(() => {
    let cancelled = false;
    const loadMilestones = async () => {
      setMilestoneLoading(true);
      try {
        const summary = await fetchReferralMilestones();
        if (cancelled) return;
        setMilestoneSummary(summary);
        setMilestoneError(false);
      } catch {
        if (cancelled) return;
        setMilestoneError(true);
      } finally {
        if (!cancelled) setMilestoneLoading(false);
      }
    };
    void loadMilestones();
    return () => { cancelled = true; };
  }, []);

  const handleClaimMilestone = async (threshold: number) => {
    if (claimingMilestone !== null) return;
    setClaimingMilestone(threshold);
    try {
      const summary = await claimReferralMilestone(threshold);
      setMilestoneSummary(summary);
      let balanceRefreshFailed = false;
      try {
        await onRefreshVerifiedEconomy?.();
      } catch {
        balanceRefreshFailed = true;
      }
      notify(
        balanceRefreshFailed
          ? `Milestone reward claimed in ZAP for ${threshold} referrals. Your balance could not refresh; reopen Core or refresh later.`
          : `Referral milestone claimed: ${threshold} referrals reward credited in ZAP.`,
        balanceRefreshFailed ? 'error' : 'success',
      );
    } catch (error) {
      notify(error instanceof Error ? error.message : 'Could not claim this referral milestone.', 'error');
      try {
        setMilestoneSummary(await fetchReferralMilestones());
      } catch {
        setMilestoneError(true);
      }
    } finally {
      setClaimingMilestone(null);
    }
  };

  const copyLink = async () => {
    try {
      await navigator.clipboard.writeText(link);
      notify('Uplink link copied to clipboard');
    } catch {
      notify('Clipboard is blocked here. Select the link and copy it manually.', 'error');
    }
  };

  const shareLink = () => {
    const url = `https://t.me/share/url?url=${encodeURIComponent(link)}&text=${encodeURIComponent(SHARE_TEXT)}`;
    openTelegramLink(url);
  };

  const verifiedReferralCount = referrals.filter((referral) => referral.verification_status === 'verified').length;
  const pendingReferralCount = referrals.length - verifiedReferralCount;
  return (
    <div className="min-w-0 space-y-5 pb-3 sm:space-y-6 sm:pb-2">
      <section className="panel min-w-0 space-y-4 p-4 sm:p-5">
        <div>
          <p className="label">Referral uplink</p>
          <h2 className="title mt-1">Recruit operatives</h2>
          <p className="mt-2 font-mono text-[11px] leading-relaxed text-neon-500">
            Invite friends to ZORD and earn rewards.
          </p>
        </div>

        <input
          readOnly
          value={link}
          aria-label="Referral link"
          onFocus={(event) => event.currentTarget.select()}
          className="w-full min-w-0 select-text break-all rounded-lg border border-neon/30 bg-black/50 px-3 py-3 font-mono text-[10px] leading-relaxed text-neon-300 outline-none focus:border-neon/70 sm:text-[11px]"
        />

        <div className="grid grid-cols-2 gap-2.5 sm:gap-3">
          <button type="button" onClick={copyLink} className="btn-ghost min-h-11 justify-center gap-2">
            <Copy size={14} /> Copy
          </button>
          <button type="button" onClick={shareLink} className="btn-cyan min-h-11 justify-center gap-2">
            <Share2 size={14} /> Share
          </button>
        </div>

        <div className="min-w-0 space-y-2 rounded-lg border border-neon/20 bg-black/20 p-3 sm:p-4">
          <div className="flex items-center gap-2">
            <Gift size={15} className="text-neon-300" />
            <p className="label">New referral rewards</p>
          </div>
          <p className="font-mono text-[10px] leading-relaxed text-neon-400">
            Every qualified invite from #25 earns 1 ZAP. From invite #101 onward, each qualified invite earns 6 ZAP.
          </p>
          <p className="font-mono text-[10px] leading-relaxed text-neon-500">
            Milestone bonuses are additional: 25 invites +50 ZAP, 50 +100 ZAP, 75 +200 ZAP, and 100 +500 ZAP.
          </p>
        </div>
      </section>

      <section className="space-y-3">
        <div className="px-1">
          <p className="label">Network milestones</p>
          <h2 className="title mt-1">Milestone progress</h2>
        </div>
        {milestoneLoading ? (
          <p className="panel px-4 py-5 font-mono text-xs text-neon-500">Loading milestones...</p>
        ) : milestoneError || !milestoneSummary ? (
          <p className="panel px-4 py-5 font-mono text-xs text-amber-300">Milestones unavailable. Please try again.</p>
        ) : (
          <MilestonesList
            referralCount={milestoneSummary.referralCount}
            milestones={milestoneSummary.milestones}
            claimingThreshold={claimingMilestone}
            onClaim={handleClaimMilestone}
          />
        )}
      </section>

      <section className="space-y-3">
        <div className="flex items-end justify-between px-1">
          <div>
            <p className="label">Referral progress</p>
            <h2 className="title mt-1 flex items-center gap-2">
              <Users size={16} /> {loadingReferrals ? 'Loading...' : referrals.length} recruits
            </h2>
            {!loadingReferrals && !referralError && <p className="mt-1 font-mono text-[9px] text-neon-500">{verifiedReferralCount} verified · {pendingReferralCount} pending</p>}
          </div>
        </div>

        <div className="panel min-w-0 overflow-hidden">
          {loadingReferrals ? (
            <p className="px-5 py-8 text-center font-mono text-xs text-neon-500">Loading referrals...</p>
          ) : referralError ? (
            <p className="px-5 py-8 text-center font-mono text-xs text-amber-300">Could not load referrals. Please try again.</p>
          ) : referrals.length === 0 ? (
            <p className="px-5 py-8 text-center font-mono text-xs leading-relaxed text-neon-500">No referrals yet. Share your link to invite friends.</p>
          ) : (
            <ul className="divide-y divide-neon/10">
              {referrals.map((referral) => (
                <li key={referral.id} className="flex min-w-0 items-center justify-between gap-3 px-3 py-3 sm:px-4">
                  <div className="min-w-0">
                    <p className="truncate font-display text-xs font-bold tracking-wide text-neon-300">{referral.recruit_name || 'ZORD operative'}</p>
                    <p className="font-mono text-[10px] uppercase tracking-wider text-neon-600">Joined {new Date(referral.created_at).toLocaleDateString()}</p>
                  </div>
                  <span className={`shrink-0 rounded-md border px-2 py-1 font-mono text-[9px] uppercase tracking-wider ${referral.verification_status === 'verified' ? 'border-emerald-400/30 bg-emerald-400/10 text-emerald-300' : 'border-amber-400/30 bg-amber-400/10 text-amber-200'}`}>
                    {referral.verification_status === 'verified' ? 'Verified' : 'Pending'}
                  </span>
                </li>
              ))}
            </ul>
          )}
          <div className="border-t border-neon/15 px-4 py-3">
            <p className="font-mono text-[10px] uppercase tracking-wider text-neon-500">
              {loadingReferrals ? 'Referral count pending' : `${verifiedReferralCount} verified · ${pendingReferralCount} pending`}
            </p>
          </div>
          <p className="border-t border-neon/15 px-4 py-3 font-mono text-[9px] leading-relaxed text-neon-500">
            
          </p>
        </div>
      </section>
    </div>
  );
}
