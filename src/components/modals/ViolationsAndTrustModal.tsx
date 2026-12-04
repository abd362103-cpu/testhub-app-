import React from 'react';
import { useApp } from '../../context/AppContext';
import {
  X,
  AlertTriangle,
  ShieldCheck,
  Award,
  CheckCircle2,
  Sparkles,
  Lock,
} from 'lucide-react';
import { USER_BADGE_DEFINITIONS } from '../../types';

export const ViolationsAndTrustModal: React.FC = () => {
  const {
    currentUser,
    isViolationsModalOpen,
    setIsViolationsModalOpen,
    wallet,
    starSettings,
    myViolations,
    getUserTrustProfile,
  } = useApp();

  if (!isViolationsModalOpen || !currentUser) return null;

  const trust = getUserTrustProfile(currentUser.id);
  const violationsCount = wallet?.violationsCount ?? 0;
  const maxViolations = starSettings.maxViolationsBeforeFreeze;
  const commitmentPoints = wallet?.commitmentPoints ?? 0;
  const negativeNotes = wallet?.negativeNotesCount ?? currentUser.negativeNotesCount ?? 0;
  const earnedBadges = new Set(currentUser.userBadges || []);

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center p-3 sm:p-5 bg-slate-950/85 backdrop-blur-md overflow-y-auto"
      dir="rtl"
      onClick={() => setIsViolationsModalOpen(false)}
    >
      <div
        className="bg-slate-900 rounded-3xl max-w-2xl w-full p-5 sm:p-6 border border-slate-800 shadow-2xl relative my-6 max-h-[90vh] flex flex-col text-white"
        onClick={(e) => e.stopPropagation()}
      >
        {/* Header */}
        <div className="flex items-center justify-between pb-4 border-b border-slate-800 shrink-0">
          <div className="flex items-center gap-3">
            <div
              className={`w-11 h-11 rounded-2xl border flex items-center justify-center shrink-0 ${
                wallet?.isFrozen
                  ? 'bg-rose-500/15 text-rose-400 border-rose-500/40'
                  : 'bg-emerald-500/15 text-emerald-400 border-emerald-500/30'
              }`}
            >
              {wallet?.isFrozen ? (
                <Lock className="w-5 h-5" />
              ) : (
                <Award className="w-5 h-5" />
              )}
            </div>
            <div>
              <h3 className="text-base font-black text-white">سجل المخالفات ونقاط الالتزام والأوسمة</h3>
              <p className="text-[11px] text-slate-400 mt-0.5">
                متابعة الانضباط اليومي، الغرامات المحوّلة، نقاط الالتزام، وأوسمة الموثوقية
              </p>
            </div>
          </div>

          <button
            type="button"
            onClick={() => setIsViolationsModalOpen(false)}
            className="p-2 rounded-xl text-slate-400 hover:text-white hover:bg-slate-800 transition-colors"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        <div className="overflow-y-auto flex-1 pt-4 space-y-4 pr-1 pl-1">
          {/* Freeze Warning Banner */}
          {wallet?.isFrozen && (
            <div className="rounded-2xl border border-rose-500/60 bg-rose-950/60 p-4 text-xs text-rose-100 space-y-1.5">
              <div className="flex items-center gap-2 font-black text-rose-200">
                <AlertTriangle className="w-4 h-4 text-rose-400 shrink-0" />
                <span>تم تجميد حسابك مؤقتاً</span>
              </div>
              <p className="leading-relaxed text-rose-200/90">
                {wallet.freezeReason ||
                  `تجاوز حسابك الحد المسموح به من المخالفات (${maxViolations} مخالفات). تم إيقاف نشر التطبيقات وبدء اختبارات جديدة حتى تتم مراجعة الحساب وفك التجميد من قِبل الإدارة.`}
              </p>
            </div>
          )}

          {/* Metrics Grid */}
          <div className="grid grid-cols-2 sm:grid-cols-4 gap-2.5">
            <div
              className={`rounded-2xl border p-3.5 ${
                violationsCount > maxViolations
                  ? 'border-rose-500/40 bg-rose-500/10'
                  : violationsCount > 0
                    ? 'border-amber-500/40 bg-amber-500/10'
                    : 'border-emerald-500/30 bg-emerald-500/10'
              }`}
            >
              <p className="text-[11px] text-slate-300 font-bold">عداد المخالفات</p>
              <p className="text-xl font-black text-white mt-1 tabular-nums">
                {violationsCount} / {maxViolations}
              </p>
            </div>

            <div className="rounded-2xl border border-emerald-500/30 bg-emerald-500/10 p-3.5">
              <p className="text-[11px] text-emerald-300 font-bold">نقاط الالتزام</p>
              <p className="text-xl font-black text-white mt-1 tabular-nums">{commitmentPoints}</p>
            </div>

            <div className="rounded-2xl border border-indigo-500/30 bg-indigo-500/10 p-3.5">
              <p className="text-[11px] text-indigo-300 font-bold">درجة الثقة</p>
              <p className="text-sm font-black text-white mt-1.5">{trust.tierLabel}</p>
            </div>

            <div className="rounded-2xl border border-slate-700 bg-slate-800/70 p-3.5">
              <p className="text-[11px] text-slate-300 font-bold">ملاحظات سلبية</p>
              <p className="text-xl font-black text-white mt-1 tabular-nums">{negativeNotes}</p>
            </div>
          </div>

          {/* Commitment & Badges Progression */}
          <div className="rounded-2xl border border-slate-800 bg-slate-950/70 p-4 space-y-3">
            <div className="flex items-center justify-between gap-2">
              <h4 className="text-xs font-black text-white flex items-center gap-1.5">
                <Sparkles className="w-4 h-4 text-amber-400" />
                <span>الأوسمة وشروط الترقية التلقائية</span>
              </h4>
              <span className="text-[11px] text-emerald-300 font-bold tabular-nums">
                +{starSettings.commitmentBonusStars} ⭐ عند إتمام 14 يوماً بلا مخالفات
              </span>
            </div>

            <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
              {USER_BADGE_DEFINITIONS.slice(0, 4).map((def) => {
                const isEarned = earnedBadges.has(def.key);
                let ruleDesc = '';
                if (def.key === 'committed_tester') {
                  ruleDesc = `الوصول إلى ${starSettings.badgeRules.committedTesterPoints} نقطة التزام`;
                } else if (def.key === 'trusted_tester') {
                  ruleDesc = `الوصول إلى ${starSettings.badgeRules.trustedTesterPoints} نقطة التزام`;
                } else if (def.key === 'testing_expert') {
                  ruleDesc = `الوصول إلى ${starSettings.badgeRules.testingExpertPoints} نقطة التزام`;
                } else if (def.key === 'zero_violations') {
                  ruleDesc = `إتمام ${starSettings.badgeRules.zeroViolationRuns} جولة اختبار كاملة دون أي مخالفة`;
                }

                return (
                  <div
                    key={def.key}
                    className={`rounded-2xl border p-3 flex items-center justify-between gap-2 text-xs ${
                      isEarned
                        ? 'border-emerald-500/40 bg-emerald-500/10'
                        : 'border-slate-800 bg-slate-900/80 opacity-80'
                    }`}
                  >
                    <div className="min-w-0">
                      <p className="font-black text-white">{def.label}</p>
                      <p className="text-[10px] text-slate-400 mt-0.5">{ruleDesc}</p>
                    </div>
                    {isEarned ? (
                      <CheckCircle2 className="w-4 h-4 text-emerald-400 shrink-0" />
                    ) : (
                      <ShieldCheck className="w-4 h-4 text-slate-600 shrink-0" />
                    )}
                  </div>
                );
              })}
            </div>
          </div>

          {/* Violations History */}
          <div className="space-y-2">
            <h4 className="text-xs font-black text-slate-200">
              سجل المخالفات الموثّق ({myViolations.length})
            </h4>

            {myViolations.length === 0 ? (
              <div className="py-10 text-center text-xs text-emerald-300 rounded-2xl border border-dashed border-emerald-500/30 bg-emerald-500/5">
                سجلك نظيف تماماً من المخالفات! استمر في الالتزام بالاختبار اليومي لكسب مكافآت الالتزام والأوسمة.
              </div>
            ) : (
              myViolations.map((v) => (
                <div
                  key={v.id}
                  className="p-3.5 rounded-2xl border border-rose-500/30 bg-rose-950/20 flex items-start justify-between gap-3 text-xs"
                >
                  <div className="min-w-0 space-y-1">
                    <div className="flex items-center gap-2 flex-wrap">
                      <span className="font-black text-rose-200">
                        {v.violationType === 'missed_daily_proof'
                          ? 'تغيّب عن الإثبات اليومي'
                          : 'انتهاء مهلة نقص الرصيد'}
                      </span>
                      {v.appName && (
                        <span className="px-2 py-0.5 rounded-lg bg-slate-900 border border-slate-700 text-[10px] text-slate-200 font-bold">
                          {v.appName}
                        </span>
                      )}
                      <span className="text-[10px] text-slate-400 tabular-nums" dir="ltr">
                        {v.violationDate} UTC
                      </span>
                    </div>
                    <p className="text-[11px] text-slate-300 leading-relaxed">{v.reason}</p>
                    {v.beneficiaryOwnerName && (
                      <p className="text-[10px] text-amber-300">
                        تم تحويل التعويض إلى صاحب التطبيق: {v.beneficiaryOwnerName}
                      </p>
                    )}
                  </div>

                  <div className="text-left shrink-0">
                    <span className="px-2.5 py-1 rounded-xl bg-rose-500/20 border border-rose-500/40 text-rose-200 font-black tabular-nums">
                      -{v.penaltyStarsDeducted} ⭐
                    </span>
                  </div>
                </div>
              ))
            )}
          </div>
        </div>
      </div>
    </div>
  );
};
