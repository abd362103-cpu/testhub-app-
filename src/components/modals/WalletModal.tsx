import React, { useState } from 'react';
import { useApp } from '../../context/AppContext';
import {
  X,
  Star,
  Lock,
  ArrowDownLeft,
  ArrowUpRight,
  Award,
  AlertTriangle,
  History,
  ArrowLeftRight,
  RefreshCw,
} from 'lucide-react';
import type { StarTransactionType, StarTransferType } from '../../types';

const TX_TYPE_LABELS: Record<StarTransactionType, string> = {
  signup_bonus: 'مكافأة التسجيل الأول',
  publish_bonus: 'مكافأة نشر تطبيق',
  escrow_reserve: 'حجز مؤقت لمهمة اختبار',
  escrow_release: 'خصم من الرصيد العام أو تحرير حجز',
  download_reward: 'مكافأة إثبات التنزيل',
  daily_reward: 'مكافأة إثبات يومي',
  missed_day_penalty_out: 'خصم مخالفة تغيّب يومي',
  missed_day_penalty_in: 'تعويض مستلم من مخالفة',
  commitment_bonus: 'مكافأة إتمام الالتزام',
  admin_adjustment: 'تعديل إداري للرصيد',
};

const TRANSFER_TYPE_LABELS: Record<StarTransferType, string> = {
  download_reward: 'مكافأة إثبات تنزيل',
  daily_reward: 'مكافأة إثبات يومي',
  missed_day_penalty: 'تحويل غرامة تغيّب',
  admin_transfer: 'تحويل إداري',
};

export const WalletModal: React.FC = () => {
  const {
    currentUser,
    isWalletModalOpen,
    setIsWalletModalOpen,
    wallet,
    starSettings,
    starTransactions,
    starTransfers,
    refreshIndividualTestingState,
    isIndividualStateLoading,
  } = useApp();

  const [activeTab, setActiveTab] = useState<'transactions' | 'transfers'>('transactions');

  if (!isWalletModalOpen || !currentUser) return null;

  const available = wallet?.availableStars ?? 0;
  const reserved = wallet?.reservedStars ?? 0;
  const totalEarned = wallet?.totalEarnedStars ?? 0;
  const totalSpent = wallet?.totalSpentStars ?? 0;
  const penaltiesPaid = wallet?.totalPenaltiesPaid ?? 0;
  const penaltiesReceived = wallet?.totalPenaltiesReceived ?? 0;
  const commitmentPoints = wallet?.commitmentPoints ?? 0;

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center p-3 sm:p-5 bg-slate-950/85 backdrop-blur-md overflow-y-auto"
      dir="rtl"
      onClick={() => setIsWalletModalOpen(false)}
    >
      <div
        className="bg-slate-900 rounded-3xl max-w-2xl w-full p-5 sm:p-6 border border-slate-800 shadow-2xl relative my-6 max-h-[90vh] flex flex-col text-white"
        onClick={(e) => e.stopPropagation()}
      >
        {/* Header */}
        <div className="flex items-center justify-between pb-4 border-b border-slate-800 shrink-0">
          <div className="flex items-center gap-3">
            <div className="w-11 h-11 rounded-2xl bg-amber-500/15 text-amber-400 border border-amber-500/30 flex items-center justify-center shrink-0">
              <Star className="w-5 h-5 fill-amber-400" />
            </div>
            <div>
              <h3 className="text-base font-black text-white">محفظة النجوم والحركات المالية</h3>
              <p className="text-[11px] text-slate-400 mt-0.5">
                جميع الحركات المالية والحجوزات المؤقتة تُدار بالكامل عبر خادم قاعدة البيانات
              </p>
            </div>
          </div>

          <div className="flex items-center gap-2">
            <button
              type="button"
              onClick={() => void refreshIndividualTestingState()}
              disabled={isIndividualStateLoading}
              className="p-2 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-300 transition-colors disabled:opacity-50"
              title="تحديث بيانات المحفظة"
            >
              <RefreshCw className={`w-4 h-4 ${isIndividualStateLoading ? 'animate-spin' : ''}`} />
            </button>
            <button
              type="button"
              onClick={() => setIsWalletModalOpen(false)}
              className="p-2 rounded-xl text-slate-400 hover:text-white hover:bg-slate-800 transition-colors"
            >
              <X className="w-5 h-5" />
            </button>
          </div>
        </div>

        <div className="overflow-y-auto flex-1 pt-4 space-y-4 pr-1 pl-1">
          {wallet?.isFrozen && (
            <div className="rounded-2xl border border-rose-500/50 bg-rose-950/50 p-3.5 text-xs text-rose-200 flex items-start gap-2.5">
              <AlertTriangle className="w-4 h-4 text-rose-400 shrink-0 mt-0.5" />
              <div className="space-y-1">
                <p className="font-black text-rose-100">الحساب مجمد حالياً</p>
                <p className="leading-relaxed">
                  {wallet.freezeReason ||
                    'تم تجميد حسابك بسبب تجاوز الحد الأقصى للمخالفات. تواصل مع الإدارة لمراجعة حسابك.'}
                </p>
              </div>
            </div>
          )}

          {/* Balances Grid */}
          <div className="grid grid-cols-2 sm:grid-cols-4 gap-2.5">
            <div className="rounded-2xl border border-amber-500/35 bg-amber-500/10 p-3.5">
              <p className="text-[11px] text-amber-300 font-bold flex items-center gap-1">
                <Star className="w-3.5 h-3.5 fill-amber-400 text-amber-400" />
                <span>الرصيد العام المتاح</span>
              </p>
              <p className="text-xl font-black text-white mt-1 tabular-nums">{available} ⭐</p>
            </div>

            <div className="rounded-2xl border border-indigo-500/35 bg-indigo-500/10 p-3.5">
              <p className="text-[11px] text-indigo-300 font-bold flex items-center gap-1">
                <Lock className="w-3.5 h-3.5 text-indigo-400" />
                <span>المحجوز من الرصيد العام</span>
              </p>
              <p className="text-xl font-black text-white mt-1 tabular-nums">{reserved} ⭐</p>
            </div>

            <div className="rounded-2xl border border-emerald-500/30 bg-emerald-500/10 p-3.5">
              <p className="text-[11px] text-emerald-300 font-bold flex items-center gap-1">
                <ArrowDownLeft className="w-3.5 h-3.5 text-emerald-400" />
                <span>إجمالي المكتسب</span>
              </p>
              <p className="text-xl font-black text-white mt-1 tabular-nums">{totalEarned} ⭐</p>
            </div>

            <div className="rounded-2xl border border-slate-700 bg-slate-800/70 p-3.5">
              <p className="text-[11px] text-slate-300 font-bold flex items-center gap-1">
                <Award className="w-3.5 h-3.5 text-teal-400" />
                <span>نقاط الالتزام</span>
              </p>
              <p className="text-xl font-black text-white mt-1 tabular-nums">{commitmentPoints}</p>
            </div>
          </div>

          {/* Secondary Counters + Platform Economy Rules */}
          <div className="rounded-2xl border border-slate-800 bg-slate-950/70 p-3.5 grid grid-cols-2 sm:grid-cols-4 gap-3 text-xs">
            <div>
              <span className="text-[10px] text-slate-400 block">المنصرف لمختبري تطبيقاتك</span>
              <span className="font-black text-slate-200 tabular-nums">{totalSpent} ⭐</span>
            </div>
            <div>
              <span className="text-[10px] text-slate-400 block">غرامات مدفوعة</span>
              <span className="font-black text-rose-300 tabular-nums">{penaltiesPaid} ⭐</span>
            </div>
            <div>
              <span className="text-[10px] text-slate-400 block">تعويضات مستلمة</span>
              <span className="font-black text-emerald-300 tabular-nums">{penaltiesReceived} ⭐</span>
            </div>
            <div>
              <span className="text-[10px] text-slate-400 block">سياسة المنصة الحالية</span>
              <span className="font-bold text-indigo-300 tabular-nums">
                نشر +{starSettings.publishRewardStars} · تنزيل +{starSettings.downloadProofRewardStars} · يومي +{starSettings.dailyProofRewardStars}
              </span>
            </div>
          </div>
          <p className="text-[11px] text-slate-400 leading-relaxed">
            هذا هو رصيدك العام. عند تمويل اختبارات تطبيقاتك يُستهلك رصيد البطاقة الخاص أولاً،
            ثم يُخصم النقص من هذا الرصيد العام. أرصدة البطاقات الأخرى تبقى مستقلة ولا تنتقل بينها.
          </p>

          {/* Tabs */}
          <div className="grid grid-cols-2 gap-2 p-1 rounded-2xl bg-slate-950 border border-slate-800">
            <button
              type="button"
              onClick={() => setActiveTab('transactions')}
              className={`py-2 px-3 rounded-xl text-xs font-bold flex items-center justify-center gap-2 transition-colors ${
                activeTab === 'transactions'
                  ? 'bg-indigo-600 text-white'
                  : 'text-slate-400 hover:text-white'
              }`}
            >
              <History className="w-4 h-4" />
              <span>سجل الحركات المالية ({starTransactions.length})</span>
            </button>
            <button
              type="button"
              onClick={() => setActiveTab('transfers')}
              className={`py-2 px-3 rounded-xl text-xs font-bold flex items-center justify-center gap-2 transition-colors ${
                activeTab === 'transfers'
                  ? 'bg-indigo-600 text-white'
                  : 'text-slate-400 hover:text-white'
              }`}
            >
              <ArrowLeftRight className="w-4 h-4" />
              <span>التحويلات بين الأعضاء ({starTransfers.length})</span>
            </button>
          </div>

          {/* Tab Content */}
          {activeTab === 'transactions' ? (
            <div className="space-y-2">
              {starTransactions.length === 0 ? (
                <div className="py-10 text-center text-xs text-slate-400 rounded-2xl border border-dashed border-slate-800">
                  لا توجد حركات مالية مسجلة في محفظتك بعد.
                </div>
              ) : (
                starTransactions.map((tx) => {
                  const isPositive = tx.starsDelta > 0;
                  const isNegative = tx.starsDelta < 0;
                  return (
                    <div
                      key={tx.id}
                      className="p-3 rounded-2xl border border-slate-800 bg-slate-800/50 flex items-start justify-between gap-3 text-xs"
                    >
                      <div className="min-w-0 space-y-1">
                        <div className="flex items-center gap-2 flex-wrap">
                          <span className="font-black text-white">
                            {TX_TYPE_LABELS[tx.txType] || tx.txType}
                          </span>
                          {tx.appName && (
                            <span className="px-2 py-0.5 rounded-lg bg-slate-900 border border-slate-700 text-[10px] text-indigo-300 font-bold">
                              {tx.appName}
                            </span>
                          )}
                        </div>
                        <p className="text-[11px] text-slate-300 leading-relaxed">{tx.reason}</p>
                        <p className="text-[10px] text-slate-500 tabular-nums">
                          {new Date(tx.createdAt).toLocaleString('ar-SA')} • المتاح بعد الحركة:{' '}
                          {tx.balanceAfter} ⭐ (محجوز: {tx.reservedAfter} ⭐)
                        </p>
                      </div>

                      <div className="text-left shrink-0 space-y-1">
                        {tx.starsDelta !== 0 && (
                          <span
                            className={`inline-flex items-center gap-1 px-2.5 py-1 rounded-xl font-black tabular-nums text-xs ${
                              isPositive
                                ? 'bg-emerald-500/15 text-emerald-300 border border-emerald-500/30'
                                : isNegative
                                  ? 'bg-rose-500/15 text-rose-300 border border-rose-500/30'
                                  : 'bg-slate-700 text-slate-200'
                            }`}
                          >
                            {isPositive ? (
                              <ArrowDownLeft className="w-3.5 h-3.5" />
                            ) : (
                              <ArrowUpRight className="w-3.5 h-3.5" />
                            )}
                            <span>{tx.starsDelta > 0 ? `+${tx.starsDelta}` : tx.starsDelta} ⭐</span>
                          </span>
                        )}
                        {tx.reservedDelta !== 0 && (
                          <span className="block text-[10px] text-indigo-300 font-bold tabular-nums">
                            حجز: {tx.reservedDelta > 0 ? `+${tx.reservedDelta}` : tx.reservedDelta} ⭐
                          </span>
                        )}
                      </div>
                    </div>
                  );
                })
              )}
            </div>
          ) : (
            <div className="space-y-2">
              {starTransfers.length === 0 ? (
                <div className="py-10 text-center text-xs text-slate-400 rounded-2xl border border-dashed border-slate-800">
                  لا توجد تحويلات نجوم مباشرة بينك وبين الأعضاء بعد.
                </div>
              ) : (
                starTransfers.map((tr) => {
                  const isIncoming = tr.toUserId === currentUser.id;
                  return (
                    <div
                      key={tr.id}
                      className="p-3 rounded-2xl border border-slate-800 bg-slate-800/50 flex items-start justify-between gap-3 text-xs"
                    >
                      <div className="min-w-0 space-y-1">
                        <div className="flex items-center gap-2 flex-wrap">
                          <span className="font-black text-white">
                            {TRANSFER_TYPE_LABELS[tr.transferType] || tr.transferType}
                          </span>
                          {tr.appName && (
                            <span className="px-2 py-0.5 rounded-lg bg-slate-900 border border-slate-700 text-[10px] text-indigo-300 font-bold">
                              {tr.appName}
                            </span>
                          )}
                        </div>
                        <p className="text-[11px] text-slate-300">
                          {isIncoming
                            ? `من: ${tr.fromUserName || 'عضو'} ← إليك`
                            : `منك ← إلى: ${tr.toUserName || 'عضو'}`}
                        </p>
                        <p className="text-[11px] text-slate-400">{tr.reason}</p>
                        <p className="text-[10px] text-slate-500 tabular-nums">
                          {new Date(tr.createdAt).toLocaleString('ar-SA')}
                        </p>
                      </div>

                      <span
                        className={`px-2.5 py-1 rounded-xl font-black tabular-nums shrink-0 ${
                          isIncoming
                            ? 'bg-emerald-500/15 text-emerald-300 border border-emerald-500/30'
                            : 'bg-amber-500/15 text-amber-300 border border-amber-500/30'
                        }`}
                      >
                        {isIncoming ? `+${tr.starsAmount}` : `-${tr.starsAmount}`} ⭐
                      </span>
                    </div>
                  );
                })
              )}
            </div>
          )}
        </div>
      </div>
    </div>
  );
};
