import React, { useEffect, useMemo, useState } from 'react';
import { useApp } from '../../context/AppContext';
import {
  X,
  ClipboardCheck,
  ExternalLink,
  CheckCircle2,
  Lock,
  Upload,
  Loader2,
  AlertTriangle,
  Star,
  Clock3,
  XCircle,
  RefreshCw,
  Image as ImageIcon,
  ShieldCheck,
  CalendarDays,
  ZoomIn,
} from 'lucide-react';
import { AppImage } from '../common/AppImage';
import {
  deleteImageFromStorage,
  resolveStorageImageUrlDetailed,
  uploadStrictIndividualProofImage,
  type StrictIndividualProofUploadResult,
} from '../../services/imageService';
import { IndividualProof, IndividualTestTask } from '../../types';
import { validateGoogleGroupUrl } from '../../utils/appUrlValidator';

function openExternalUrl(raw?: string | null): void {
  const safeUrl = toSafeExternalUrl(raw);
  if (!safeUrl) return;

  // Open synchronously from the user's click so Android/browser popup policies
  // recognize the action. If the embedded preview blocks a new window, navigate
  // the current tab instead of leaving the tester on the app's preview server.
  try {
    const openedWindow = window.open(safeUrl, '_blank');
    if (openedWindow) {
      openedWindow.opener = null;
      return;
    }
  } catch {
    // Fall through to same-tab navigation when popups are unavailable.
  }

  window.location.assign(safeUrl);
}

function toSafeExternalUrl(raw?: string | null): string | undefined {
  const trimmed = (raw || '').trim();
  if (!trimmed) return undefined;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol === 'https:' || parsed.protocol === 'http:') {
      return parsed.toString();
    }
  } catch {
    return undefined;
  }
  return undefined;
}

export const PrivateProofScreenshotPreview: React.FC<{
  storagePath: string;
  alt: string;
}> = ({ storagePath, alt }) => {
  const [signedUrl, setSignedUrl] = useState<string>('');
  const [loading, setLoading] = useState<boolean>(true);
  const [errorMsg, setErrorMsg] = useState<string>('');
  const [zoomed, setZoomed] = useState<boolean>(false);
  const [retrySeq, setRetrySeq] = useState<number>(0);

  useEffect(() => {
    let active = true;
    setLoading(true);
    setErrorMsg('');

    void resolveStorageImageUrlDetailed(storagePath, 'proofs', {
      forceSigned: retrySeq > 0,
    })
      .then((res) => {
        if (!active) return;
        if (res.url) {
          setSignedUrl(res.url);
        } else {
          setSignedUrl('');
          setErrorMsg(res.failureReason || 'تعذر توليد رابط آمن لصورة الإثبات.');
        }
      })
      .catch((err: unknown) => {
        if (!active) return;
        setSignedUrl('');
        setErrorMsg(err instanceof Error ? err.message : 'تعذر تحميل صورة الإثبات.');
      })
      .finally(() => {
        if (active) setLoading(false);
      });

    return () => {
      active = false;
    };
  }, [storagePath, retrySeq]);

  if (loading) {
    return (
      <div className="h-36 rounded-2xl border border-slate-800 bg-slate-950/80 flex items-center justify-center gap-2 text-xs text-slate-400">
        <Loader2 className="w-4 h-4 animate-spin text-indigo-400" />
        <span>جارٍ فك توقيع لقطة الشاشة الآمنة...</span>
      </div>
    );
  }

  if (!signedUrl || errorMsg) {
    return (
      <div className="p-3 rounded-2xl border border-rose-500/30 bg-rose-950/20 text-xs text-rose-300 flex items-center justify-between gap-2">
        <span className="inline-flex items-center gap-1.5">
          <ImageIcon className="w-4 h-4 shrink-0" />
          <span>{errorMsg || 'تعذر عرض الصورة.'}</span>
        </span>
        <button
          type="button"
          onClick={() => setRetrySeq((s) => s + 1)}
          className="px-2.5 py-1 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-200 font-bold shrink-0"
        >
          إعادة المحاولة
        </button>
      </div>
    );
  }

  return (
    <>
      <div className="relative group rounded-2xl overflow-hidden border border-slate-700 bg-slate-950">
        <img
          src={signedUrl}
          alt={alt}
          className="w-full max-h-56 object-contain cursor-zoom-in"
          onClick={() => setZoomed(true)}
        />
        <button
          type="button"
          onClick={() => setZoomed(true)}
          className="absolute bottom-2 left-2 px-2.5 py-1 rounded-xl bg-slate-950/85 hover:bg-slate-900 text-white text-[10px] font-bold border border-slate-700 inline-flex items-center gap-1"
        >
          <ZoomIn className="w-3 h-3" />
          <span>تكبير</span>
        </button>
      </div>

      {zoomed && (
        <div
          className="fixed inset-0 z-[70] bg-slate-950/90 backdrop-blur-md flex items-center justify-center p-4"
          onClick={() => setZoomed(false)}
        >
          <div className="relative max-w-4xl max-h-[90vh]" onClick={(e) => e.stopPropagation()}>
            <button
              type="button"
              onClick={() => setZoomed(false)}
              className="absolute -top-3 -left-3 p-2 rounded-full bg-slate-800 hover:bg-slate-700 text-white border border-slate-600 shadow-lg"
            >
              <X className="w-4 h-4" />
            </button>
            <img
              src={signedUrl}
              alt={alt}
              className="max-w-full max-h-[85vh] rounded-2xl object-contain border border-slate-700"
            />
          </div>
        </div>
      )}
    </>
  );
};

export const AppTestingWorkspaceModal: React.FC = () => {
  const {
    currentUser,
    isTestingWorkspaceOpen,
    setIsTestingWorkspaceOpen,
    activeWorkspaceTab,
    setActiveWorkspaceTab,
    selectedTaskIdForWorkspace,
    setSelectedTaskIdForWorkspace,
    myTasks,
    myProofs,
    incomingProofs,
    serverUtcDate,
    starSettings,
    cards,
    recordTaskStep,
    submitIndividualProof,
    reviewIndividualProof,
    refreshIndividualTestingState,
    isIndividualStateLoading,
    addToast,
  } = useApp();

  const [incomingFilter, setIncomingFilter] = useState<'pending' | 'all' | 'accepted' | 'rejected'>(
    'pending'
  );
  const [stepBusy, setStepBusy] = useState<string | null>(null);
  const [uploadPercent, setUploadPercent] = useState<number>(0);
  const [isUploadingProof, setIsUploadingProof] = useState<boolean>(false);
  const [proofNote, setProofNote] = useState<string>('');
  const [rejectionReasons, setRejectionReasons] = useState<Record<string, string>>({});
  const [reviewBusyId, setReviewBusyId] = useState<string | null>(null);
  const [proofClockNow, setProofClockNow] = useState<number>(() => Date.now());

  useEffect(() => {
    const interval = window.setInterval(() => setProofClockNow(Date.now()), 30_000);
    return () => window.clearInterval(interval);
  }, []);

  const selectedTask: IndividualTestTask | null = useMemo(() => {
    if (myTasks.length === 0) return null;
    if (selectedTaskIdForWorkspace) {
      const found = myTasks.find((t) => t.id === selectedTaskIdForWorkspace);
      if (found) return found;
    }
    return myTasks[0];
  }, [myTasks, selectedTaskIdForWorkspace]);

  const selectedTaskCard = useMemo(() => {
    if (!selectedTask) return null;
    return cards.find((c) => c.id === selectedTask.cardId) || null;
  }, [cards, selectedTask]);

  const rawGroupUrl = selectedTask?.groupUrl || selectedTaskCard?.groupUrl || '';
  const groupUrlValidation = validateGoogleGroupUrl(rawGroupUrl);
  const resolvedGroupUrl = groupUrlValidation.valid
    ? groupUrlValidation.normalizedUrl
    : toSafeExternalUrl(rawGroupUrl);
  const resolvedWebOptInUrl = toSafeExternalUrl(
    selectedTask?.webOptInUrl || selectedTaskCard?.webOptInUrl
  );
  const resolvedDownloadUrl = toSafeExternalUrl(
    selectedTask?.downloadUrl || selectedTaskCard?.downloadUrl
  );
  const resolvedAppName = selectedTask?.appName || selectedTaskCard?.appName || 'تطبيق';
  const resolvedAppIconUrl = selectedTask?.appIconUrl || selectedTaskCard?.appIcon || '';
  const resolvedOwnerName = selectedTask?.ownerName || selectedTaskCard?.ownerName || 'مطور';

  const selectedTaskProofs = useMemo(() => {
    if (!selectedTask) return [];
    return myProofs.filter((p) => p.taskId === selectedTask.id);
  }, [myProofs, selectedTask]);

  const downloadProof = useMemo(
    () => selectedTaskProofs.find((p) => p.proofKind === 'download') || null,
    [selectedTaskProofs]
  );

  const latestDailyProof = useMemo(
    () =>
      selectedTaskProofs
        .filter((p) => p.proofKind === 'daily')
        .sort((a, b) => Date.parse(b.submittedAt) - Date.parse(a.submittedAt))[0] || null,
    [selectedTaskProofs]
  );

  const lastAcceptedProof = useMemo(
    () =>
      selectedTaskProofs
        .filter((p) => p.status === 'accepted')
        .sort((a, b) => Date.parse(b.submittedAt) - Date.parse(a.submittedAt))[0] || null,
    [selectedTaskProofs]
  );

  const dailyProofWaitMs = lastAcceptedProof?.submittedAt
    ? Math.max(0, Date.parse(lastAcceptedProof.submittedAt) + 24 * 60 * 60 * 1000 - proofClockNow)
    : 0;
  const hasPendingDailyProof = selectedTaskProofs.some(
    (p) => p.proofKind === 'daily' && p.status === 'pending'
  );
  const canSubmitDailyProof = !hasPendingDailyProof && dailyProofWaitMs === 0;
  const visibleDailyProof =
    latestDailyProof &&
    (latestDailyProof.status !== 'accepted' || dailyProofWaitMs > 0)
      ? latestDailyProof
      : null;
  const dailyWaitHours = Math.floor(dailyProofWaitMs / (60 * 60 * 1000));
  const dailyWaitMinutes = Math.floor((dailyProofWaitMs % (60 * 60 * 1000)) / (60 * 1000));

  const filteredIncomingProofs = useMemo(() => {
    if (incomingFilter === 'all') return incomingProofs;
    return incomingProofs.filter((p) => p.status === incomingFilter);
  }, [incomingProofs, incomingFilter]);

  const pendingIncomingCount = useMemo(
    () => incomingProofs.filter((p) => p.status === 'pending').length,
    [incomingProofs]
  );

  if (!isTestingWorkspaceOpen || !currentUser) return null;

  const handleStep = async (
    taskId: string,
    step: 'google_group' | 'web_opt_in' | 'play_store_click'
  ) => {
    setStepBusy(`${taskId}:${step}`);
    try {
      await recordTaskStep(taskId, step);
    } catch (err) {
      addToast(
        'تعذر حفظ الخطوة',
        err instanceof Error ? err.message : 'حدث خطأ أثناء توثيق الخطوة.',
        'error'
      );
    } finally {
      setStepBusy(null);
    }
  };

  const handleUploadProof = async (
    e: React.ChangeEvent<HTMLInputElement>,
    task: IndividualTestTask,
    proofKind: 'download' | 'daily'
  ) => {
    const file = e.target.files?.[0];
    e.target.value = '';
    if (!file || isUploadingProof) return;

    setIsUploadingProof(true);
    setUploadPercent(10);
    let uploaded: StrictIndividualProofUploadResult | null = null;
    try {
      uploaded = await uploadStrictIndividualProofImage({
        file,
        taskId: task.id,
        onProgress: (p) => setUploadPercent(p),
      });
      await submitIndividualProof({
        taskId: task.id,
        proofKind,
        storagePath: uploaded.storagePath,
        fileHash: uploaded.fileHash,
        note: proofNote.trim() || undefined,
      });
      setProofNote('');
    } catch (err) {
      if (uploaded?.storagePath) {
        await deleteImageFromStorage(uploaded.storagePath, 'proofs').catch(() => {});
      }
      addToast(
        'فشل رفع الإثبات',
        err instanceof Error ? err.message : 'تعذر رفع لقطة الشاشة أو إرسال الإثبات.',
        'error'
      );
    } finally {
      setIsUploadingProof(false);
      setUploadPercent(0);
    }
  };

  const handleReview = async (proof: IndividualProof, decision: 'accepted' | 'rejected') => {
    const reason = (rejectionReasons[proof.id] || '').trim();
    if (decision === 'rejected' && !reason) {
      addToast('سبب الرفض مطلوب', 'يرجى كتابة سبب واضح للرفض ليتمكن المختبر من تصحيح الإثبات.', 'warning');
      return;
    }

    setReviewBusyId(proof.id);
    try {
      await reviewIndividualProof({
        proofId: proof.id,
        decision,
        rejectionReason: decision === 'rejected' ? reason : undefined,
      });
      setRejectionReasons((prev) => {
        const next = { ...prev };
        delete next[proof.id];
        return next;
      });
    } catch (err) {
      addToast(
        'تعذر تنفيذ المراجعة',
        err instanceof Error ? err.message : 'حدث خطأ أثناء مراجعة الإثبات.',
        'error'
      );
    } finally {
      setReviewBusyId(null);
    }
  };

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center p-2.5 sm:p-5 bg-slate-950/85 backdrop-blur-md overflow-y-auto"
      dir="rtl"
      onClick={() => setIsTestingWorkspaceOpen(false)}
    >
      <div
        className="bg-slate-900 rounded-3xl max-w-4xl w-full p-4 sm:p-6 border border-slate-800 shadow-2xl relative my-4 max-h-[92vh] flex flex-col text-white"
        onClick={(e) => e.stopPropagation()}
      >
        {/* Modal Header */}
        <div className="flex items-center justify-between pb-4 border-b border-slate-800 shrink-0 gap-3">
          <div className="flex items-center gap-3 min-w-0">
            <div className="w-11 h-11 rounded-2xl bg-indigo-500/15 text-indigo-400 border border-indigo-500/30 flex items-center justify-center shrink-0">
              <ClipboardCheck className="w-5 h-5" />
            </div>
            <div className="min-w-0">
              <h3 className="text-base font-black text-white truncate">
                مساحة الاختبارات الفردية ومراجعة الإثباتات
              </h3>
              <p className="text-[11px] text-slate-400 mt-0.5 flex items-center gap-2 flex-wrap">
                <span>اليوم العالمي المعتمد (UTC):</span>
                <span className="font-mono text-indigo-300 font-bold" dir="ltr">
                  {serverUtcDate}
                </span>
              </p>
            </div>
          </div>

          <div className="flex items-center gap-2 shrink-0">
            <button
              type="button"
              onClick={() => void refreshIndividualTestingState()}
              disabled={isIndividualStateLoading}
              className="p-2 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-300 transition-colors disabled:opacity-50"
              title="تحديث البيانات"
            >
              <RefreshCw className={`w-4 h-4 ${isIndividualStateLoading ? 'animate-spin' : ''}`} />
            </button>
            <button
              type="button"
              onClick={() => setIsTestingWorkspaceOpen(false)}
              className="p-2 rounded-xl text-slate-400 hover:text-white hover:bg-slate-800 transition-colors"
            >
              <X className="w-5 h-5" />
            </button>
          </div>
        </div>

        {/* Workspace Top Tabs */}
        <div className="grid grid-cols-2 gap-2 p-1 rounded-2xl bg-slate-950 border border-slate-800 mt-4 shrink-0">
          <button
            type="button"
            onClick={() => setActiveWorkspaceTab('tester')}
            className={`py-2.5 px-3 rounded-xl text-xs font-black flex items-center justify-center gap-2 transition-colors ${
              activeWorkspaceTab === 'tester'
                ? 'bg-indigo-600 text-white'
                : 'text-slate-400 hover:text-white'
            }`}
          >
            <span>اختباراتي كمختبر ({myTasks.length})</span>
          </button>
          <button
            type="button"
            onClick={() => setActiveWorkspaceTab('incoming')}
            className={`py-2.5 px-3 rounded-xl text-xs font-black flex items-center justify-center gap-2 transition-colors ${
              activeWorkspaceTab === 'incoming'
                ? 'bg-indigo-600 text-white'
                : 'text-slate-400 hover:text-white'
            }`}
          >
            <span>إثباتات تطبيقاتي الواردة</span>
            {pendingIncomingCount > 0 && (
              <span className="px-2 py-0.5 rounded-full bg-amber-400 text-slate-950 text-[10px] font-black tabular-nums">
                {pendingIncomingCount} جديد
              </span>
            )}
          </button>
        </div>

        {/* Body */}
        <div className="overflow-y-auto flex-1 mt-4 pr-1 pl-1 space-y-4">
          {activeWorkspaceTab === 'tester' ? (
            myTasks.length === 0 ? (
              <div className="py-14 text-center rounded-3xl border border-dashed border-slate-800 bg-slate-950/50 space-y-2 px-4">
                <ClipboardCheck className="w-10 h-10 text-slate-600 mx-auto" />
                <p className="text-sm font-black text-slate-200">لا توجد لديك مهام اختبار جارية بعد</p>
                <p className="text-xs text-slate-400 max-w-md mx-auto leading-relaxed">
                  اختر أي تطبيق متاح في الصفحة الرئيسية واضغط «ابدأ الاختبار واربح نجوماً» لحجز مكافأتك
                  والبدء بالخطوات الـ 4 وإثباتات الـ 14 يوماً.
                </p>
              </div>
            ) : (
              <div className="space-y-4">
                {/* Task Selector Strip */}
                <div className="flex gap-2 overflow-x-auto pb-1">
                  {myTasks.map((task) => {
                    const isSelected = selectedTask?.id === task.id;
                    const taskCard = cards.find((c) => c.id === task.cardId);
                    const taskAppName = task.appName || taskCard?.appName || 'تطبيق';
                    const taskAppIcon = task.appIconUrl || taskCard?.appIcon || '';
                    return (
                      <button
                        key={task.id}
                        type="button"
                        onClick={() => setSelectedTaskIdForWorkspace(task.id)}
                        className={`flex items-center gap-2.5 px-3 py-2 rounded-2xl border text-right transition-all shrink-0 ${
                          isSelected
                            ? 'bg-indigo-600/20 border-indigo-500 text-white shadow-sm'
                            : 'bg-slate-800/60 border-slate-800 text-slate-300 hover:border-slate-700'
                        }`}
                      >
                        <AppImage
                          src={taskAppIcon}
                          alt={taskAppName}
                          fallbackType="app"
                          enableLightbox={false}
                          containerClassName="w-8 h-8 rounded-xl shrink-0 bg-slate-950 p-0.5"
                          className="w-full h-full object-contain rounded-lg"
                        />
                        <div className="min-w-0">
                          <p className="text-xs font-black truncate max-w-[130px]">
                            {taskAppName}
                          </p>
                          <p className="text-[10px] text-slate-400 tabular-nums">
                            {task.daysCompleted}/{task.targetDays} يوم • {task.totalRewardPaid}⭐
                          </p>
                        </div>
                      </button>
                    );
                  })}
                </div>

                {selectedTask && (
                  <div className="rounded-3xl border border-slate-800 bg-slate-950/60 p-4 sm:p-5 space-y-5">
                    {/* Task Summary Header */}
                    <div className="flex flex-wrap items-center justify-between gap-3 pb-4 border-b border-slate-800">
                      <div className="flex items-center gap-3 min-w-0">
                        <AppImage
                          src={resolvedAppIconUrl}
                          alt={resolvedAppName}
                          fallbackType="app"
                          enableLightbox={false}
                          containerClassName="w-12 h-12 rounded-2xl shrink-0 bg-slate-900 border border-slate-700 p-1"
                          className="w-full h-full object-contain rounded-xl"
                        />
                        <div className="min-w-0">
                          <h4 className="text-sm font-black text-white truncate">
                            {resolvedAppName}
                          </h4>
                          <p className="text-[11px] text-slate-400">
                            المطور: {resolvedOwnerName} • محجوز لك:{' '}
                            <span className="text-amber-300 font-bold tabular-nums">
                              {selectedTask.reservedStarsRemaining} ⭐ متبقية
                            </span>{' '}
                            (مكتسب حتى الآن:{' '}
                            <span className="text-emerald-300 font-bold tabular-nums">
                              {selectedTask.totalRewardPaid} ⭐
                            </span>
                            )
                          </p>
                        </div>
                      </div>

                      <div className="flex items-center gap-2 flex-wrap">
                        <span
                          className={`px-2.5 py-1 rounded-full text-[11px] font-black border ${
                            selectedTask.status === 'completed'
                              ? 'bg-emerald-500/15 text-emerald-300 border-emerald-500/35'
                              : selectedTask.status === 'paused_insufficient_balance'
                                ? 'bg-amber-500/15 text-amber-300 border-amber-500/35'
                                : 'bg-indigo-500/15 text-indigo-300 border-indigo-500/35'
                          }`}
                        >
                          {selectedTask.status === 'completed'
                            ? 'مكتمل 14/14 ✓'
                            : selectedTask.status === 'paused_insufficient_balance'
                              ? 'متوقف لنقص رصيد المالك'
                              : selectedTask.downloadProofStatus === 'accepted'
                                ? `الاختبار اليومي (${selectedTask.daysCompleted}/${selectedTask.targetDays})`
                                : 'المرحلة 1: التثبيت وإثبات التنزيل'}
                        </span>
                      </div>
                    </div>

                    <div className="rounded-2xl border border-amber-500/35 bg-amber-500/10 px-3.5 py-3 text-[11px] leading-relaxed text-amber-100">
                      <p className="font-black text-amber-300 mb-1">تذكير مهم — هذا التطبيق ضمن اختباراتك</p>
                      أبقِ التطبيق مثبتاً على هاتفك طوال مدة الاختبار ({selectedTask.targetDays} يوماً)، وافتحه يومياً.
                      إثبات التثبيت الأول يكون بلقطة شاشة من صفحة التطبيق في Google Play بعد التثبيت،
                      ثم ارفع كل يوم لقطة شاشة حديثة من داخل التطبيق لإثبات استخدامه.
                      يُصرف نجمتان معاً عند قبول إثبات التثبيت الأول (نجمة للتنزيل ونجمة للاختبار)، ثم نجمة عن كل إثبات يومي مقبول، بحد إثبات واحد كل 24 ساعة.
                    </div>

                    {/* Phase 1: Mandatory 4-Step Sequential Verification */}
                    <div className="space-y-3">
                      <h5 className="text-xs font-black text-indigo-300 flex items-center gap-1.5">
                        <ShieldCheck className="w-4 h-4" />
                        <span>المرحلة الأولى: التسلسل الإجباري قبل فتح الاختبار اليومي</span>
                      </h5>

                      <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5 text-xs">
                        {/* Step 1: Google Group */}
                        <div
                          className={`p-3 rounded-2xl border space-y-2 ${
                            selectedTask.googleGroupJoined
                              ? 'border-emerald-500/35 bg-emerald-500/10'
                              : 'border-slate-800 bg-slate-900'
                          }`}
                        >
                          <div className="flex items-center justify-between gap-2">
                            <span className="font-black text-white">1. الانضمام لجروب Google</span>
                            {selectedTask.googleGroupJoined && (
                              <CheckCircle2 className="w-4 h-4 text-emerald-400 shrink-0" />
                            )}
                          </div>
                          <div className="flex items-center gap-2 flex-wrap">
                            {resolvedGroupUrl && (
                              <a
                                href={resolvedGroupUrl}
                                target="_blank"
                                rel="noopener noreferrer"
                                onClick={(event) => {
                                  event.preventDefault();
                                  openExternalUrl(resolvedGroupUrl);
                                }}
                                className="px-2.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-indigo-300 font-bold inline-flex items-center gap-1 text-[11px]"
                              >
                                <ExternalLink className="w-3 h-3" />
                                <span>فتح الجروب</span>
                              </a>
                            )}
                            {!selectedTask.googleGroupJoined && (
                              <button
                                type="button"
                                disabled={stepBusy === `${selectedTask.id}:google_group`}
                                onClick={() => void handleStep(selectedTask.id, 'google_group')}
                                className="px-3 py-1.5 rounded-xl bg-indigo-600 hover:bg-indigo-500 text-white font-bold text-[11px] disabled:opacity-50"
                              >
                                {stepBusy === `${selectedTask.id}:google_group`
                                  ? 'جارٍ الحفظ...'
                                  : 'تأكيد الانضمام'}
                              </button>
                            )}
                          </div>
                        </div>

                        {/* Step 2: Web Opt-in */}
                        <div
                          className={`p-3 rounded-2xl border space-y-2 ${
                            selectedTask.webOptInCompleted
                              ? 'border-emerald-500/35 bg-emerald-500/10'
                              : !selectedTask.googleGroupJoined
                                ? 'border-slate-800 bg-slate-900/40 opacity-60'
                                : 'border-slate-800 bg-slate-900'
                          }`}
                        >
                          <div className="flex items-center justify-between gap-2">
                            <span className="font-black text-white">2. التسجيل كمختبر (Opt-in)</span>
                            {selectedTask.webOptInCompleted ? (
                              <CheckCircle2 className="w-4 h-4 text-emerald-400 shrink-0" />
                            ) : (
                              !selectedTask.googleGroupJoined && (
                                <Lock className="w-3.5 h-3.5 text-slate-500 shrink-0" />
                              )
                            )}
                          </div>
                          <div className="flex items-center gap-2 flex-wrap">
                            {selectedTask.googleGroupJoined && resolvedWebOptInUrl && (
                              <a
                                href={resolvedWebOptInUrl}
                                target="_blank"
                                rel="noopener noreferrer"
                                onClick={(event) => {
                                  event.preventDefault();
                                  openExternalUrl(resolvedWebOptInUrl);
                                }}
                                className="px-2.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-indigo-300 font-bold inline-flex items-center gap-1 text-[11px]"
                              >
                                <ExternalLink className="w-3 h-3" />
                                <span>فتح رابط Opt-in</span>
                              </a>
                            )}
                            {selectedTask.googleGroupJoined && !selectedTask.webOptInCompleted && (
                              <button
                                type="button"
                                disabled={stepBusy === `${selectedTask.id}:web_opt_in`}
                                onClick={() => void handleStep(selectedTask.id, 'web_opt_in')}
                                className="px-3 py-1.5 rounded-xl bg-indigo-600 hover:bg-indigo-500 text-white font-bold text-[11px] disabled:opacity-50"
                              >
                                {stepBusy === `${selectedTask.id}:web_opt_in`
                                  ? 'جارٍ الحفظ...'
                                  : 'تأكيد التسجيل'}
                              </button>
                            )}
                          </div>
                        </div>

                        {/* Step 3: Google Play Download Click */}
                        <div
                          className={`p-3 rounded-2xl border space-y-2 ${
                            selectedTask.downloadLinkClicked
                              ? 'border-emerald-500/35 bg-emerald-500/10'
                              : !selectedTask.webOptInCompleted
                                ? 'border-slate-800 bg-slate-900/40 opacity-60'
                                : 'border-slate-800 bg-slate-900'
                          }`}
                        >
                          <div className="flex items-center justify-between gap-2">
                            <span className="font-black text-white">3. تنزيل التطبيق من Google Play</span>
                            {selectedTask.downloadLinkClicked ? (
                              <CheckCircle2 className="w-4 h-4 text-emerald-400 shrink-0" />
                            ) : (
                              !selectedTask.webOptInCompleted && (
                                <Lock className="w-3.5 h-3.5 text-slate-500 shrink-0" />
                              )
                            )}
                          </div>
                          {selectedTask.webOptInCompleted && (
                            <div className="flex items-center gap-2 flex-wrap">
                              {resolvedDownloadUrl ? (
                                <a
                                  href={resolvedDownloadUrl}
                                  target="_blank"
                                  rel="noopener noreferrer"
                                  onClick={(event) => {
                                    event.preventDefault();
                                    openExternalUrl(resolvedDownloadUrl);
                                    if (stepBusy !== `${selectedTask.id}:play_store_click`) {
                                      void handleStep(selectedTask.id, 'play_store_click');
                                    }
                                  }}
                                  className="px-3 py-1.5 rounded-xl bg-indigo-600 hover:bg-indigo-500 text-white font-bold text-[11px] inline-flex items-center gap-1.5"
                                >
                                  <ExternalLink className="w-3 h-3" />
                                  <span>
                                    {stepBusy === `${selectedTask.id}:play_store_click`
                                      ? 'جارٍ الحفظ...'
                                      : selectedTask.downloadLinkClicked
                                        ? 'فتح صفحة المتجر مجدداً'
                                        : 'فتح Google Play وتأكيد الخطوة'}
                                  </span>
                                </a>
                              ) : (
                                <button
                                  type="button"
                                  disabled={stepBusy === `${selectedTask.id}:play_store_click`}
                                  onClick={() => void handleStep(selectedTask.id, 'play_store_click')}
                                  className="px-3 py-1.5 rounded-xl bg-indigo-600 hover:bg-indigo-500 text-white font-bold text-[11px] inline-flex items-center gap-1.5 disabled:opacity-50"
                                >
                                  <ExternalLink className="w-3 h-3" />
                                  <span>
                                    {stepBusy === `${selectedTask.id}:play_store_click`
                                      ? 'جارٍ الحفظ...'
                                      : 'تأكيد خطوة التنزيل'}
                                  </span>
                                </button>
                              )}
                            </div>
                          )}
                        </div>

                        {/* Step 4: Mandatory Download Proof Upload */}
                        <div
                          className={`p-3 rounded-2xl border space-y-2 ${
                            selectedTask.downloadProofStatus === 'accepted'
                              ? 'border-emerald-500/35 bg-emerald-500/10'
                              : !selectedTask.downloadLinkClicked
                                ? 'border-slate-800 bg-slate-900/40 opacity-60'
                                : 'border-amber-500/40 bg-amber-500/10'
                          }`}
                        >
                          <div className="flex items-center justify-between gap-2">
                            <span className="font-black text-white">
                              4. إثبات التنزيل والاختبار (+{selectedTask.downloadRewardStars} ⭐)
                            </span>
                            <span className="text-[10px] font-black">
                              {selectedTask.downloadProofStatus === 'accepted'
                                ? 'مقبول ✓'
                                : selectedTask.downloadProofStatus === 'pending'
                                  ? 'بانتظار المراجعة'
                                  : selectedTask.downloadProofStatus === 'rejected'
                                    ? 'مرفوض — أعد الرفع'
                                    : 'مطلوب'}
                            </span>
                          </div>

                          {selectedTask.downloadProofStatus === 'rejected' &&
                            downloadProof?.rejectionReason && (
                              <p className="text-[11px] text-rose-300 bg-rose-950/50 border border-rose-500/30 rounded-xl p-2">
                                سبب الرفض: {downloadProof.rejectionReason}
                              </p>
                            )}

                          {selectedTask.downloadLinkClicked &&
                            (selectedTask.downloadProofStatus === 'not_submitted' ||
                              selectedTask.downloadProofStatus === 'rejected') && (
                              <label className="w-full px-3 py-2 rounded-xl bg-amber-400 hover:bg-amber-300 text-slate-950 font-black text-[11px] cursor-pointer inline-flex items-center justify-center gap-1.5">
                                {isUploadingProof ? (
                                  <>
                                    <Loader2 className="w-3.5 h-3.5 animate-spin" />
                                    <span>جارٍ الرفع ({uploadPercent}%)...</span>
                                  </>
                                ) : (
                                  <>
                                    <Upload className="w-3.5 h-3.5" />
                                    <span>
                                      {selectedTask.downloadProofStatus === 'rejected'
                                        ? 'إعادة رفع لقطة إثبات التنزيل والاختبار'
                                        : 'رفع لقطة شاشة إثبات التنزيل والاختبار (+2⭐)'}
                                    </span>
                                  </>
                                )}
                                <input
                                  type="file"
                                  accept="image/jpeg,image/png,image/webp"
                                  className="hidden"
                                  disabled={isUploadingProof}
                                  onChange={(e) => void handleUploadProof(e, selectedTask, 'download')}
                                />
                              </label>
                            )}
                        </div>
                      </div>
                    </div>

                    {/* Phase 2: 14-Day Daily Proofs (Unlocked ONLY after Download Proof accepted) */}
                    {selectedTask.downloadProofStatus === 'accepted' ? (
                      <div className="space-y-3 pt-2 border-t border-slate-800">
                        <div className="flex flex-wrap items-center justify-between gap-2">
                          <h5 className="text-xs font-black text-emerald-300 flex items-center gap-1.5">
                            <CalendarDays className="w-4 h-4" />
                            <span>
                              المرحلة الثانية: الاختبار اليومي ({selectedTask.daysCompleted} /{' '}
                              {selectedTask.targetDays} يوماً)
                            </span>
                          </h5>
                          <span className="text-[11px] font-bold text-slate-300 tabular-nums">
                            {selectedTask.violationsCount === 0
                              ? `مؤهل لمكافأة الالتزام (+${starSettings.commitmentBonusStars}⭐)`
                              : `مخالفات هذه المهمة: ${selectedTask.violationsCount}`}
                          </span>
                        </div>

                        <div className="h-2.5 rounded-full bg-slate-800 overflow-hidden">
                          <div
                            className="h-full rounded-full bg-gradient-to-l from-emerald-400 to-indigo-500 transition-all duration-500"
                            style={{
                              width: `${Math.min(
                                100,
                                Math.round(
                                  (selectedTask.daysCompleted / Math.max(1, selectedTask.targetDays)) *
                                    100
                                )
                              )}%`,
                            }}
                          />
                        </div>

                        {selectedTask.status === 'completed' ? (
                          <div className="p-3.5 rounded-2xl bg-emerald-500/15 border border-emerald-500/40 text-xs text-emerald-200 font-bold">
                            تم إتمام الـ {selectedTask.targetDays} يوماً كاملة لهذا التطبيق بنجاح!
                          </div>
                        ) : selectedTask.status === 'paused_insufficient_balance' ? (
                          <div className="p-3.5 rounded-2xl bg-amber-500/15 border border-amber-500/40 text-xs text-amber-200 font-bold">
                            تم إيقاف هذه المهمة مؤقتاً بسبب نقص رصيد مالك التطبيق أو إلغاء البطاقة.
                          </div>
                        ) : (
                          <div className="p-4 rounded-2xl border border-slate-800 bg-slate-900 space-y-3">
                            <div className="flex items-center justify-between gap-2 text-xs">
                              <span className="font-black text-white">
                                الإثبات اليومي — المكافأة +{selectedTask.dailyRewardStars} ⭐ (مرة كل 24 ساعة)
                              </span>
                              {visibleDailyProof && (
                                <span
                                  className={`px-2 py-0.5 rounded-full text-[10px] font-black ${
                                    visibleDailyProof.status === 'accepted'
                                      ? 'bg-emerald-500/20 text-emerald-300'
                                      : visibleDailyProof.status === 'rejected'
                                        ? 'bg-rose-500/20 text-rose-300'
                                        : 'bg-amber-500/20 text-amber-300'
                                  }`}
                                >
                                  {visibleDailyProof.status === 'accepted'
                                    ? 'مقبول — انتظر موعد الإثبات التالي ✓'
                                    : visibleDailyProof.status === 'rejected'
                                      ? 'مرفوض — أعد الرفع'
                                      : 'بانتظار المراجعة'}
                                </span>
                              )}
                            </div>

                            {visibleDailyProof?.status === 'rejected' &&
                              visibleDailyProof.rejectionReason && (
                                <p className="text-[11px] text-rose-300 bg-rose-950/60 border border-rose-500/35 rounded-xl p-2.5">
                                  سبب الرفض: {visibleDailyProof.rejectionReason}
                                </p>
                              )}

                            {dailyProofWaitMs > 0 && (
                              <div className="rounded-xl border border-amber-500/30 bg-amber-500/10 p-3 text-[11px] font-bold text-amber-200">
                                لا يمكن إرسال إثبات جديد قبل مرور 24 ساعة كاملة على آخر إثبات مقبول.
                                الوقت المتبقي تقريباً: {dailyWaitHours} ساعة و{dailyWaitMinutes} دقيقة.
                              </div>
                            )}

                            {canSubmitDailyProof &&
                              (!visibleDailyProof || visibleDailyProof.status === 'rejected') && (
                              <div className="space-y-2.5">
                                <input
                                  type="text"
                                  value={proofNote}
                                  onChange={(e) => setProofNote(e.target.value)}
                                  placeholder="ملاحظة اختيارية لصاحب التطبيق حول تجربتك اليوم..."
                                  className="w-full px-3 py-2 rounded-xl bg-slate-950 border border-slate-800 text-xs text-white placeholder-slate-500 outline-none focus:border-indigo-500"
                                />
                                <label className="w-full px-4 py-2.5 rounded-xl bg-indigo-600 hover:bg-indigo-500 text-white font-black text-xs cursor-pointer flex items-center justify-center gap-2">
                                  {isUploadingProof ? (
                                    <>
                                      <Loader2 className="w-4 h-4 animate-spin" />
                                      <span>جارٍ رفع لقطة الشاشة الآمنة ({uploadPercent}%)...</span>
                                    </>
                                  ) : (
                                    <>
                                      <Upload className="w-4 h-4" />
                                      <span>
                                        {visibleDailyProof?.status === 'rejected'
                                          ? 'إعادة رفع إثبات اليوم (لقطة شاشة جديدة)'
                                          : 'رفع إثبات الاختبار اليومي (+1⭐)'}
                                      </span>
                                    </>
                                  )}
                                  <input
                                    type="file"
                                    accept="image/jpeg,image/png,image/webp"
                                    className="hidden"
                                    disabled={isUploadingProof || !canSubmitDailyProof}
                                    onChange={(e) => void handleUploadProof(e, selectedTask, 'daily')}
                                  />
                                </label>
                              </div>
                            )}

                            {visibleDailyProof && visibleDailyProof.status !== 'rejected' && (
                              <PrivateProofScreenshotPreview
                                storagePath={visibleDailyProof.storagePath}
                                alt={`إثبات اليوم ${serverUtcDate}`}
                              />
                            )}
                          </div>
                        )}
                      </div>
                    ) : (
                      <div className="p-3.5 rounded-2xl border border-slate-800 bg-slate-900/70 text-xs text-slate-400 flex items-center gap-2">
                        <Lock className="w-4 h-4 text-amber-400 shrink-0" />
                        <span>
                          يُتاح إثبات يومي واحد كل 24 ساعة لمدة 14 يوماً بعد اعتماد إثبات التثبيت الأول
                          من قِبل صاحب التطبيق أو الإدارة.
                        </span>
                      </div>
                    )}

                    {/* Past Proofs History for this task */}
                    {selectedTaskProofs.length > 0 && (
                      <div className="space-y-2 pt-2 border-t border-slate-800">
                        <p className="text-xs font-black text-slate-300">
                          سجل الإثباتات المرفوعة لهذه المهمة ({selectedTaskProofs.length})
                        </p>
                        <div className="space-y-1.5">
                          {selectedTaskProofs.map((pr) => (
                            <div
                              key={pr.id}
                              className="p-2.5 rounded-xl border border-slate-800 bg-slate-900/80 flex items-center justify-between gap-2 text-[11px]"
                            >
                              <div className="flex items-center gap-2 min-w-0">
                                <span className="font-bold text-white">
                                  {pr.proofKind === 'download'
                                    ? 'إثبات التنزيل'
                                    : `اليوم #${pr.dayNumber ?? '-'}`}
                                </span>
                                <span className="text-slate-400 font-mono" dir="ltr">
                                  {pr.proofUtcDate}
                                </span>
                                <span className="text-slate-500">محاولة {pr.attemptNumber}</span>
                              </div>
                              <span
                                className={`px-2 py-0.5 rounded-full font-bold ${
                                  pr.status === 'accepted'
                                    ? 'bg-emerald-500/15 text-emerald-300'
                                    : pr.status === 'rejected'
                                      ? 'bg-rose-500/15 text-rose-300'
                                      : 'bg-amber-500/15 text-amber-300'
                                }`}
                              >
                                {pr.status === 'accepted'
                                  ? `مقبول (+${pr.rewardStarsPaid}⭐)`
                                  : pr.status === 'rejected'
                                    ? 'مرفوض'
                                    : 'قيد المراجعة'}
                              </span>
                            </div>
                          ))}
                        </div>
                      </div>
                    )}
                  </div>
                )}
              </div>
            )
          ) : (
            /* Owner Incoming Proofs Review Tab */
            <div className="space-y-3">
              <div className="rounded-2xl border border-amber-500/30 bg-amber-500/10 px-3.5 py-3 text-[11px] leading-relaxed text-amber-100">
                إثبات التثبيت الأول يمنح المختبر نجمتين معاً (التنزيل + الاختبار)، ثم نجمة لكل إثبات يومي مقبول مرة كل 24 ساعة. تُستخدم نجمتا الحجز الأوليتان،
                وبعدها تُخصم نجمة كل إثبات يومي من رصيد هذه البطاقة أولاً ثم رصيدك العام.
                إذا لم يتوفر رصيد كافٍ، يبقى الإثبات بانتظار المراجعة حتى توفر النجوم؛ ولن تُمنح مكافأة بلا خصم فعلي.
              </div>
              <div className="flex flex-wrap items-center gap-2">
                {(
                  [
                    { id: 'pending', label: `بانتظار المراجعة (${pendingIncomingCount})` },
                    { id: 'all', label: `الكل (${incomingProofs.length})` },
                    {
                      id: 'accepted',
                      label: `المقبولة (${incomingProofs.filter((p) => p.status === 'accepted').length})`,
                    },
                    {
                      id: 'rejected',
                      label: `المرفوضة (${incomingProofs.filter((p) => p.status === 'rejected').length})`,
                    },
                  ] as const
                ).map((f) => (
                  <button
                    key={f.id}
                    type="button"
                    onClick={() => setIncomingFilter(f.id)}
                    className={`px-3 py-1.5 rounded-xl text-xs font-bold border transition-colors ${
                      incomingFilter === f.id
                        ? 'bg-indigo-600 text-white border-indigo-500'
                        : 'bg-slate-800/70 text-slate-300 border-slate-700 hover:bg-slate-800'
                    }`}
                  >
                    {f.label}
                  </button>
                ))}
              </div>

              {filteredIncomingProofs.length === 0 ? (
                <div className="py-12 text-center rounded-3xl border border-dashed border-slate-800 text-xs text-slate-400">
                  لا توجد إثباتات واردة ضمن هذا التصنيف حالياً.
                </div>
              ) : (
                filteredIncomingProofs.map((proof) => {
                  const isBusy = reviewBusyId === proof.id;
                  return (
                    <div
                      key={proof.id}
                      className="p-4 rounded-3xl border border-slate-800 bg-slate-950/60 space-y-3"
                    >
                      <div className="flex flex-wrap items-center justify-between gap-2">
                        <div className="flex items-center gap-2.5 min-w-0">
                          <AppImage
                            src={proof.testerAvatar || ''}
                            alt={proof.testerName || 'مختبر'}
                            fallbackType="avatar"
                            enableLightbox={false}
                            containerClassName="w-9 h-9 rounded-xl shrink-0"
                            className="w-full h-full rounded-xl object-cover"
                          />
                          <div className="min-w-0">
                            <p className="text-xs font-black text-white truncate">
                              {proof.testerName || 'مختبر'} •{' '}
                              <span className="text-indigo-300">{proof.appName || 'تطبيقك'}</span>
                            </p>
                            <p className="text-[11px] text-slate-400 flex items-center gap-2 flex-wrap">
                              <span>
                                {proof.proofKind === 'download'
                                  ? 'إثبات التنزيل الأول'
                                  : `إثبات يومي #${proof.dayNumber ?? '-'}`}
                              </span>
                              <span className="font-mono" dir="ltr">
                                {proof.proofUtcDate} UTC
                              </span>
                              <span>(محاولة {proof.attemptNumber})</span>
                            </p>
                          </div>
                        </div>

                        <span
                          className={`px-2.5 py-1 rounded-full text-[11px] font-black border ${
                            proof.status === 'accepted'
                              ? 'bg-emerald-500/15 text-emerald-300 border-emerald-500/35'
                              : proof.status === 'rejected'
                                ? 'bg-rose-500/15 text-rose-300 border-rose-500/35'
                                : 'bg-amber-500/15 text-amber-300 border-amber-500/35'
                          }`}
                        >
                          {proof.status === 'accepted'
                            ? `مقبول (+${proof.rewardStarsPaid}⭐)`
                            : proof.status === 'rejected'
                              ? 'مرفوض'
                              : 'بانتظار مراجعتك'}
                        </span>
                      </div>

                      {proof.testerNote && (
                        <p className="text-xs text-slate-300 bg-slate-900 border border-slate-800 rounded-xl p-2.5">
                          ملاحظة المختبر: {proof.testerNote}
                        </p>
                      )}

                      <PrivateProofScreenshotPreview
                        storagePath={proof.storagePath}
                        alt={`إثبات ${proof.testerName || 'مختبر'}`}
                      />

                      {proof.status === 'rejected' && proof.rejectionReason && (
                        <p className="text-xs text-rose-300 bg-rose-950/50 border border-rose-500/30 rounded-xl p-2.5">
                          سبب الرفض المرسل: {proof.rejectionReason}
                        </p>
                      )}

                      {proof.status === 'pending' && (
                        <div className="space-y-2.5 pt-2 border-t border-slate-800">
                          <input
                            type="text"
                            disabled={isBusy}
                            value={rejectionReasons[proof.id] || ''}
                            onChange={(e) =>
                              setRejectionReasons((prev) => ({
                                ...prev,
                                [proof.id]: e.target.value,
                              }))
                            }
                            placeholder="اكتب سبب الرفض هنا (إجباري عند اختيار الرفض)..."
                            className="w-full px-3 py-2 rounded-xl bg-slate-900 border border-slate-700 text-xs text-white placeholder-slate-500 outline-none focus:border-rose-500"
                          />

                          <div className="flex flex-wrap items-center gap-2">
                            <button
                              type="button"
                              disabled={isBusy}
                              onClick={() => void handleReview(proof, 'accepted')}
                              className="flex-1 py-2.5 px-4 rounded-xl bg-emerald-600 hover:bg-emerald-500 text-white text-xs font-black inline-flex items-center justify-center gap-1.5 transition-colors disabled:opacity-50"
                            >
                              {isBusy ? (
                                <Loader2 className="w-4 h-4 animate-spin" />
                              ) : (
                                <CheckCircle2 className="w-4 h-4" />
                              )}
                              <span>اعتماد الإثبات وتحويل النجوم ⭐</span>
                            </button>

                            <button
                              type="button"
                              disabled={isBusy}
                              onClick={() => void handleReview(proof, 'rejected')}
                              className="py-2.5 px-4 rounded-xl bg-rose-600/20 hover:bg-rose-600 text-rose-300 hover:text-white border border-rose-500/40 text-xs font-black inline-flex items-center justify-center gap-1.5 transition-colors disabled:opacity-50"
                            >
                              <XCircle className="w-4 h-4" />
                              <span>رفض مع إشعار المختبر</span>
                            </button>
                          </div>
                        </div>
                      )}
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
