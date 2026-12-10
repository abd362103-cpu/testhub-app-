import React, { useState, useEffect, useRef } from 'react';
import { useApp } from '../../context/AppContext';
import {
  X,
  Upload,
  Smartphone,
  CheckCircle2,
  Send,
  Loader2,
  AlertTriangle,
  RotateCcw,
  ShieldCheck,
  Star,
} from 'lucide-react';
import { validateAllAppTestingUrls } from '../../utils/appUrlValidator';
import {
  deleteImageFromStorage,
  uploadStrictCardIconImage,
  validateImageFile,
} from '../../services/imageService';
import {
  classifyCreateCardError,
  CREATE_CARD_STAGE_LABELS,
  CreateCardDiagnosticException,
} from '../../services/supabase';
import {
  CreateCardDiagnosticError,
  CreateCardStage,
  PublishIndividualCardResult,
} from '../../types';
import { AppImage } from '../common/AppImage';

const ORDERED_STAGES: Array<{
  id: CreateCardStage;
  label: string;
  progress: number;
}> = [
  { id: 'validation', label: 'التحقق من البيانات', progress: 15 },
  { id: 'image_processing', label: 'تجهيز الصورة', progress: 35 },
  { id: 'image_upload', label: 'رفع الصورة', progress: 55 },
  { id: 'card_publish', label: 'نشر البطاقة', progress: 75 },
  { id: 'wallet_bonus', label: 'منح مكافأة النجوم', progress: 90 },
  { id: 'completed', label: 'اكتمال النشر', progress: 100 },
];

const STAGE_PROGRESS_MAP: Record<CreateCardStage, number> = {
  validation: 15,
  image_processing: 35,
  image_upload: 55,
  card_publish: 75,
  wallet_bonus: 90,
  completed: 100,
};

function getFileSignature(file: File | null): string {
  if (!file) return '';
  return `${file.name}__${file.size}__${file.lastModified}__${file.type}`;
}

export const CreateTestModal: React.FC = () => {
  const {
    isCreateTestModalOpen,
    setIsCreateTestModalOpen,
    setIsWalletModalOpen,
    publishIndividualCard,
    starSettings,
    wallet,
    addToast,
  } = useApp();

  const [iconFile, setIconFile] = useState<File | null>(null);
  const [appIconDataUrl, setAppIconDataUrl] = useState<string>('');
  const [appName, setAppName] = useState('');
  const [groupUrl, setGroupUrl] = useState('');
  const [webOptInUrl, setWebOptInUrl] = useState('');
  const [downloadUrl, setDownloadUrl] = useState('');

  const [submitting, setSubmitting] = useState<boolean>(false);
  const [hasAttemptedSubmit, setHasAttemptedSubmit] = useState<boolean>(false);
  const [currentStage, setCurrentStage] = useState<CreateCardStage>('validation');
  const [uploadProgress, setUploadProgress] = useState<number>(0);
  const [diagnosticError, setDiagnosticError] = useState<CreateCardDiagnosticError | null>(null);

  const [createdResult, setCreatedResult] = useState<PublishIndividualCardResult | null>(null);

  const previewObjectUrlRef = useRef<string | null>(null);
  const draftCardIdRef = useRef<string>('');
  const uploadedIconRef = useRef<{
    fileSignature: string;
    downloadUrl: string;
    storagePath: string;
  } | null>(null);
  const savedCardConfirmedRef = useRef<boolean>(false);
  const uncertainPersistenceRef = useRef<boolean>(false);

  const ensureDraftCardId = (): string => {
    if (!draftCardIdRef.current) {
      draftCardIdRef.current = `card_${Date.now()}_${Math.random().toString(36).substring(2, 7)}`;
    }
    return draftCardIdRef.current;
  };

  const revokePreviewUrl = () => {
    if (previewObjectUrlRef.current) {
      URL.revokeObjectURL(previewObjectUrlRef.current);
      previewObjectUrlRef.current = null;
    }
  };

  useEffect(() => {
    return () => revokePreviewUrl();
  }, []);

  if (!isCreateTestModalOpen) return null;

  const urlValidation = validateAllAppTestingUrls({
    groupUrl,
    webOptInUrl,
    downloadUrl,
  });

  const hasLiveUrlError = Boolean(
    (groupUrl.trim() && !urlValidation.groupResult.valid) ||
      (webOptInUrl.trim() && !urlValidation.webOptInResult.valid) ||
      (downloadUrl.trim() && !urlValidation.downloadResult.valid) ||
      urlValidation.packageMismatchError
  );

  const cleanupAbandonedUploadedIcon = () => {
    const uploaded = uploadedIconRef.current;
    if (!uploaded) return;
    if (savedCardConfirmedRef.current || uncertainPersistenceRef.current) return;
    uploadedIconRef.current = null;
    void deleteImageFromStorage(uploaded.storagePath, 'public-assets').catch(() => {});
  };

  const resetAndCloseModal = () => {
    if (submitting) return;
    cleanupAbandonedUploadedIcon();
    revokePreviewUrl();
    draftCardIdRef.current = '';
    uploadedIconRef.current = null;
    savedCardConfirmedRef.current = false;
    uncertainPersistenceRef.current = false;
    setCreatedResult(null);
    setDiagnosticError(null);
    setIconFile(null);
    setAppIconDataUrl('');
    setAppName('');
    setGroupUrl('');
    setWebOptInUrl('');
    setDownloadUrl('');
    setCurrentStage('validation');
    setUploadProgress(0);
    setSubmitting(false);
    setHasAttemptedSubmit(false);
    setIsCreateTestModalOpen(false);
  };

  const handleIconUpload = (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    e.target.value = '';
    if (!file) return;

    const validation = validateImageFile(file);
    if (!validation.valid) {
      const diag = classifyCreateCardError(
        new Error(validation.error || 'ملف الصورة غير صالح.'),
        { stage: 'image_processing', durationMs: 0 }
      );
      setDiagnosticError(diag);
      addToast('تنبيه الأيقونة', diag.userMessage, 'warning');
      return;
    }

    if (
      uploadedIconRef.current &&
      !savedCardConfirmedRef.current &&
      !uncertainPersistenceRef.current
    ) {
      const oldPath = uploadedIconRef.current.storagePath;
      uploadedIconRef.current = null;
      void deleteImageFromStorage(oldPath, 'public-assets').catch(() => {});
    }

    revokePreviewUrl();
    setDiagnosticError(null);
    setIconFile(file);
    const objectUrl = URL.createObjectURL(file);
    previewObjectUrlRef.current = objectUrl;
    setAppIconDataUrl(objectUrl);
  };

  const updateStage = (stage: CreateCardStage, explicitProgress?: number) => {
    setCurrentStage(stage);
    setUploadProgress((prev) => {
      const target = explicitProgress ?? STAGE_PROGRESS_MAP[stage];
      if (stage !== 'completed' && target >= 100) return 95;
      return Math.max(prev, target);
    });
  };

  const executePublish = async () => {
    if (submitting) return;

    setHasAttemptedSubmit(true);
    const validationStart = Date.now();
    setDiagnosticError(null);
    setSubmitting(true);
    setCurrentStage('validation');
    setUploadProgress(15);

    const failAtValidation = (message: string, reason: string, action: string, code: string) => {
      const diag: CreateCardDiagnosticError = {
        category: 'card_creation_failed',
        stage: 'validation',
        stageLabel: CREATE_CARD_STAGE_LABELS.validation,
        userMessage: message,
        technicalReason: reason,
        recommendedAction: action,
        errorCode: code,
        timestamp: new Date().toISOString(),
        durationMs: Date.now() - validationStart,
      };
      setDiagnosticError(diag);
      setSubmitting(false);
      addToast('بيانات غير مكتملة', message, 'warning');
    };

    if (!appName.trim()) {
      failAtValidation(
        'اسم التطبيق مطلوب قبل نشر البطاقة.',
        'Field appName is empty.',
        'أدخل اسم التطبيق ثم أعد المحاولة.',
        'MISSING_APP_NAME'
      );
      return;
    }

    if (!groupUrl.trim() || !webOptInUrl.trim() || !downloadUrl.trim()) {
      failAtValidation(
        'الروابط الثلاثة (Google Group ورابط Opt-in ورابط المتجر) إجبارية.',
        'One or more mandatory testing URLs are missing.',
        'أكمل إدخال الروابط الثلاثة الصحيحة ثم اضغط إعادة المحاولة.',
        'MISSING_TESTING_URLS'
      );
      return;
    }

    const strictCheck = validateAllAppTestingUrls({
      groupUrl,
      webOptInUrl,
      downloadUrl,
    });

    if (
      !strictCheck.valid ||
      !strictCheck.normalizedGroupUrl ||
      !strictCheck.normalizedWebOptInUrl ||
      !strictCheck.normalizedDownloadUrl
    ) {
      failAtValidation(
        strictCheck.error || 'فشل الفحص الأمني لأحد الروابط الثلاثة.',
        strictCheck.error || 'Strict URL allowlist validation failed.',
        'تأكد من استخدام روابط Google الرسمية بـ https:// ومن تطابق اسم الحزمة بين رابط المختبرين ورابط المتجر.',
        strictCheck.packageMismatchError ? 'PACKAGE_MISMATCH' : 'UNSAFE_TESTING_URL'
      );
      return;
    }

    const activeCardId = ensureDraftCardId();
    let activeStage: CreateCardStage = 'validation';

    try {
      let finalAppIconUrl = '';
      const currentSignature = getFileSignature(iconFile);

      if (iconFile) {
        if (
          uploadedIconRef.current &&
          uploadedIconRef.current.fileSignature === currentSignature &&
          uploadedIconRef.current.downloadUrl.startsWith('https://')
        ) {
          finalAppIconUrl = uploadedIconRef.current.downloadUrl;
          activeStage = 'image_upload';
          updateStage('image_upload', 55);
        } else {
          const uploadRes = await uploadStrictCardIconImage({
            file: iconFile,
            appId: activeCardId,
            onStage: (st) => {
              activeStage = st;
              updateStage(st);
            },
            onProgress: (p) => {
              setUploadProgress((prev) => Math.max(prev, Math.min(60, p)));
            },
          });
          uploadedIconRef.current = {
            fileSignature: currentSignature,
            downloadUrl: uploadRes.downloadUrl,
            storagePath: uploadRes.storagePath,
          };
          finalAppIconUrl = uploadRes.downloadUrl;
        }
      } else if (appIconDataUrl.startsWith('https://') || appIconDataUrl.startsWith('http://')) {
        finalAppIconUrl = appIconDataUrl;
      } else {
        throw new CreateCardDiagnosticException({
          category: 'image_upload_failed',
          stage: 'image_upload',
          stageLabel: CREATE_CARD_STAGE_LABELS.image_upload,
          userMessage: 'يجب اختيار صورة صالحة ورفعها إلى Supabase Storage قبل نشر البطاقة.',
          technicalReason: 'Icon preview URL is not a persisted HTTPS URL and no file handle is attached.',
          recommendedAction: 'أعد اختيار صورة الأيقونة من جهازك ثم اضغط إعادة المحاولة.',
          errorCode: 'NO_PERSISTED_ICON_URL',
          timestamp: new Date().toISOString(),
          durationMs: Date.now() - validationStart,
        });
      }

      activeStage = 'card_publish';
      updateStage('card_publish', 75);

      const result = await publishIndividualCard({
        cardId: activeCardId,
        appIcon: finalAppIconUrl,
        appName: appName.trim(),
        groupUrl: strictCheck.normalizedGroupUrl,
        webOptInUrl: strictCheck.normalizedWebOptInUrl,
        downloadUrl: strictCheck.normalizedDownloadUrl,
        onStageChange: (st) => {
          activeStage = st;
          updateStage(st);
        },
      });

      savedCardConfirmedRef.current = true;
      uncertainPersistenceRef.current = false;
      draftCardIdRef.current = '';
      revokePreviewUrl();
      setIconFile(null);
      setAppIconDataUrl(result.card.appIcon || finalAppIconUrl);
      setCurrentStage('completed');
      setUploadProgress(100);

      await new Promise((r) => setTimeout(r, 250));
      setCreatedResult(result);

      addToast(
        `تم نشر تطبيقك وإضافة +${result.bonusAwarded} نجوم مخصصة له ⭐`,
        `تم تمويل بطاقة (${result.card.appName}) برصيد خاص لا ينتقل إلى تطبيقاتك الأخرى.`,
        'success'
      );
    } catch (err: unknown) {
      const diag =
        err instanceof CreateCardDiagnosticException
          ? err.diagnostic
          : classifyCreateCardError(err, {
              stage: activeStage,
              durationMs: Date.now() - validationStart,
            });

      if (diag.category === 'saved_response_lost' || diag.category === 'network_timeout') {
        uncertainPersistenceRef.current = true;
      }

      setCurrentStage(diag.stage);
      setDiagnosticError(diag);

      console.error('[TestHub CreateCardModal Error]', {
        timestamp: diag.timestamp,
        stage: diag.stage,
        category: diag.category,
        errorCode: diag.errorCode,
        durationMs: diag.durationMs,
      });

      addToast('فشل نشر التطبيق', diag.userMessage, 'error');
    } finally {
      setSubmitting(false);
    }
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    await executePublish();
  };

  const currentStageIndex = ORDERED_STAGES.findIndex((s) => s.id === currentStage);
  const showProgressTracker = submitting || diagnosticError !== null;
  const requiredPerTester =
    starSettings.downloadProofRewardStars +
    starSettings.dailyProofRewardStars * starSettings.testingDurationDays;

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center p-4 bg-slate-950/75 backdrop-blur-sm overflow-y-auto"
      dir="rtl"
    >
      <div className="bg-white dark:bg-slate-900 rounded-3xl max-w-xl w-full p-6 border border-slate-200 dark:border-slate-800 shadow-2xl relative my-8">
        {/* Header */}
        <div className="flex items-center justify-between pb-4 border-b border-slate-100 dark:border-slate-800">
          <div className="flex items-center gap-2.5">
            <div className="p-2.5 rounded-2xl bg-indigo-50 dark:bg-indigo-950 text-indigo-600 dark:text-indigo-400">
              <Smartphone className="w-5 h-5" />
            </div>
            <div>
              <h3 className="text-base font-black text-slate-900 dark:text-white">
                نشر تطبيق جديد للاختبار الفردي
              </h3>
              <p className="text-xs text-slate-500 dark:text-slate-400">
                يُتاح تطبيقك للمختبرين بشكل مستقل وتُمنح مكافأة نشر فورية
              </p>
            </div>
          </div>

          <button
            type="button"
            disabled={submitting}
            onClick={resetAndCloseModal}
            className="p-1.5 rounded-xl text-slate-400 hover:text-slate-600 dark:hover:text-slate-200 hover:bg-slate-100 dark:hover:bg-slate-800 disabled:opacity-40"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        {createdResult ? (
          <div className="py-6 text-center space-y-5">
            <div className="w-24 h-24 rounded-full bg-emerald-100 dark:bg-emerald-950/80 flex items-center justify-center mx-auto border-2 border-emerald-400/60 shadow-lg">
              <CheckCircle2 className="w-16 h-16 text-emerald-500" />
            </div>

            <div className="space-y-2.5">
              <h4 className="text-lg font-black text-slate-900 dark:text-white">
                تم نشر تطبيق ({createdResult.card.appName}) بنجاح!
              </h4>
              <div className="p-4 rounded-2xl bg-amber-500/10 border border-amber-500/35 text-xs text-amber-700 dark:text-amber-200 font-bold leading-relaxed space-y-1">
                <p className="text-sm font-black flex items-center justify-center gap-1.5">
                  <Star className="w-4 h-4 text-amber-400 fill-amber-400" />
                  <span>تمت إضافة +{createdResult.bonusAwarded} نجوم إلى رصيد هذه البطاقة فقط</span>
                </p>
                <p className="tabular-nums">
                  رصيدك المتاح الآن: {createdResult.wallet.availableStars} ⭐ (المحجوز:{' '}
                  {createdResult.wallet.reservedStars} ⭐)
                </p>
              </div>
              <p className="text-xs text-slate-500 dark:text-slate-400 leading-relaxed">
                عند انضمام المختبر تُحجز تكلفة إثباتاته من رصيد البطاقة أولاً، ثم من رصيدك العام إذا نفد رصيد البطاقة.
                لا يمكن استخدام رصيد بطاقة أخرى لتمويل هذا التطبيق. تكسب نجمة عن كل إثبات تقبله.
              </p>
            </div>

            <div className="flex flex-col sm:flex-row items-center gap-2.5">
              <button
                type="button"
                onClick={() => {
                  resetAndCloseModal();
                  setIsWalletModalOpen(true);
                }}
                className="w-full py-3 rounded-2xl text-xs font-bold text-slate-950 bg-amber-400 hover:bg-amber-300 transition-colors shadow-md"
              >
                فتح محفظة النجوم
              </button>
              <button
                type="button"
                onClick={resetAndCloseModal}
                className="w-full py-3 rounded-2xl text-xs font-bold text-white bg-indigo-600 hover:bg-indigo-700 transition-colors"
              >
                العودة للرئيسية ومشاهدة بطاقتي
              </button>
            </div>
          </div>
        ) : (
          <form onSubmit={handleSubmit} className="py-4 space-y-4 text-xs">
            {/* Star Economy Publish Notice */}
            <div className="p-3.5 rounded-2xl bg-amber-500/10 border border-amber-500/30 text-amber-800 dark:text-amber-200 space-y-1">
              <div className="flex items-center justify-between gap-2 font-black">
                <span className="inline-flex items-center gap-1.5">
                  <Star className="w-4 h-4 text-amber-400 fill-amber-400 shrink-0" />
                  <span>رصيد تمويل البطاقة عند النشر: +{starSettings.publishRewardStars} ⭐</span>
                </span>
                <span className="tabular-nums text-[11px]">
                  رصيدك المتاح: {wallet?.availableStars ?? 0} ⭐
                </span>
              </div>
              <p className="text-[11px] leading-relaxed opacity-90">
                يحصل هذا التطبيق على رصيد خاص به لا ينتقل إلى بطاقاتك الأخرى. تُستهلك نجوم البطاقة أولاً،
                ثم يُستخدم رصيدك العام عند نفادها. تكلفة المختبر الواحد {requiredPerTester} ⭐
                ({starSettings.downloadProofRewardStars}⭐ لإثبات التثبيت + {starSettings.dailyProofRewardStars}⭐ لكل يوم).
              </p>
            </div>

            {/* Field 1: Upload App Icon */}
            <div>
              <label className="block font-bold text-slate-800 dark:text-slate-200 mb-1.5">
                1. رفع صورة/أيقونة التطبيق من الجهاز <span className="text-rose-500">*</span>
              </label>
              <div className="flex items-center gap-4">
                {appIconDataUrl ? (
                  <AppImage
                    src={appIconDataUrl}
                    alt="App Icon Preview"
                    fallbackType="app"
                    enableLightbox={false}
                    containerClassName="w-16 h-16 rounded-2xl shrink-0 bg-slate-950 border border-slate-700 p-1"
                    className="w-full h-full rounded-xl object-contain"
                  />
                ) : (
                  <div className="w-16 h-16 rounded-2xl shrink-0 bg-slate-950/70 border border-dashed border-slate-700 flex items-center justify-center text-slate-500">
                    <Smartphone className="w-7 h-7" />
                  </div>
                )}
                <label className="flex-1 px-4 py-3 rounded-2xl bg-slate-50 dark:bg-slate-800 border border-dashed border-indigo-300 dark:border-indigo-800 hover:bg-indigo-50/50 dark:hover:bg-indigo-950/30 transition-colors cursor-pointer flex items-center justify-center gap-2 text-indigo-600 dark:text-indigo-400 font-bold">
                  <Upload className="w-4 h-4" />
                  <span>{iconFile ? 'تغيير أيقونة التطبيق' : 'اختر صورة التطبيق من جهازك'}</span>
                  <input
                    type="file"
                    accept="image/jpeg,image/png,image/webp"
                    onChange={handleIconUpload}
                    className="hidden"
                    disabled={submitting}
                  />
                </label>
              </div>
            </div>

            {/* Field 2: App Name */}
            <div>
              <label className="block font-bold text-slate-800 dark:text-slate-200 mb-1">
                2. اسم التطبيق <span className="text-rose-500">*</span>
              </label>
              <input
                type="text"
                required
                disabled={submitting}
                value={appName}
                onChange={(e) => setAppName(e.target.value)}
                placeholder="اكتب اسم تطبيقك التجاري أو التعريفي..."
                className="w-full px-3.5 py-2.5 rounded-2xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 text-xs text-slate-900 dark:text-white placeholder-slate-400 dark:placeholder-slate-500 outline-none focus:ring-2 focus:ring-indigo-500/20"
              />
            </div>

            {/* Field 3: The 3 Mandatory Links */}
            <div className="space-y-3 pt-1 border-t border-slate-100 dark:border-slate-800">
              <span className="block font-bold text-slate-900 dark:text-white">
                3. إدخال الروابط الثلاثة الإجبارية للاختبار:
              </span>

              {/* Link 1: Google Group */}
              <div>
                <label className="block text-[11px] font-bold text-slate-700 dark:text-slate-300 mb-1">
                  1️⃣ رابط جروب الاختبار (Google Group) <span className="text-rose-500">*</span>
                </label>
                <input
                  type="url"
                  required
                  disabled={submitting}
                  value={groupUrl}
                  onChange={(e) => setGroupUrl(e.target.value)}
                  placeholder="https://groups.google.com/g/your-app-testers"
                  className={`w-full px-3.5 py-2.5 rounded-2xl bg-slate-50 dark:bg-slate-800 border text-xs text-slate-900 dark:text-white placeholder-slate-400 dark:placeholder-slate-500 outline-none focus:ring-2 ${
                    (groupUrl.trim() || hasAttemptedSubmit) && !urlValidation.groupResult.valid
                      ? 'border-rose-500/70 focus:ring-rose-500/20'
                      : groupUrl.trim() && urlValidation.groupResult.valid
                        ? 'border-emerald-500/60 focus:ring-emerald-500/20'
                        : 'border-slate-200 dark:border-slate-700 focus:ring-indigo-500/20'
                  }`}
                />
                {(groupUrl.trim() || hasAttemptedSubmit) &&
                  (urlValidation.groupResult.valid ? (
                    <div className="mt-1.5 px-2.5 py-1.5 rounded-xl bg-emerald-500/10 border border-emerald-500/30 text-emerald-700 dark:text-emerald-300 text-[11px] font-bold flex items-center gap-1.5">
                      <ShieldCheck className="w-3.5 h-3.5 shrink-0" />
                      <span>رابط رسمي وآمن</span>
                    </div>
                  ) : (
                    <div className="mt-1.5 px-2.5 py-1.5 rounded-xl bg-rose-500/10 border border-rose-500/35 text-rose-700 dark:text-rose-300 text-[11px] font-bold flex items-start gap-1.5">
                      <AlertTriangle className="w-3.5 h-3.5 shrink-0 mt-0.5" />
                      <span>{urlValidation.groupResult.error}</span>
                    </div>
                  ))}
              </div>

              {/* Link 2: Opt-in Web */}
              <div>
                <label className="block text-[11px] font-bold text-slate-700 dark:text-slate-300 mb-1">
                  2️⃣ رابط التسجيل كمختبر على الويب (Opt-in){' '}
                  <span className="text-rose-500">*</span>
                </label>
                <input
                  type="url"
                  required
                  disabled={submitting}
                  value={webOptInUrl}
                  onChange={(e) => setWebOptInUrl(e.target.value)}
                  placeholder="https://play.google.com/apps/testing/com.your.package"
                  className={`w-full px-3.5 py-2.5 rounded-2xl bg-slate-50 dark:bg-slate-800 border text-xs text-slate-900 dark:text-white placeholder-slate-400 dark:placeholder-slate-500 outline-none focus:ring-2 ${
                    (webOptInUrl.trim() || hasAttemptedSubmit) &&
                    (!urlValidation.webOptInResult.valid ||
                      Boolean(urlValidation.packageMismatchError))
                      ? 'border-rose-500/70 focus:ring-rose-500/20'
                      : webOptInUrl.trim() && urlValidation.webOptInResult.valid
                        ? 'border-emerald-500/60 focus:ring-emerald-500/20'
                        : 'border-slate-200 dark:border-slate-700 focus:ring-indigo-500/20'
                  }`}
                />
                {(webOptInUrl.trim() || hasAttemptedSubmit) &&
                  (!urlValidation.webOptInResult.valid ? (
                    <div className="mt-1.5 px-2.5 py-1.5 rounded-xl bg-rose-500/10 border border-rose-500/35 text-rose-700 dark:text-rose-300 text-[11px] font-bold flex items-start gap-1.5">
                      <AlertTriangle className="w-3.5 h-3.5 shrink-0 mt-0.5" />
                      <span>{urlValidation.webOptInResult.error}</span>
                    </div>
                  ) : urlValidation.packageMismatchError ? (
                    <div className="mt-1.5 px-2.5 py-1.5 rounded-xl bg-rose-500/10 border border-rose-500/35 text-rose-700 dark:text-rose-300 text-[11px] font-bold flex items-start gap-1.5">
                      <AlertTriangle className="w-3.5 h-3.5 shrink-0 mt-0.5" />
                      <span>{urlValidation.packageMismatchError}</span>
                    </div>
                  ) : (
                    <div className="mt-1.5 px-2.5 py-1.5 rounded-xl bg-emerald-500/10 border border-emerald-500/30 text-emerald-700 dark:text-emerald-300 text-[11px] font-bold flex items-center justify-between gap-2 flex-wrap">
                      <span className="inline-flex items-center gap-1.5">
                        <ShieldCheck className="w-3.5 h-3.5 shrink-0" />
                        <span>رابط رسمي وآمن</span>
                      </span>
                      {urlValidation.webOptInResult.packageName && (
                        <span
                          className="font-mono text-[10px] px-2 py-0.5 rounded-lg bg-emerald-500/15 border border-emerald-500/30"
                          dir="ltr"
                        >
                          {urlValidation.webOptInResult.packageName}
                        </span>
                      )}
                    </div>
                  ))}
              </div>

              {/* Link 3: Download App */}
              <div>
                <label className="block text-[11px] font-bold text-slate-700 dark:text-slate-300 mb-1">
                  3️⃣ رابط تحميل التطبيق (متجر Google Play){' '}
                  <span className="text-rose-500">*</span>
                </label>
                <input
                  type="url"
                  required
                  disabled={submitting}
                  value={downloadUrl}
                  onChange={(e) => setDownloadUrl(e.target.value)}
                  placeholder="https://play.google.com/store/apps/details?id=com.your.package"
                  className={`w-full px-3.5 py-2.5 rounded-2xl bg-slate-50 dark:bg-slate-800 border text-xs text-slate-900 dark:text-white placeholder-slate-400 dark:placeholder-slate-500 outline-none focus:ring-2 ${
                    (downloadUrl.trim() || hasAttemptedSubmit) &&
                    (!urlValidation.downloadResult.valid ||
                      Boolean(urlValidation.packageMismatchError))
                      ? 'border-rose-500/70 focus:ring-rose-500/20'
                      : downloadUrl.trim() && urlValidation.downloadResult.valid
                        ? 'border-emerald-500/60 focus:ring-emerald-500/20'
                        : 'border-slate-200 dark:border-slate-700 focus:ring-indigo-500/20'
                  }`}
                />
                {(downloadUrl.trim() || hasAttemptedSubmit) &&
                  (!urlValidation.downloadResult.valid ? (
                    <div className="mt-1.5 px-2.5 py-1.5 rounded-xl bg-rose-500/10 border border-rose-500/35 text-rose-700 dark:text-rose-300 text-[11px] font-bold flex items-start gap-1.5">
                      <AlertTriangle className="w-3.5 h-3.5 shrink-0 mt-0.5" />
                      <span>{urlValidation.downloadResult.error}</span>
                    </div>
                  ) : urlValidation.packageMismatchError ? (
                    <div className="mt-1.5 px-2.5 py-1.5 rounded-xl bg-rose-500/10 border border-rose-500/35 text-rose-700 dark:text-rose-300 text-[11px] font-bold flex items-start gap-1.5">
                      <AlertTriangle className="w-3.5 h-3.5 shrink-0 mt-0.5" />
                      <span>{urlValidation.packageMismatchError}</span>
                    </div>
                  ) : (
                    <div className="mt-1.5 px-2.5 py-1.5 rounded-xl bg-emerald-500/10 border border-emerald-500/30 text-emerald-700 dark:text-emerald-300 text-[11px] font-bold flex items-center justify-between gap-2 flex-wrap">
                      <span className="inline-flex items-center gap-1.5">
                        <ShieldCheck className="w-3.5 h-3.5 shrink-0" />
                        <span>رابط رسمي وآمن</span>
                      </span>
                      {urlValidation.downloadResult.packageName && (
                        <span
                          className="font-mono text-[10px] px-2 py-0.5 rounded-lg bg-emerald-500/15 border border-emerald-500/30"
                          dir="ltr"
                        >
                          {urlValidation.downloadResult.packageName}
                        </span>
                      )}
                    </div>
                  ))}
              </div>
            </div>

            {/* 6-Stage Progress Tracker & Diagnostic Error Card */}
            <div className="pt-2 space-y-3">
              {showProgressTracker && (
                <div
                  className={`space-y-2.5 p-3.5 rounded-2xl border ${
                    diagnosticError
                      ? 'bg-rose-950/20 border-rose-500/40'
                      : 'bg-indigo-50/70 dark:bg-slate-800/80 border-indigo-200 dark:border-slate-700'
                  }`}
                >
                  <div className="flex items-center justify-between text-[11px] font-bold">
                    <span
                      className={
                        diagnosticError
                          ? 'text-rose-600 dark:text-rose-300'
                          : 'text-indigo-700 dark:text-indigo-300'
                      }
                    >
                      {diagnosticError
                        ? `توقف النشر عند مرحلة: ${diagnosticError.stageLabel}`
                        : `المرحلة الحالية: ${CREATE_CARD_STAGE_LABELS[currentStage]}`}
                    </span>
                    <span className="font-mono font-black text-slate-700 dark:text-slate-200">
                      {uploadProgress}%
                    </span>
                  </div>

                  <div className="w-full h-2.5 rounded-full bg-slate-200 dark:bg-slate-700 overflow-hidden">
                    <div
                      className={`h-full rounded-full transition-all duration-300 ${
                        diagnosticError
                          ? 'bg-rose-500'
                          : 'bg-gradient-to-l from-emerald-500 to-indigo-600'
                      }`}
                      style={{ width: `${uploadProgress}%` }}
                    />
                  </div>

                  <div className="grid grid-cols-2 sm:grid-cols-3 gap-1.5 pt-0.5">
                    {ORDERED_STAGES.map((st, idx) => {
                      const isFailedStage = diagnosticError?.stage === st.id;
                      const isDone =
                        !isFailedStage &&
                        (currentStage === 'completed' ||
                          (currentStageIndex > idx && !diagnosticError) ||
                          (diagnosticError && currentStageIndex > idx));
                      const isActive = !diagnosticError && submitting && currentStage === st.id;

                      return (
                        <div
                          key={st.id}
                          className={`px-2 py-1.5 rounded-xl border text-[10px] font-bold flex items-center gap-1.5 ${
                            isFailedStage
                              ? 'bg-rose-500/15 border-rose-500/40 text-rose-700 dark:text-rose-300'
                              : isDone
                                ? 'bg-emerald-500/15 border-emerald-500/35 text-emerald-700 dark:text-emerald-300'
                                : isActive
                                  ? 'bg-indigo-500/15 border-indigo-500/40 text-indigo-700 dark:text-indigo-300'
                                  : 'bg-slate-100/80 dark:bg-slate-900/60 border-slate-200 dark:border-slate-700/70 text-slate-400'
                          }`}
                        >
                          {isFailedStage ? (
                            <AlertTriangle className="w-3 h-3 shrink-0" />
                          ) : isDone ? (
                            <CheckCircle2 className="w-3 h-3 shrink-0" />
                          ) : isActive ? (
                            <Loader2 className="w-3 h-3 shrink-0 animate-spin" />
                          ) : (
                            <span className="w-2 h-2 rounded-full bg-current opacity-40 shrink-0" />
                          )}
                          <span className="truncate">{st.label}</span>
                        </div>
                      );
                    })}
                  </div>
                </div>
              )}

              {diagnosticError && (
                <div className="p-4 rounded-2xl bg-rose-950/35 border border-rose-500/40 text-right space-y-2.5">
                  <div className="flex items-start gap-2.5">
                    <AlertTriangle className="w-5 h-5 text-rose-400 shrink-0 mt-0.5" />
                    <div className="min-w-0 flex-1 space-y-1">
                      <p className="text-xs font-black text-rose-200 leading-relaxed">
                        {diagnosticError.userMessage}
                      </p>
                      <div className="flex flex-wrap items-center gap-2 text-[10px] text-rose-300/90 font-bold">
                        <span>مرحلة الفشل: {diagnosticError.stageLabel}</span>
                        {diagnosticError.errorCode && (
                          <span className="px-2 py-0.5 rounded-lg bg-rose-900/60 border border-rose-500/30 font-mono">
                            {diagnosticError.errorCode}
                          </span>
                        )}
                      </div>
                    </div>
                  </div>

                  <div className="p-2.5 rounded-xl bg-slate-950/70 border border-slate-800 space-y-1 text-[11px]">
                    <p className="text-slate-300 font-bold">
                      <span className="text-slate-400">السبب التقني: </span>
                      <span className="font-mono break-all" dir="ltr">
                        {diagnosticError.technicalReason}
                      </span>
                    </p>
                    <p className="text-amber-300 font-bold">
                      <span className="text-amber-400">الإجراء الموصى به: </span>
                      {diagnosticError.recommendedAction}
                    </p>
                  </div>

                  <div className="flex items-center gap-2 pt-0.5">
                    <button
                      type="button"
                      disabled={submitting}
                      onClick={() => void executePublish()}
                      className="flex-1 py-2.5 px-3 rounded-xl bg-rose-600 hover:bg-rose-500 text-white font-black text-xs flex items-center justify-center gap-1.5 transition disabled:opacity-50"
                    >
                      <RotateCcw className="w-3.5 h-3.5" />
                      <span>إعادة المحاولة الآمنة</span>
                    </button>
                    <button
                      type="button"
                      onClick={() => setDiagnosticError(null)}
                      className="px-3 py-2.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-300 font-bold text-xs transition"
                    >
                      إخفاء
                    </button>
                  </div>
                </div>
              )}

              <button
                type="submit"
                disabled={submitting || hasLiveUrlError}
                className="w-full py-3.5 rounded-2xl text-xs font-bold text-white bg-indigo-600 hover:bg-indigo-700 transition-colors shadow-md flex items-center justify-center gap-2 disabled:opacity-50 disabled:cursor-not-allowed"
              >
                {submitting ? (
                  <>
                    <Loader2 className="w-4 h-4 animate-spin" />
                    <span>{CREATE_CARD_STAGE_LABELS[currentStage]}...</span>
                  </>
                ) : (
                  <>
                    <Send className="w-4 h-4" />
                    <span>نشر التطبيق وإضافة +{starSettings.publishRewardStars} ⭐ مخصصة</span>
                  </>
                )}
              </button>
            </div>
          </form>
        )}
      </div>
    </div>
  );
};