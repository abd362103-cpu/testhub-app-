import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { useApp } from '../../../context/AppContext';
import {
  Star,
  RefreshCw,
  Loader2,
  Save,
  ShieldAlert,
  Unlock,
  Plus,
  Minus,
  CheckCircle2,
  XCircle,
  RotateCcw,
  Search,
  History,
  Award,
  AlertTriangle,
  ArrowLeftRight,
  Database,
  HardDrive,
  Activity,
  FileText,
  Receipt,
} from 'lucide-react';
import {
  AdminStarDashboardState,
  IdentityAuditSummary,
  IdentityConflictInspection,
  StarSystemSettings,
} from '../../../types';
import { DEFAULT_STAR_SYSTEM_SETTINGS } from '../../../services/supabaseDataService';
import { PrivateProofScreenshotPreview } from '../AppTestingWorkspaceModal';

type StarAdminSubTab = 'settings' | 'wallets' | 'proofs' | 'deleted_and_logs' | 'integrity_audit';

const AdminStarsManagementTab: React.FC = () => {
  const {
    isAdmin,
    adminGetStarDashboardState,
    adminUpdateStarSettings,
    adminUnfreezeUser,
    adminRestoreCard,
    adminAdjustUserStars,
    adminAuditIdentityAndStorageSummary,
    adminInspectIdentityConflicts,
    reviewIndividualProof,
    addToast,
  } = useApp();

  const [subTab, setSubTab] = useState<StarAdminSubTab>('settings');
  const [dashboard, setDashboard] = useState<AdminStarDashboardState | null>(null);
  const [loading, setLoading] = useState<boolean>(true);
  const [errorMsg, setErrorMsg] = useState<string>('');
  const [auditSummary, setAuditSummary] = useState<IdentityAuditSummary | null>(null);
  const [conflictInspection, setConflictInspection] = useState<IdentityConflictInspection | null>(
    null
  );
  const [auditLoading, setAuditLoading] = useState<boolean>(false);
  const [auditError, setAuditError] = useState<string>('');
  const [settingsDraft, setSettingsDraft] = useState<StarSystemSettings>(DEFAULT_STAR_SYSTEM_SETTINGS);
  const [savingSettings, setSavingSettings] = useState<boolean>(false);

  const [walletSearch, setWalletSearch] = useState<string>('');
  const [busyId, setBusyId] = useState<string | null>(null);
  const [deltaByUser, setDeltaByUser] = useState<Record<string, string>>({});
  const [reasonByUser, setReasonByUser] = useState<Record<string, string>>({});
  const [rejectionReasons, setRejectionReasons] = useState<Record<string, string>>({});

  const loadState = useCallback(async () => {
    setLoading(true);
    setErrorMsg('');
    try {
      const state = await adminGetStarDashboardState();
      setDashboard(state);
      setSettingsDraft(state.settings);
    } catch (err: unknown) {
      setErrorMsg(
        err instanceof Error ? err.message : 'تعذر جلب بيانات إدارة النجوم والاختبارات.'
      );
    } finally {
      setLoading(false);
    }
  }, [adminGetStarDashboardState]);

  const loadIntegrityAudit = useCallback(async () => {
    setAuditLoading(true);
    setAuditError('');
    try {
      const [summary, inspection] = await Promise.all([
        adminAuditIdentityAndStorageSummary(),
        adminInspectIdentityConflicts(),
      ]);
      setAuditSummary(summary);
      setConflictInspection(inspection);
    } catch (err: unknown) {
      setAuditError(
        err instanceof Error ? err.message : 'تعذر تشغيل فحص تكامل الهويات والتخزين السحابي.'
      );
    } finally {
      setAuditLoading(false);
    }
  }, [adminAuditIdentityAndStorageSummary, adminInspectIdentityConflicts]);

  useEffect(() => {
    void loadState();
  }, [loadState]);

  useEffect(() => {
    if (subTab === 'integrity_audit' && !auditSummary && !auditError && !auditLoading) {
      void loadIntegrityAudit();
    }
  }, [subTab, auditSummary, auditError, auditLoading, loadIntegrityAudit]);

  const filteredWallets = useMemo(() => {
    const list = dashboard?.wallets || [];
    const q = walletSearch.trim().toLowerCase();
    if (!q) return list;
    return list.filter(
      (w) =>
        (w.userName || '').toLowerCase().includes(q) ||
        (w.userEmail || '').toLowerCase().includes(q) ||
        w.userId.toLowerCase().includes(q)
    );
  }, [dashboard?.wallets, walletSearch]);

  const handleSaveSettings = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!isAdmin || savingSettings) return;
    setSavingSettings(true);
    try {
      const updated = await adminUpdateStarSettings(settingsDraft);
      setSettingsDraft(updated);
      setDashboard((prev) => (prev ? { ...prev, settings: updated } : prev));
    } catch {
      // Toast already surfaced
    } finally {
      setSavingSettings(false);
    }
  };

  const handleAdjustStars = async (userId: string, sign: 1 | -1) => {
    const rawVal = Number(deltaByUser[userId] || '0');
    const amount = Math.abs(Math.round(rawVal));
    if (!Number.isFinite(amount) || amount <= 0) {
      addToast('أدخل رقماً صحيحاً', 'يجب إدخال عدد نجوم أكبر من صفر لتعديل الرصيد.', 'warning');
      return;
    }
    const reason = (reasonByUser[userId] || '').trim() || 'تعديل إداري لرصيد النجوم';
    setBusyId(`adj_${userId}`);
    try {
      await adminAdjustUserStars(userId, sign * amount, reason);
      setDeltaByUser((prev) => ({ ...prev, [userId]: '' }));
      setReasonByUser((prev) => ({ ...prev, [userId]: '' }));
      await loadState();
    } catch {
      // Toast already surfaced
    } finally {
      setBusyId(null);
    }
  };

  const handleUnfreeze = async (userId: string) => {
    setBusyId(`unfreeze_${userId}`);
    try {
      await adminUnfreezeUser(userId, 'فك تجميد من لوحة الإدارة');
      await loadState();
    } catch {
      // Toast already surfaced
    } finally {
      setBusyId(null);
    }
  };

  const handleReviewProof = async (proofId: string, decision: 'accepted' | 'rejected') => {
    const reason = (rejectionReasons[proofId] || '').trim();
    if (decision === 'rejected' && !reason) {
      addToast('سبب الرفض مطلوب', 'يرجى كتابة سبب واضح لرفض لقطة الإثبات.', 'warning');
      return;
    }
    setBusyId(`proof_${proofId}`);
    try {
      await reviewIndividualProof({
        proofId,
        decision,
        rejectionReason: decision === 'rejected' ? reason : undefined,
      });
      await loadState();
    } catch {
      // Toast already surfaced
    } finally {
      setBusyId(null);
    }
  };

  const handleRestoreCard = async (cardId: string) => {
    setBusyId(`restore_${cardId}`);
    try {
      await adminRestoreCard(cardId, 'استعادة البطاقة من لوحة الإدارة');
      await loadState();
    } catch {
      // Toast already surfaced
    } finally {
      setBusyId(null);
    }
  };

  const updateNumberField = (
    key: Exclude<keyof StarSystemSettings, 'badgeRules' | 'updatedAt' | 'updatedBy'>,
    value: string
  ) => {
    const parsed = Math.max(0, Math.round(Number(value) || 0));
    setSettingsDraft((prev) => ({ ...prev, [key]: parsed }));
  };

  const updateBadgeRuleField = (
    key: keyof StarSystemSettings['badgeRules'],
    value: string
  ) => {
    const parsed = Math.max(0, Math.round(Number(value) || 0));
    setSettingsDraft((prev) => ({
      ...prev,
      badgeRules: { ...prev.badgeRules, [key]: parsed },
    }));
  };

  if (!isAdmin) {
    return (
      <div className="py-10 text-center text-xs text-slate-400">
        إدارة نظام النجوم وحوكمة الحسابات متاحة للأدمن الرئيسي فقط.
      </div>
    );
  }

  return (
    <div className="space-y-4">
      {/* Sub-navigation + Refresh */}
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex flex-wrap gap-1.5 bg-slate-950 p-1 rounded-2xl border border-slate-800">
          <button
            type="button"
            onClick={() => setSubTab('settings')}
            className={`px-3 py-1.5 rounded-xl text-[11px] font-bold inline-flex items-center gap-1.5 transition-colors whitespace-nowrap shrink-0 ${
              subTab === 'settings'
                ? 'bg-amber-500 text-slate-950'
                : 'text-slate-300 hover:text-white'
            }`}
          >
            <Star className="w-3.5 h-3.5" />
            <span>إعدادات النجوم والغرامات</span>
          </button>

          <button
            type="button"
            onClick={() => setSubTab('wallets')}
            className={`px-3 py-1.5 rounded-xl text-[11px] font-bold inline-flex items-center gap-1.5 transition-colors whitespace-nowrap shrink-0 ${
              subTab === 'wallets'
                ? 'bg-indigo-600 text-white'
                : 'text-slate-300 hover:text-white'
            }`}
          >
            <ShieldAlert className="w-3.5 h-3.5" />
            <span>المحافظ والتجميد ({dashboard?.wallets.length ?? 0})</span>
          </button>

          <button
            type="button"
            onClick={() => setSubTab('proofs')}
            className={`px-3 py-1.5 rounded-xl text-[11px] font-bold inline-flex items-center gap-1.5 transition-colors whitespace-nowrap shrink-0 ${
              subTab === 'proofs'
                ? 'bg-emerald-600 text-white'
                : 'text-slate-300 hover:text-white'
            }`}
          >
            <CheckCircle2 className="w-3.5 h-3.5" />
            <span>الإثباتات المعلقة ({dashboard?.pendingProofs.length ?? 0})</span>
          </button>

          <button
            type="button"
            onClick={() => setSubTab('deleted_and_logs')}
            className={`px-3 py-1.5 rounded-xl text-[11px] font-bold inline-flex items-center gap-1.5 transition-colors whitespace-nowrap shrink-0 ${
              subTab === 'deleted_and_logs'
                ? 'bg-slate-700 text-white'
                : 'text-slate-300 hover:text-white'
            }`}
          >
            <History className="w-3.5 h-3.5" />
            <span>السجلات والمهام ({dashboard?.auditLogs.length ?? 0})</span>
          </button>

          <button
            type="button"
            onClick={() => setSubTab('integrity_audit')}
            className={`px-3 py-1.5 rounded-xl text-[11px] font-bold inline-flex items-center gap-1.5 transition-colors whitespace-nowrap shrink-0 ${
              subTab === 'integrity_audit'
                ? 'bg-sky-600 text-white'
                : 'text-slate-300 hover:text-white'
            }`}
          >
            <Database className="w-3.5 h-3.5" />
            <span>فحص الهويات والتخزين</span>
          </button>
        </div>

        <button
          type="button"
          onClick={() =>
            subTab === 'integrity_audit' ? void loadIntegrityAudit() : void loadState()
          }
          disabled={loading || auditLoading}
          className="px-3 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-200 border border-slate-700 text-[11px] font-bold inline-flex items-center gap-1.5 transition-colors disabled:opacity-50 whitespace-nowrap shrink-0"
        >
          {loading || auditLoading ? (
            <Loader2 className="w-3.5 h-3.5 animate-spin" />
          ) : (
            <RefreshCw className="w-3.5 h-3.5" />
          )}
          <span>تحديث</span>
        </button>
      </div>

      {errorMsg && (
        <div className="p-3 rounded-2xl border border-rose-500/40 bg-rose-950/30 text-xs text-rose-200 flex items-center gap-2">
          <AlertTriangle className="w-4 h-4 text-rose-400 shrink-0" />
          <span>{errorMsg}</span>
        </div>
      )}

      {loading && !dashboard ? (
        <div className="py-12 flex items-center justify-center gap-2 text-xs text-slate-400">
          <Loader2 className="w-4 h-4 animate-spin text-amber-400" />
          <span>جارٍ تحميل بيانات نظام النجوم والحوكمة...</span>
        </div>
      ) : subTab === 'settings' ? (
        <form onSubmit={handleSaveSettings} className="space-y-4">
          <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3">
            {[
              {
                key: 'publishRewardStars' as const,
                label: 'مكافأة نشر التطبيق الجديد ⭐',
              },
              {
                key: 'downloadProofRewardStars' as const,
                label: 'مكافأة إثبات التحميل ⭐',
              },
              {
                key: 'dailyProofRewardStars' as const,
                label: 'مكافأة الإثبات اليومي ⭐',
              },
              {
                key: 'missedDayPenaltyStars' as const,
                label: 'غرامة اليوم الفائت ⭐',
              },
              {
                key: 'commitmentBonusStars' as const,
                label: 'مكافأة الالتزام الكامل (بدون مخالفات) ⭐',
              },
              {
                key: 'commitmentPointsPerCleanRun' as const,
                label: 'نقاط الالتزام لكل دورة نظيفة',
              },
              {
                key: 'graceDaysBeforeCardDelete' as const,
                label: 'أيام المهلة قبل حذف البطاقة (رصيد ناقص)',
              },
              {
                key: 'maxViolationsBeforeFreeze' as const,
                label: 'حد المخالفات لتجميد الحساب',
              },
              {
                key: 'testingDurationDays' as const,
                label: 'مدة الاختبار بالأيام (14 يوماً افتراضياً)',
              },
            ].map((field) => (
              <label
                key={field.key}
                className="p-3 rounded-2xl bg-slate-800/60 border border-slate-700/80 space-y-1.5 block"
              >
                <span className="text-[11px] font-bold text-slate-300 block">{field.label}</span>
                <input
                  type="number"
                  min={field.key === 'testingDurationDays' || field.key === 'graceDaysBeforeCardDelete' || field.key === 'maxViolationsBeforeFreeze' ? 1 : 0}
                  value={settingsDraft[field.key]}
                  onChange={(e) => updateNumberField(field.key, e.target.value)}
                  className="w-full px-3 py-2 rounded-xl bg-slate-950 border border-slate-700 text-xs font-black text-amber-300 tabular-nums outline-none focus:border-amber-500"
                />
              </label>
            ))}
          </div>

          {/* Automatic Badge Progression Rules */}
          <div className="p-3.5 rounded-2xl bg-slate-800/40 border border-slate-700/80 space-y-3">
            <div className="flex items-center gap-2 text-xs font-black text-sky-300">
              <Award className="w-4 h-4" />
              <span>قواعد منح الشارات التلقائية للمختبرين الملتزمين</span>
            </div>
            <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-2.5">
              <label className="space-y-1 block">
                <span className="text-[10px] font-bold text-slate-400 block">
                  مختبر ملتزم (نقاط)
                </span>
                <input
                  type="number"
                  min={1}
                  value={settingsDraft.badgeRules.committedTesterPoints}
                  onChange={(e) => updateBadgeRuleField('committedTesterPoints', e.target.value)}
                  className="w-full px-3 py-1.5 rounded-xl bg-slate-950 border border-slate-700 text-xs font-bold text-white tabular-nums"
                />
              </label>
              <label className="space-y-1 block">
                <span className="text-[10px] font-bold text-slate-400 block">
                  مختبر موثوق (نقاط)
                </span>
                <input
                  type="number"
                  min={1}
                  value={settingsDraft.badgeRules.trustedTesterPoints}
                  onChange={(e) => updateBadgeRuleField('trustedTesterPoints', e.target.value)}
                  className="w-full px-3 py-1.5 rounded-xl bg-slate-950 border border-slate-700 text-xs font-bold text-white tabular-nums"
                />
              </label>
              <label className="space-y-1 block">
                <span className="text-[10px] font-bold text-slate-400 block">
                  خبير اختبار (نقاط)
                </span>
                <input
                  type="number"
                  min={1}
                  value={settingsDraft.badgeRules.testingExpertPoints}
                  onChange={(e) => updateBadgeRuleField('testingExpertPoints', e.target.value)}
                  className="w-full px-3 py-1.5 rounded-xl bg-slate-950 border border-slate-700 text-xs font-bold text-white tabular-nums"
                />
              </label>
              <label className="space-y-1 block">
                <span className="text-[10px] font-bold text-slate-400 block">
                  دورات بلا مخالفات (شارة خلو سجل)
                </span>
                <input
                  type="number"
                  min={1}
                  value={settingsDraft.badgeRules.zeroViolationRuns}
                  onChange={(e) => updateBadgeRuleField('zeroViolationRuns', e.target.value)}
                  className="w-full px-3 py-1.5 rounded-xl bg-slate-950 border border-slate-700 text-xs font-bold text-white tabular-nums"
                />
              </label>
            </div>
          </div>

          <div className="flex justify-end">
            <button
              type="submit"
              disabled={savingSettings}
              className="px-4 py-2 rounded-xl bg-amber-500 hover:bg-amber-400 text-slate-950 text-xs font-black inline-flex items-center gap-2 transition-colors disabled:opacity-50"
            >
              {savingSettings ? (
                <Loader2 className="w-4 h-4 animate-spin" />
              ) : (
                <Save className="w-4 h-4" />
              )}
              <span>حفظ قواعد النجوم والغرامات</span>
            </button>
          </div>
        </form>
      ) : subTab === 'wallets' ? (
        <div className="space-y-3">
          <div className="relative">
            <Search className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
            <input
              type="text"
              value={walletSearch}
              onChange={(e) => setWalletSearch(e.target.value)}
              placeholder="ابحث باسم المستخدم أو البريد أو المعرف..."
              className="w-full pr-10 pl-3 py-2 rounded-xl bg-slate-800 border border-slate-700 text-xs text-white placeholder-slate-500 outline-none"
            />
          </div>

          {filteredWallets.length === 0 ? (
            <div className="py-10 text-center text-xs text-slate-400">
              لا توجد محافظ مطابقة للبحث.
            </div>
          ) : (
            <div className="space-y-2.5">
              {filteredWallets.map((w) => (
                <div
                  key={w.userId}
                  className={`p-3.5 rounded-2xl border space-y-2.5 ${
                    w.isFrozen
                      ? 'bg-rose-950/25 border-rose-700/70'
                      : 'bg-slate-800/60 border-slate-700/80'
                  }`}
                >
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <div className="min-w-0">
                      <div className="flex items-center gap-2 flex-wrap">
                        <span className="text-xs font-black text-white">
                          {w.userName || w.userId}
                        </span>
                        {w.isFrozen && (
                          <span className="text-[10px] px-2 py-0.5 rounded-full bg-rose-500/20 text-rose-300 border border-rose-500/40 font-bold">
                            حساب مجمد
                          </span>
                        )}
                      </div>
                      <p className="text-[11px] text-slate-400 truncate" dir="ltr">
                        {w.userEmail || w.userId}
                      </p>
                      {w.isFrozen && w.freezeReason && (
                        <p className="text-[11px] text-rose-300 mt-1">السبب: {w.freezeReason}</p>
                      )}
                    </div>

                    <div className="flex items-center gap-2 flex-wrap text-[11px] font-bold tabular-nums">
                      <span className="px-2.5 py-1 rounded-xl bg-amber-500/15 text-amber-300 border border-amber-500/30">
                        متاح: {w.availableStars} ⭐
                      </span>
                      <span className="px-2.5 py-1 rounded-xl bg-indigo-500/15 text-indigo-300 border border-indigo-500/30">
                        محجوز: {w.reservedStars} ⭐
                      </span>
                      <span className="px-2.5 py-1 rounded-xl bg-emerald-500/15 text-emerald-300 border border-emerald-500/30">
                        نقاط الالتزام: {w.commitmentPoints}
                      </span>
                      <span
                        className={`px-2.5 py-1 rounded-xl border ${
                          w.violationsCount > 0
                            ? 'bg-rose-500/15 text-rose-300 border-rose-500/30'
                            : 'bg-slate-900 text-slate-400 border-slate-700'
                        }`}
                      >
                        مخالفات: {w.violationsCount}
                      </span>
                    </div>
                  </div>

                  <div className="flex flex-wrap items-center gap-2 pt-2 border-t border-slate-700/60">
                    <input
                      type="number"
                      min={1}
                      placeholder="عدد النجوم"
                      value={deltaByUser[w.userId] || ''}
                      onChange={(e) =>
                        setDeltaByUser((prev) => ({ ...prev, [w.userId]: e.target.value }))
                      }
                      className="w-24 px-2.5 py-1.5 rounded-xl bg-slate-950 border border-slate-700 text-[11px] text-white tabular-nums"
                    />
                    <input
                      type="text"
                      placeholder="سبب التعديل الإداري..."
                      value={reasonByUser[w.userId] || ''}
                      onChange={(e) =>
                        setReasonByUser((prev) => ({ ...prev, [w.userId]: e.target.value }))
                      }
                      className="flex-1 min-w-[140px] px-2.5 py-1.5 rounded-xl bg-slate-950 border border-slate-700 text-[11px] text-white"
                    />
                    <button
                      type="button"
                      disabled={busyId === `adj_${w.userId}`}
                      onClick={() => void handleAdjustStars(w.userId, 1)}
                      className="px-2.5 py-1.5 rounded-xl bg-emerald-600/20 hover:bg-emerald-600 text-emerald-300 hover:text-white border border-emerald-500/40 text-[11px] font-bold inline-flex items-center gap-1 transition-colors disabled:opacity-50 whitespace-nowrap shrink-0"
                    >
                      <Plus className="w-3 h-3" />
                      <span>إضافة</span>
                    </button>
                    <button
                      type="button"
                      disabled={busyId === `adj_${w.userId}`}
                      onClick={() => void handleAdjustStars(w.userId, -1)}
                      className="px-2.5 py-1.5 rounded-xl bg-rose-600/20 hover:bg-rose-600 text-rose-300 hover:text-white border border-rose-500/40 text-[11px] font-bold inline-flex items-center gap-1 transition-colors disabled:opacity-50 whitespace-nowrap shrink-0"
                    >
                      <Minus className="w-3 h-3" />
                      <span>خصم</span>
                    </button>
                    {w.isFrozen && (
                      <button
                        type="button"
                        disabled={busyId === `unfreeze_${w.userId}`}
                        onClick={() => void handleUnfreeze(w.userId)}
                        className="px-3 py-1.5 rounded-xl bg-sky-600 hover:bg-sky-500 text-white text-[11px] font-black inline-flex items-center gap-1.5 transition-colors disabled:opacity-50 whitespace-nowrap shrink-0"
                      >
                        <Unlock className="w-3.5 h-3.5" />
                        <span>فك التجميد</span>
                      </button>
                    )}
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>
      ) : subTab === 'proofs' ? (
        <div className="space-y-3">
          {!dashboard?.pendingProofs.length ? (
            <div className="py-10 text-center text-xs text-slate-400">
              لا توجد إثباتات معلقة للمراجعة حالياً.
            </div>
          ) : (
            dashboard.pendingProofs.map((proof) => (
              <div
                key={proof.id}
                className="p-3.5 rounded-2xl bg-slate-800/60 border border-slate-700/80 space-y-3"
              >
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div>
                    <div className="flex items-center gap-2 flex-wrap">
                      <span className="text-xs font-black text-white">
                        {proof.appName || proof.cardId}
                      </span>
                      <span className="text-[10px] px-2 py-0.5 rounded-full bg-amber-500/20 text-amber-300 border border-amber-500/30 font-bold">
                        {proof.proofKind === 'download'
                          ? 'إثبات تحميل وتثبيت'
                          : `إثبات يومي #${proof.dayNumber ?? '-'}`}
                      </span>
                    </div>
                    <p className="text-[11px] text-slate-400 mt-0.5">
                      المختبر: {proof.testerName || proof.testerId} • المالك:{' '}
                      {proof.ownerName || proof.appOwnerId} • المحاولة #{proof.attemptNumber} •{' '}
                      <span dir="ltr">{proof.proofUtcDate}</span>
                    </p>
                  </div>
                </div>

                <PrivateProofScreenshotPreview
                  storagePath={proof.storagePath}
                  alt={`إثبات ${proof.appName || proof.cardId}`}
                />

                {proof.testerNote && (
                  <p className="text-[11px] text-slate-300 bg-slate-900/70 px-3 py-2 rounded-xl border border-slate-800">
                    ملاحظة المختبر: {proof.testerNote}
                  </p>
                )}

                <div className="flex flex-wrap items-center gap-2">
                  <input
                    type="text"
                    placeholder="سبب الرفض (مطلوب عند الرفض)..."
                    value={rejectionReasons[proof.id] || ''}
                    onChange={(e) =>
                      setRejectionReasons((prev) => ({ ...prev, [proof.id]: e.target.value }))
                    }
                    className="flex-1 min-w-[180px] px-3 py-1.5 rounded-xl bg-slate-950 border border-slate-700 text-[11px] text-white"
                  />
                  <button
                    type="button"
                    disabled={busyId === `proof_${proof.id}`}
                    onClick={() => void handleReviewProof(proof.id, 'accepted')}
                    className="px-3 py-1.5 rounded-xl bg-emerald-600 hover:bg-emerald-500 text-white text-[11px] font-black inline-flex items-center gap-1.5 transition-colors disabled:opacity-50 whitespace-nowrap shrink-0"
                  >
                    <CheckCircle2 className="w-3.5 h-3.5" />
                    <span>اعتماد ومنح النجوم</span>
                  </button>
                  <button
                    type="button"
                    disabled={busyId === `proof_${proof.id}`}
                    onClick={() => void handleReviewProof(proof.id, 'rejected')}
                    className="px-3 py-1.5 rounded-xl bg-rose-600/20 hover:bg-rose-600 text-rose-300 hover:text-white border border-rose-500/40 text-[11px] font-black inline-flex items-center gap-1.5 transition-colors disabled:opacity-50 whitespace-nowrap shrink-0"
                  >
                    <XCircle className="w-3.5 h-3.5" />
                    <span>رفض</span>
                  </button>
                </div>
              </div>
            ))
          )}
        </div>
      ) : subTab === 'deleted_and_logs' ? (
        <div className="space-y-4">
          {/* Deleted Cards Restore Section */}
          <div className="space-y-2">
            <h4 className="text-xs font-black text-rose-300 flex items-center gap-1.5">
              <AlertTriangle className="w-4 h-4" />
              <span>البطاقات المحذوفة بسبب انتهاء مهلة الرصيد ({dashboard?.deletedCards.length ?? 0})</span>
            </h4>
            {!dashboard?.deletedCards.length ? (
              <p className="text-[11px] text-slate-400 bg-slate-800/40 p-3 rounded-xl border border-slate-800">
                لا توجد بطاقات محذوفة حالياً.
              </p>
            ) : (
              <div className="space-y-2">
                {dashboard.deletedCards.map((card) => (
                  <div
                    key={card.id}
                    className="p-3 rounded-2xl bg-rose-950/20 border border-rose-800/50 flex flex-wrap items-center justify-between gap-2"
                  >
                    <div>
                      <p className="text-xs font-black text-white">{card.appName}</p>
                      <p className="text-[11px] text-slate-400">
                        المالك: {card.ownerName} • السبب: {card.deletedReason || 'انتهاء مهلة النقص'}
                      </p>
                    </div>
                    <button
                      type="button"
                      disabled={busyId === `restore_${card.id}`}
                      onClick={() => void handleRestoreCard(card.id)}
                      className="px-3 py-1.5 rounded-xl bg-emerald-600 hover:bg-emerald-500 text-white text-[11px] font-black inline-flex items-center gap-1.5 transition-colors disabled:opacity-50 whitespace-nowrap shrink-0"
                    >
                      <RotateCcw className="w-3.5 h-3.5" />
                      <span>استعادة البطاقة</span>
                    </button>
                  </div>
                ))}
              </div>
            )}
          </div>

          {/* Active Testing Tasks & Admin Audit Logs */}
          <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
            <div className="p-3 rounded-2xl bg-slate-800/40 border border-slate-700/80 space-y-2">
              <h5 className="text-xs font-black text-emerald-300 flex items-center gap-1.5">
                <Activity className="w-3.5 h-3.5" />
                <span>المهام النشطة ({dashboard?.activeTasks.length ?? 0})</span>
              </h5>
              <div className="space-y-1.5 max-h-60 overflow-y-auto">
                {!dashboard?.activeTasks.length ? (
                  <p className="text-[11px] text-slate-400 p-2">لا توجد مهام اختبار نشطة حالياً.</p>
                ) : (
                  dashboard.activeTasks.slice(0, 30).map((task) => (
                    <div
                      key={task.id}
                      className="p-2 rounded-xl bg-slate-900/70 border border-slate-800 text-[11px] space-y-0.5"
                    >
                      <div className="flex items-center justify-between gap-2">
                        <span className="font-bold text-white truncate">
                          {task.appName || task.cardId}
                        </span>
                        <span className="text-emerald-300 font-black tabular-nums shrink-0">
                          {task.daysCompleted}/{task.targetDays} يوم
                        </span>
                      </div>
                      <p className="text-slate-400 truncate">
                        المختبر: {task.testerName || task.testerId} • محجوز: {task.reservedStarsRemaining}⭐ • الحالة: {task.status}
                      </p>
                    </div>
                  ))
                )}
              </div>
            </div>

            <div className="p-3 rounded-2xl bg-slate-800/40 border border-slate-700/80 space-y-2">
              <h5 className="text-xs font-black text-sky-300 flex items-center gap-1.5">
                <FileText className="w-3.5 h-3.5" />
                <span>سجل تدقيق الإدارة ({dashboard?.auditLogs.length ?? 0})</span>
              </h5>
              <div className="space-y-1.5 max-h-60 overflow-y-auto">
                {!dashboard?.auditLogs.length ? (
                  <p className="text-[11px] text-slate-400 p-2">لا توجد إجراءات إدارية مسجلة بعد.</p>
                ) : (
                  dashboard.auditLogs.slice(0, 30).map((log) => (
                    <div
                      key={log.id}
                      className="p-2 rounded-xl bg-slate-900/70 border border-slate-800 text-[11px] space-y-0.5"
                    >
                      <div className="flex items-center justify-between gap-2">
                        <span className="font-bold text-sky-300 truncate">{log.actionType}</span>
                        <span className="text-[10px] text-slate-500 shrink-0" dir="ltr">
                          {new Date(log.createdAt).toLocaleDateString()}
                        </span>
                      </div>
                      <p className="text-slate-300 truncate">
                        المنفذ: {log.actorName || log.actorId}
                        {log.targetUserId ? ` • مستخدم: ${log.targetUserId}` : ''}
                        {log.targetCardId ? ` • بطاقة: ${log.targetCardId}` : ''}
                      </p>
                      {log.details && Object.keys(log.details).length > 0 && (
                        <p className="text-[10px] text-slate-400 truncate" dir="ltr">
                          {JSON.stringify(log.details)}
                        </p>
                      )}
                    </div>
                  ))
                )}
              </div>
            </div>
          </div>

          {/* Star Ledger Transactions */}
          <div className="p-3 rounded-2xl bg-slate-800/40 border border-slate-700/80 space-y-2">
            <h5 className="text-xs font-black text-amber-300 flex items-center gap-1.5">
              <Receipt className="w-3.5 h-3.5" />
              <span>سجل معاملات النجوم ({dashboard?.transactions.length ?? 0})</span>
            </h5>
            <div className="space-y-1.5 max-h-56 overflow-y-auto">
              {!dashboard?.transactions.length ? (
                <p className="text-[11px] text-slate-400 p-2">لا توجد معاملات نجوم مسجلة بعد.</p>
              ) : (
                dashboard.transactions.slice(0, 30).map((tx) => (
                  <div
                    key={tx.id}
                    className="p-2 rounded-xl bg-slate-900/70 border border-slate-800 text-[11px] space-y-0.5"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="font-bold text-white truncate">
                        {tx.userName || tx.userId} ({tx.txType})
                      </span>
                      <span
                        className={`font-black tabular-nums shrink-0 ${
                          tx.starsDelta >= 0 ? 'text-emerald-300' : 'text-rose-300'
                        }`}
                      >
                        {tx.starsDelta >= 0 ? `+${tx.starsDelta}` : tx.starsDelta} ⭐ (رصيد: {tx.balanceAfter})
                      </span>
                    </div>
                    <p className="text-slate-400">{tx.reason}</p>
                  </div>
                ))
              )}
            </div>
          </div>

          {/* Violations & Transfers Compact Audit Logs */}
          <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
            <div className="p-3 rounded-2xl bg-slate-800/40 border border-slate-700/80 space-y-2">
              <h5 className="text-xs font-black text-amber-300">
                أحدث المخالفات ({dashboard?.violations.length ?? 0})
              </h5>
              <div className="space-y-1.5 max-h-56 overflow-y-auto">
                {(dashboard?.violations || []).slice(0, 20).map((v) => (
                  <div
                    key={v.id}
                    className="p-2 rounded-xl bg-slate-900/70 border border-slate-800 text-[11px] space-y-0.5"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="font-bold text-white truncate">
                        {v.userName || v.userId}
                      </span>
                      <span className="text-rose-300 font-black tabular-nums shrink-0">
                        -{v.penaltyStarsDeducted} ⭐
                      </span>
                    </div>
                    <p className="text-slate-400">{v.reason}</p>
                  </div>
                ))}
              </div>
            </div>

            <div className="p-3 rounded-2xl bg-slate-800/40 border border-slate-700/80 space-y-2">
              <h5 className="text-xs font-black text-indigo-300 flex items-center gap-1.5">
                <ArrowLeftRight className="w-3.5 h-3.5" />
                <span>أحدث التحويلات ({dashboard?.transfers.length ?? 0})</span>
              </h5>
              <div className="space-y-1.5 max-h-56 overflow-y-auto">
                {(dashboard?.transfers || []).slice(0, 20).map((t) => (
                  <div
                    key={t.id}
                    className="p-2 rounded-xl bg-slate-900/70 border border-slate-800 text-[11px] space-y-0.5"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="font-bold text-white truncate">
                        {t.fromUserName || t.fromUserId} ← {t.toUserName || t.toUserId}
                      </span>
                      <span className="text-amber-300 font-black tabular-nums shrink-0">
                        {t.starsAmount} ⭐
                      </span>
                    </div>
                    <p className="text-slate-400">{t.reason}</p>
                  </div>
                ))}
              </div>
            </div>
          </div>
        </div>
      ) : (
        <div className="space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-2 p-3.5 rounded-2xl bg-slate-800/60 border border-slate-700/80">
            <div>
              <h4 className="text-xs font-black text-sky-300 flex items-center gap-1.5">
                <Database className="w-4 h-4" />
                <span>فحص تكامل الهويات وقاعدة البيانات والتخزين السحابي</span>
              </h4>
              <p className="text-[11px] text-slate-400 mt-0.5">
                يتحقق من مطابقة الهويات، الحسابات المكررة، السجلات اليتيمة، وحاويات التخزين (public-assets و proofs).
              </p>
            </div>
            <button
              type="button"
              disabled={auditLoading}
              onClick={() => void loadIntegrityAudit()}
              className="px-3 py-1.5 rounded-xl bg-sky-600 hover:bg-sky-500 text-white text-[11px] font-black inline-flex items-center gap-1.5 transition-colors disabled:opacity-50"
            >
              {auditLoading ? (
                <Loader2 className="w-3.5 h-3.5 animate-spin" />
              ) : (
                <RefreshCw className="w-3.5 h-3.5" />
              )}
              <span>تشغيل الفحص الآن</span>
            </button>
          </div>

          {auditError && (
            <div className="p-3 rounded-2xl border border-rose-500/40 bg-rose-950/30 text-xs text-rose-200 flex items-center gap-2">
              <AlertTriangle className="w-4 h-4 text-rose-400 shrink-0" />
              <span>{auditError}</span>
            </div>
          )}

          {auditLoading && !auditSummary ? (
            <div className="py-10 flex items-center justify-center gap-2 text-xs text-slate-400">
              <Loader2 className="w-4 h-4 animate-spin text-sky-400" />
              <span>جارٍ فحص الهويات والتخزين السحابي...</span>
            </div>
          ) : (
            <>
              {conflictInspection && (
                <div className="grid grid-cols-2 sm:grid-cols-4 gap-2.5 text-[11px]">
                  <div className="p-3 rounded-2xl bg-slate-800/60 border border-slate-700/80">
                    <p className="text-slate-400">إجمالي المستخدمين</p>
                    <p className="text-sm font-black text-white tabular-nums mt-0.5">
                      {conflictInspection.total_users}
                    </p>
                  </div>
                  <div className="p-3 rounded-2xl bg-slate-800/60 border border-slate-700/80">
                    <p className="text-slate-400">حسابات الإدارة</p>
                    <p className="text-sm font-black text-indigo-300 tabular-nums mt-0.5">
                      {conflictInspection.admin_users}
                    </p>
                  </div>
                  <div className="p-3 rounded-2xl bg-slate-800/60 border border-slate-700/80">
                    <p className="text-slate-400">روابط الهوية المفعلة</p>
                    <p className="text-sm font-black text-emerald-300 tabular-nums mt-0.5">
                      {auditSummary?.identity_mappings_count ?? 0}
                    </p>
                  </div>
                  <div className="p-3 rounded-2xl bg-slate-800/60 border border-slate-700/80">
                    <p className="text-slate-400">مجموعات بريد مكررة</p>
                    <p
                      className={`text-sm font-black tabular-nums mt-0.5 ${
                        conflictInspection.duplicate_email_groups.length > 0
                          ? 'text-rose-300'
                          : 'text-emerald-300'
                      }`}
                    >
                      {conflictInspection.duplicate_email_groups.length}
                    </p>
                  </div>
                </div>
              )}

              {auditSummary && (
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                  <div className="p-3 rounded-2xl bg-slate-800/40 border border-slate-700/80 space-y-2 text-[11px]">
                    <h5 className="text-xs font-black text-emerald-300">
                      فحص السجلات اليتيمة والنسخ الاحتياطي
                    </h5>
                    <div className="space-y-1 text-slate-300 tabular-nums">
                      <p>بطاقات بلا مالك: {auditSummary.orphan_records.cards_without_owner}</p>
                      <p>محافظ بلا مستخدم: {auditSummary.orphan_records.wallets_without_user}</p>
                      <p>مهام يتيمة: {auditSummary.orphan_records.tasks_without_card_or_users}</p>
                      <p>إثباتات يتيمة: {auditSummary.orphan_records.proofs_without_task}</p>
                      <p>إشعارات يتيمة: {auditSummary.orphan_records.notifications_without_user}</p>
                      <p>
                        مفاتيح الاسترداد (نشطة / مستهلكة):{' '}
                        {auditSummary.recovery_keys_summary.active_unconsumed} /{' '}
                        {auditSummary.recovery_keys_summary.consumed}
                      </p>
                      {conflictInspection && (
                        <>
                          <p>
                            قيد تفرد البريد:{' '}
                            {conflictInspection.has_idx_users_email_unique ? 'مفعّل ✓' : 'غير مفعّل ✗'}
                          </p>
                          <p>
                            جاهزية جداول النسخ الاحتياطي:{' '}
                            {conflictInspection.backup_schema_ready ? 'جاهز ✓' : 'ناقص ✗'}
                          </p>
                        </>
                      )}
                    </div>
                  </div>

                  <div className="p-3 rounded-2xl bg-slate-800/40 border border-slate-700/80 space-y-2 text-[11px]">
                    <h5 className="text-xs font-black text-sky-300 flex items-center gap-1.5">
                      <HardDrive className="w-3.5 h-3.5" />
                      <span>التخزين السحابي وحاويات الملفات</span>
                    </h5>
                    <div className="space-y-1.5">
                      {auditSummary.storage_objects_summary.map((bucket) => (
                        <div
                          key={bucket.bucket_id}
                          className="p-2 rounded-xl bg-slate-900/70 border border-slate-800 flex items-center justify-between"
                        >
                          <span className="font-bold text-white" dir="ltr">
                            {bucket.bucket_id}
                          </span>
                          <span className="text-sky-300 tabular-nums">
                            {bucket.object_count} ملف • {Math.round(bucket.total_bytes / 1024)} KB
                          </span>
                        </div>
                      ))}
                      {auditSummary.unreferenced_storage_summary.map((item) => (
                        <div
                          key={item.bucket_id}
                          className="p-2 rounded-xl bg-slate-900/70 border border-slate-800 flex items-center justify-between"
                        >
                          <span className="text-slate-300">
                            ملفات غير مرجعية ({item.bucket_id})
                          </span>
                          <span
                            className={`font-black tabular-nums ${
                              item.unreferenced_count > 0 ? 'text-amber-300' : 'text-emerald-300'
                            }`}
                          >
                            {item.unreferenced_count}
                          </span>
                        </div>
                      ))}
                    </div>
                  </div>
                </div>
              )}

              {auditSummary && auditSummary.duplicate_emails.length > 0 && (
                <div className="p-3 rounded-2xl bg-rose-950/25 border border-rose-700/60 space-y-1.5 text-[11px]">
                  <p className="font-black text-rose-300">حسابات ببريد مكرر تحتاج مراجعة:</p>
                  {auditSummary.duplicate_emails.map((dup) => (
                    <p key={dup.normalized_email} className="text-rose-200" dir="ltr">
                      {dup.normalized_email} ({dup.count}): {dup.user_ids.join(', ')}
                    </p>
                  ))}
                </div>
              )}
            </>
          )}
        </div>
      )}
    </div>
  );
};

export default AdminStarsManagementTab;
