import {
  supabase,
  isSupabaseConfigured,
  formatSupabaseError,
  refreshFirebaseIdTokenForSupabase,
  sanitizeDiagnosticText,
  classifyCreateCardError,
  CreateCardDiagnosticException,
} from './supabase';
import { auth } from './firebase';
import { AppImagePathType } from '../types';

export function safeDecodeUriComponent(value: string): string {
  try {
    return decodeURIComponent(value);
  } catch {
    return value;
  }
}

export function isUsableAppIconUrl(rawUrl?: string | null): boolean {
  if (!rawUrl || typeof rawUrl !== 'string') return false;
  const trimmed = rawUrl.trim();
  if (!trimmed) return false;
  const lower = trimmed.toLowerCase();
  if (
    lower === 'null' ||
    lower === 'undefined' ||
    lower === 'nan' ||
    lower === 'none' ||
    lower === '[object object]' ||
    lower.startsWith('blob:')
  ) {
    return false;
  }
  if (lower.startsWith('https://') || lower.startsWith('http://')) {
    return trimmed.length >= 12;
  }
  if (lower.startsWith('data:image/')) {
    return trimmed.length >= 24;
  }
  return trimmed.includes('/') && trimmed.length >= 8;
}

interface ErrorLikeRecord {
  message?: unknown;
  error_description?: unknown;
  error?: unknown;
  code?: unknown;
  statusCode?: unknown;
  status?: unknown;
}

function asErrorLike(err: unknown): ErrorLikeRecord {
  if (typeof err === 'object' && err !== null) {
    return err as ErrorLikeRecord;
  }
  return {};
}

export type StorageBucketName = 'public-assets' | 'proofs' | 'chat-uploads' | 'group-proofs';

export interface UploadImageResult {
  downloadUrl: string;
  storagePath: string;
  bucket: string;
}

export interface StrictGroupImageUploadResult {
  storagePath: string;
  bucketPath: string;
  bucket: 'group-proofs' | 'chat-uploads';
  fileHash: string;
  byteSize: number;
  contentType: string;
}

export const MAX_IMAGE_SIZE_BYTES = 5 * 1024 * 1024; // 5MB
export const ALLOWED_IMAGE_TYPES = ['image/png', 'image/jpeg', 'image/jpg', 'image/webp'];
const SIGNED_URL_EXPIRY_SECONDS = 3600; // 60 minutes
const SIGNED_URL_CACHE_TTL_MS = 45 * 60 * 1000; // 45 minutes
const COMPRESSION_RACE_TIMEOUT_MS = 15000;

export type StorageSignedFailureCategory =
  | 'token'
  | 'permission'
  | 'not_found'
  | 'network'
  | 'not_configured'
  | 'unknown';

export interface ResolveStorageImageDetailedResult {
  url: string;
  bucket: StorageBucketName | null;
  pathType: AppImagePathType;
  requiresSigning: boolean;
  signedSuccess: boolean;
  errorCode?: string;
  failureCategory?: StorageSignedFailureCategory;
  failureReason?: string;
  retriedWithTokenRefresh?: boolean;
}

export interface ResolveStorageImageDeps {
  isConfigured?: boolean;
  getCurrentUid?: () => string | null;
  refreshToken?: () => Promise<string>;
  createSignedUrl?: (
    bucket: StorageBucketName,
    path: string,
    expiresIn: number
  ) => Promise<{ data?: { signedUrl?: string | null } | null; error?: unknown }>;
  getPublicUrl?: (
    bucket: StorageBucketName,
    path: string
  ) => { data?: { publicUrl?: string | null } | null };
}

interface CachedSignedUrl {
  url: string;
  expiresAt: number;
}

const signedUrlCache = new Map<string, CachedSignedUrl>();
const inFlightSignedUrlRequests = new Map<string, Promise<ResolveStorageImageDetailedResult>>();
let lastSignedCacheUid: string | null = null;

function getSafeAuthUid(overrideGetter?: () => string | null): string {
  try {
    const uid = overrideGetter ? overrideGetter() : auth?.currentUser?.uid;
    return typeof uid === 'string' && uid.trim() ? uid.trim() : 'anon';
  } catch {
    return 'anon';
  }
}

function syncSignedUrlCacheSession(uid: string): void {
  if (lastSignedCacheUid !== null && lastSignedCacheUid !== uid) {
    signedUrlCache.clear();
    inFlightSignedUrlRequests.clear();
  }
  lastSignedCacheUid = uid;
}

export function clearSignedUrlCache(): void {
  signedUrlCache.clear();
  inFlightSignedUrlRequests.clear();
  lastSignedCacheUid = null;
}

export function invalidateSignedUrlCache(
  pathOrUrl?: string | null,
  defaultBucket: StorageBucketName = 'public-assets',
  uidOverride?: string
): void {
  if (!pathOrUrl) return;
  const parsed = parseBucketAndPath(pathOrUrl.trim(), defaultBucket);
  if (!parsed || !parsed.path) return;
  const uid = uidOverride?.trim() || getSafeAuthUid();
  signedUrlCache.delete(`${uid}::${parsed.bucket}/${parsed.path}`);
  signedUrlCache.delete(`${parsed.bucket}/${parsed.path}`);
}

export function isStorageRelativePath(value?: string | null): boolean {
  if (!value) return false;
  const trimmed = value.trim();
  if (!trimmed || trimmed.startsWith('http://') || trimmed.startsWith('https://')) return false;
  if (trimmed.startsWith('data:') || trimmed.startsWith('blob:')) return false;
  return (
    /^(public-assets|proofs|chat-uploads|group-proofs)\/[^/\s]+\/.+/.test(trimmed) ||
    /^[A-Za-z0-9_-]{6,}\/[^/\s]+/.test(trimmed)
  );
}

export function isValidPersistedImageUrl(url?: string | null): boolean {
  if (!url) return false;
  const trimmed = url.trim();
  if (!trimmed) return false;
  if (trimmed.startsWith('blob:') || trimmed.startsWith('data:')) return false;
  return (
    trimmed.startsWith('https://') ||
    trimmed.startsWith('http://') ||
    isStorageRelativePath(trimmed)
  );
}

export function assertSafePersistedImageUrl(url: string | undefined | null, label = 'الصورة'): string | undefined {
  if (!url || !url.trim()) return undefined;
  const trimmed = url.trim();
  if (trimmed.startsWith('blob:')) {
    throw new Error(`لا يمكن حفظ رابط مؤقت (blob) لـ ${label}. يرجى إعادة رفع الصورة.`);
  }
  if (trimmed.startsWith('data:')) {
    throw new Error(`لا يمكن حفظ صور Base64 في قاعدة البيانات لـ ${label}. يجب الرفع عبر Supabase Storage.`);
  }
  return trimmed;
}

export function validateImageFile(file: File): { valid: boolean; error?: string } {
  if (!file) {
    return { valid: false, error: 'لم يتم تحديد أي ملف.' };
  }
  if (file.size === 0) {
    return { valid: false, error: 'الملف المحدد فارغ.' };
  }
  if (file.size > MAX_IMAGE_SIZE_BYTES) {
    return { valid: false, error: 'حجم الصورة كبير جداً (الحد الأقصى 5 ميجابايت).' };
  }
  const typeClean = (file.type || '').toLowerCase();
  const extClean = file.name.includes('.') ? file.name.split('.').pop()?.toLowerCase() || '' : '';
  const hasAllowedExt = ['png', 'jpg', 'jpeg', 'webp'].includes(extClean);

  if (typeClean) {
    if (!ALLOWED_IMAGE_TYPES.includes(typeClean)) {
      return {
        valid: false,
        error: 'صيغة الملف غير مدعومة. يرجى اختيار صورة بصيغة (PNG أو JPEG أو WebP).',
      };
    }
  } else if (!hasAllowedExt) {
    return {
      valid: false,
      error: 'صيغة الملف غير مدعومة. يرجى اختيار صورة بصيغة (PNG أو JPEG أو WebP).',
    };
  }
  return { valid: true };
}

function getExtensionAndContentType(blob: Blob): { ext: string; contentType: string } {
  const mime = (blob.type || '').toLowerCase();
  if (mime === 'image/webp') return { ext: 'webp', contentType: 'image/webp' };
  if (mime === 'image/png') return { ext: 'png', contentType: 'image/png' };
  if (mime === 'image/jpeg' || mime === 'image/jpg') return { ext: 'jpg', contentType: 'image/jpeg' };

  if (blob instanceof File && blob.name.includes('.')) {
    const rawExt = blob.name.split('.').pop()?.toLowerCase() || '';
    if (rawExt === 'png') return { ext: 'png', contentType: 'image/png' };
    if (rawExt === 'webp') return { ext: 'webp', contentType: 'image/webp' };
    if (rawExt === 'jpg' || rawExt === 'jpeg') return { ext: 'jpg', contentType: 'image/jpeg' };
  }

  return {
    ext: 'jpg',
    contentType: 'image/jpeg',
  };
}

export async function compressImageToWebp(
  file: File | Blob,
  maxDimension = 1200,
  quality = 0.7
): Promise<Blob> {
  return new Promise((resolve, reject) => {
    let finished = false;
    const img = new Image();
    const url = URL.createObjectURL(file);

    const cleanup = () => {
      finished = true;
      clearTimeout(timeoutId);
      URL.revokeObjectURL(url);
    };

    const timeoutId = setTimeout(() => {
      if (!finished) {
        cleanup();
        if (file.size <= MAX_IMAGE_SIZE_BYTES) {
          resolve(file);
        } else {
          reject(new Error('انتهت مهلة ضغط الصورة. يرجى اختيار صورة أصغر أو المحاولة مجدداً.'));
        }
      }
    }, 10000);

    img.onload = () => {
      if (finished) return;
      try {
        let width = img.naturalWidth || img.width;
        let height = img.naturalHeight || img.height;

        if (!width || !height) {
          cleanup();
          reject(new Error('الصورة المحددة غير صالحة أو تالفة.'));
          return;
        }

        if (width > maxDimension || height > maxDimension) {
          if (width > height) {
            height = Math.round((height * maxDimension) / width);
            width = maxDimension;
          } else {
            width = Math.round((width * maxDimension) / height);
            height = maxDimension;
          }
        }

        const canvas = document.createElement('canvas');
        canvas.width = width;
        canvas.height = height;
        const ctx = canvas.getContext('2d');

        if (!ctx) {
          cleanup();
          reject(new Error('تعذر تهيئة معالج الصور في المتصفح.'));
          return;
        }

        ctx.clearRect(0, 0, width, height);
        ctx.imageSmoothingEnabled = true;
        ctx.imageSmoothingQuality = 'high';
        ctx.drawImage(img, 0, 0, width, height);

        canvas.toBlob(
          (blob) => {
            if (finished) return;
            cleanup();
            if (blob && blob.size > 0) {
              if (blob.size > MAX_IMAGE_SIZE_BYTES) {
                reject(new Error('حجم الصورة بعد الضغط لا يزال يتجاوز 5 ميجابايت.'));
                return;
              }
              resolve(blob);
            } else {
              reject(new Error('فشل تحويل الصورة إلى صيغة WebP المضغوطة.'));
            }
          },
          'image/webp',
          quality
        );
      } catch (err: unknown) {
        cleanup();
        reject(new Error(err instanceof Error && err.message ? err.message : 'حدث خطأ أثناء معالجة الصورة.'));
      }
    };

    img.onerror = () => {
      if (finished) return;
      cleanup();
      reject(new Error('تعذر قراءة ملف الصورة. تأكد من أن الملف صورة صالحة.'));
    };

    img.src = url;
  });
}

async function tryUploadWithTimeout(
  bucket: StorageBucketName,
  filePath: string,
  blob: Blob,
  contentType: string,
  timeoutMs = 15000
): Promise<{ downloadUrl: string | null; error?: unknown }> {
  let timeoutId: ReturnType<typeof setTimeout> | undefined;

  const uploadPromise = (async () => {
    const { data, error } = await supabase.storage.from(bucket).upload(filePath, blob, {
      contentType,
      cacheControl: '3600',
      upsert: false,
    });
    if (error || !data?.path) {
      return {
        downloadUrl: null,
        error: error || new Error('لم يُرجع خادم Supabase Storage تأكيداً لمسار الملف المرفوع.'),
      };
    }

    if (bucket === 'public-assets') {
      const { data: publicData } = supabase.storage.from('public-assets').getPublicUrl(data.path);
      if (!publicData?.publicUrl) {
        return { downloadUrl: null, error: new Error('تعذر الحصول على الرابط العام للصورة المرفوعة.') };
      }
      return { downloadUrl: publicData.publicUrl };
    }

    // Private buckets (proofs / chat-uploads / group-proofs) store relative bucket paths; signed URLs are generated at display time
    return { downloadUrl: `${bucket}/${data.path}` };
  })();

  const timeoutPromise = new Promise<{ downloadUrl: null; error: Error }>((resolve) => {
    timeoutId = setTimeout(() => {
      resolve({ downloadUrl: null, error: new Error('انتهت مهلة رفع الصورة إلى السحابة.') });
    }, timeoutMs);
  });

  try {
    return await Promise.race([uploadPromise, timeoutPromise]);
  } finally {
    if (timeoutId) clearTimeout(timeoutId);
  }
}

export async function compressAndUploadImage(
  file: File | Blob | string,
  _userId?: string,
  onProgress?: (percent: number) => void,
  folder: 'proofs' | 'public_assets' | 'uploads' = 'proofs'
): Promise<UploadImageResult> {
  if (!file) {
    throw new Error('لا توجد صورة للرفع.');
  }

  const primaryBucket: StorageBucketName =
    folder === 'public_assets' ? 'public-assets' : folder === 'uploads' ? 'chat-uploads' : 'proofs';

  // Already a valid remote HTTPS/HTTP URL or persisted Storage path
  if (
    typeof file === 'string' &&
    (file.startsWith('http://') ||
      file.startsWith('https://') ||
      isStorageRelativePath(file))
  ) {
    if (onProgress) onProgress(100);
    return {
      downloadUrl: file,
      storagePath: isStorageRelativePath(file) ? file : '',
      bucket: primaryBucket,
    };
  }

  const currentFbUser = auth?.currentUser;
  if (!currentFbUser) {
    throw new Error('يجب تسجيل الدخول بحساب موثق لرفع الصور.');
  }
  const effectiveUid = currentFbUser.uid;

  const maxDimension = 1200;
  const quality = 0.7;

  if (onProgress) onProgress(20);

  let rawBlob: Blob;
  if (typeof file === 'string') {
    const res = await fetch(file);
    if (!res.ok) {
      throw new Error('تعذر قراءة الصورة المؤقتة للرفع.');
    }
    rawBlob = await res.blob();
    if (rawBlob.size > MAX_IMAGE_SIZE_BYTES) {
      throw new Error('حجم الصورة كبير جداً (الحد الأقصى 5 ميجابايت).');
    }
  } else if (file instanceof File) {
    const check = validateImageFile(file);
    if (!check.valid) {
      throw new Error(check.error || 'ملف الصورة غير صالح.');
    }
    rawBlob = file;
  } else if (file instanceof Blob) {
    if (file.size > MAX_IMAGE_SIZE_BYTES) {
      throw new Error('حجم الصورة كبير جداً (الحد الأقصى 5 ميجابايت).');
    }
    rawBlob = file;
  } else {
    throw new Error('نوع بيانات الصورة غير مدعوم.');
  }

  let uploadBlob: Blob = rawBlob;
  let compressionTimeoutId: ReturnType<typeof setTimeout> | undefined;
  try {
    const compressionRace = Promise.race<Blob>([
      compressImageToWebp(rawBlob, maxDimension, quality),
      new Promise<Blob>((_, reject) => {
        compressionTimeoutId = setTimeout(() => {
          reject(new Error('compression_timeout'));
        }, COMPRESSION_RACE_TIMEOUT_MS);
      }),
    ]);
    uploadBlob = await compressionRace;
  } catch (compErr) {
    if (rawBlob.size > 0 && rawBlob.size <= MAX_IMAGE_SIZE_BYTES) {
      console.warn('WebP compression skipped/timed out, falling back to raw image upload:', compErr);
      uploadBlob = rawBlob;
    } else {
      throw compErr instanceof Error
        ? compErr
        : new Error('تعذر ضغط الصورة قبل الرفع. يرجى اختيار صورة أصغر (أقل من 5 ميجابايت).');
    }
  } finally {
    if (compressionTimeoutId) clearTimeout(compressionTimeoutId);
  }

  const isOnline = typeof navigator === 'undefined' || navigator.onLine !== false;
  if (!isOnline) {
    throw new Error('انقطع الاتصال بالإنترنت. يرجى التحقق من الشبكة والمحاولة مجدداً لرفع الصورة.');
  }
  if (!isSupabaseConfigured) {
    throw new Error('إعدادات Supabase Storage غير مهيأة في التطبيق.');
  }

  await refreshFirebaseIdTokenForSupabase();
  return await uploadBlobToSupabase(uploadBlob, effectiveUid, folder, onProgress);
}

async function uploadBlobToSupabase(
  blob: Blob,
  userId: string,
  folder: 'proofs' | 'public_assets' | 'uploads',
  onProgress?: (percent: number) => void
): Promise<UploadImageResult> {
  const primaryBucket: StorageBucketName =
    folder === 'public_assets' ? 'public-assets' : folder === 'uploads' ? 'chat-uploads' : 'proofs';
  const safeUid = userId.trim().replace(/[^A-Za-z0-9_-]/g, '_');
  const { ext, contentType } = getExtensionAndContentType(blob);
  const timeStamp = Date.now();
  const randomStr = Math.random().toString(36).substring(2, 10);
  const filePath = `${safeUid}/${timeStamp}_${randomStr}.${ext}`;

  if (onProgress) onProgress(50);

  let finalPath = filePath;
  let attemptRes = await tryUploadWithTimeout(primaryBucket, finalPath, blob, contentType, 15000);

  // Single idempotent retry with a fresh path on transient network/timeout error
  if (!attemptRes.downloadUrl && attemptRes.error) {
    const errObj = asErrorLike(attemptRes.error);
    const msg = String(errObj.message ?? (attemptRes.error instanceof Error ? attemptRes.error.message : '')).toLowerCase();
    const isAuthOrPolicy =
      msg.includes('alg') ||
      msg.includes('jwt') ||
      msg.includes('permission') ||
      msg.includes('accessdenied') ||
      msg.includes('bucket');
    const isTransient = !isAuthOrPolicy && (msg.includes('timeout') || msg.includes('مهلة') || msg.includes('fetch') || msg.includes('network'));
    if (isTransient) {
      const retryPath = `${safeUid}/${Date.now()}_${Math.random().toString(36).substring(2, 10)}.${ext}`;
      const retryRes = await tryUploadWithTimeout(primaryBucket, retryPath, blob, contentType, 15000);
      if (retryRes.downloadUrl) {
        finalPath = retryPath;
        attemptRes = retryRes;
      } else {
        attemptRes = retryRes;
      }
    }
  }

  if (!attemptRes.downloadUrl) {
    const errMsg = formatSupabaseError(
      attemptRes.error,
      `فشل رفع الصورة إلى حاوية التخزين (${primaryBucket}). يرجى المحاولة مجدداً.`
    );
    throw new Error(errMsg);
  }

  if (onProgress) onProgress(100);

  return {
    downloadUrl: attemptRes.downloadUrl,
    storagePath: finalPath,
    bucket: primaryBucket,
  };
}

export async function uploadImage(
  fileOrBlobOrDataUrl: File | Blob | string,
  folder: 'public_assets' | 'proofs' | 'uploads' = 'uploads',
  onProgress?: (percent: number) => void,
  userId?: string
): Promise<{ downloadUrl: string; storagePath: string }> {
  const res = await compressAndUploadImage(fileOrBlobOrDataUrl, userId, onProgress, folder);
  return {
    downloadUrl: res.downloadUrl,
    storagePath: res.storagePath,
  };
}

/**
 * Strict Supabase-Storage-only uploader for published app card icons.
 * - Zero Base64 / data: / blob: fallback.
 * - Refreshes Firebase ID Token (getIdToken(true)) right before uploading.
 * - Validates PNG/JPEG/WebP format, file size (<= 5MB), organized <uid>/app-icons/<appId>/<timestamp>_<rand>.<ext> path,
 *   and guaranteed HTTPS URL output after real Supabase upload confirmation.
 */
export async function uploadStrictCardIconImage(params: {
  file: File;
  appId?: string;
  onStage?: (stage: 'image_processing' | 'image_upload') => void;
  onProgress?: (percent: number) => void;
}): Promise<UploadImageResult> {
  const { file, appId, onStage, onProgress } = params;

  const procStart = Date.now();
  onStage?.('image_processing');
  onProgress?.(22);

  const check = validateImageFile(file);
  if (!check.valid) {
    const errObj = new Error(check.error || 'ملف الصورة غير صالح.');
    const diag = classifyCreateCardError(errObj, {
      stage: 'image_processing',
      durationMs: Date.now() - procStart,
    });
    console.error('[TestHub CreateCard]', {
      timestamp: diag.timestamp,
      stage: diag.stage,
      durationMs: diag.durationMs,
      errorCode: diag.errorCode,
    });
    throw new CreateCardDiagnosticException(diag);
  }

  const currentFbUser = auth?.currentUser;
  if (!currentFbUser?.uid) {
    const diag = classifyCreateCardError(
      new Error('Firebase authentication required'),
      { stage: 'image_upload', durationMs: Date.now() - procStart }
    );
    throw new CreateCardDiagnosticException(diag);
  }

  if (!isSupabaseConfigured) {
    throw new CreateCardDiagnosticException({
      category: 'storage_bucket_missing',
      stage: 'image_upload',
      stageLabel: 'رفع الصورة إلى Supabase Storage',
      userMessage: 'إعدادات Supabase Storage غير مهيأة في التطبيق.',
      technicalReason: 'VITE_SUPABASE_URL or VITE_SUPABASE_ANON_KEY is not configured.',
      recommendedAction: 'تحقق من ضبط مفاتيح Supabase في البيئة ثم أعد المحاولة.',
      errorCode: 'SUPABASE_NOT_CONFIGURED',
      timestamp: new Date().toISOString(),
      durationMs: Date.now() - procStart,
    });
  }

  if (typeof navigator !== 'undefined' && navigator.onLine === false) {
    const diag = classifyCreateCardError(new Error('offline'), {
      stage: 'image_upload',
      durationMs: Date.now() - procStart,
    });
    throw new CreateCardDiagnosticException(diag);
  }

  let uploadBlob: Blob;
  let compressionTimeoutId: ReturnType<typeof setTimeout> | undefined;
  try {
    uploadBlob = await Promise.race<Blob>([
      compressImageToWebp(file, 512, 0.86),
      new Promise<Blob>((_, reject) => {
        compressionTimeoutId = setTimeout(
          () => reject(new Error('compression_timeout')),
          COMPRESSION_RACE_TIMEOUT_MS
        );
      }),
    ]);
    onProgress?.(38);
  } catch (compErr: unknown) {
    const compMsg = compErr instanceof Error ? compErr.message : String(compErr || '');
    if (compMsg.includes('compression_timeout') && file.size <= MAX_IMAGE_SIZE_BYTES) {
      uploadBlob = file;
    } else {
      const diag = classifyCreateCardError(
        compErr instanceof Error ? compErr : new Error('تعذر قراءة أو ضغط صورة الأيقونة.'),
        { stage: 'image_processing', durationMs: Date.now() - procStart }
      );
      console.error('[TestHub CreateCard]', {
        timestamp: diag.timestamp,
        stage: diag.stage,
        durationMs: diag.durationMs,
        errorCode: diag.errorCode,
      });
      throw new CreateCardDiagnosticException(diag);
    }
  } finally {
    if (compressionTimeoutId) clearTimeout(compressionTimeoutId);
  }

  console.info('[TestHub CreateCard]', {
    timestamp: new Date().toISOString(),
    stage: 'image_processing',
    durationMs: Date.now() - procStart,
    status: 'ok',
  });

  const uploadStart = Date.now();
  onStage?.('image_upload');
  onProgress?.(44);

  // Ensure Firebase Auth session & RS256 ID token are refreshed right before hitting Supabase Storage
  try {
    await refreshFirebaseIdTokenForSupabase();
  } catch (authErr: unknown) {
    const diag = classifyCreateCardError(authErr, {
      stage: 'image_upload',
      durationMs: Date.now() - uploadStart,
    });
    throw new CreateCardDiagnosticException(diag);
  }

  onProgress?.(48);

  const safeUid = currentFbUser.uid.trim().replace(/[^A-Za-z0-9_-]/g, '_');
  const safeAppId = (appId || 'card').trim().replace(/[^A-Za-z0-9_-]/g, '_') || 'card';
  const { ext, contentType } = getExtensionAndContentType(uploadBlob);
  const bucket: StorageBucketName = 'public-assets';
  const maxUploadAttempts = 3; // initial + 2 transient network retries
  let lastUploadError: unknown = null;

  for (let attempt = 1; attempt <= maxUploadAttempts; attempt++) {
    const uniqueId =
      typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
        ? crypto.randomUUID().slice(0, 8)
        : Math.random().toString(36).substring(2, 10);
    const filePath = `${safeUid}/app-icons/${safeAppId}/${Date.now()}_${uniqueId}.${ext}`;
    const res = await tryUploadWithTimeout(bucket, filePath, uploadBlob, contentType, 25000);

    if (res.downloadUrl) {
      const finalUrl = res.downloadUrl.trim();
      if (!finalUrl.startsWith('https://') && !finalUrl.startsWith('http://')) {
        throw new CreateCardDiagnosticException({
          category: 'image_upload_failed',
          stage: 'image_upload',
          stageLabel: 'رفع الصورة إلى Supabase Storage',
          userMessage: 'لم يُرجع Supabase Storage رابط HTTPS صالحاً لأيقونة التطبيق.',
          technicalReason: 'Returned URL did not start with https:// or http://',
          recommendedAction: 'تأكد من أن حاوية public-assets مضبوطة كحاوية عامة (Public) ثم أعد المحاولة.',
          errorCode: 'INVALID_STORAGE_PUBLIC_URL',
          timestamp: new Date().toISOString(),
          durationMs: Date.now() - uploadStart,
        });
      }

      onProgress?.(60);
      console.info('[TestHub CreateCard]', {
        timestamp: new Date().toISOString(),
        stage: 'image_upload',
        durationMs: Date.now() - uploadStart,
        attempt,
        status: 'ok',
      });

      return {
        downloadUrl: finalUrl,
        storagePath: `${bucket}/${filePath}`,
        bucket,
      };
    }

    lastUploadError = res.error;
    const lastErrObj = asErrorLike(lastUploadError);
    const msgLower = String(lastErrObj.message ?? (lastUploadError instanceof Error ? lastUploadError.message : '')).toLowerCase();
    const statusNum = Number(lastErrObj.statusCode ?? lastErrObj.status ?? 0);
    const isNonRetryable =
      statusNum === 401 ||
      statusNum === 403 ||
      msgLower.includes('alg') ||
      msgLower.includes('accessdenied') ||
      msgLower.includes('jwt') ||
      msgLower.includes('no suitable key') ||
      msgLower.includes('bucket not found') ||
      msgLower.includes('row-level security') ||
      msgLower.includes('mime type');

    const isTransient =
      !isNonRetryable &&
      (msgLower.includes('timeout') ||
        msgLower.includes('مهلة') ||
        msgLower.includes('fetch') ||
        msgLower.includes('network') ||
        msgLower.includes('429') ||
        msgLower.includes('502') ||
        msgLower.includes('503'));

    if (!isTransient || attempt >= maxUploadAttempts) {
      break;
    }

    await new Promise((resolve) => setTimeout(resolve, 600 * attempt));
  }

  const diag = classifyCreateCardError(lastUploadError, {
    stage: 'image_upload',
    durationMs: Date.now() - uploadStart,
  });
  console.error('[TestHub CreateCard]', {
    timestamp: diag.timestamp,
    stage: diag.stage,
    durationMs: diag.durationMs,
    errorCode: diag.errorCode,
  });
  throw new CreateCardDiagnosticException(diag);
}

export async function computeBlobSha256Hex(blob: Blob): Promise<string> {
  if (typeof crypto === 'undefined' || !crypto.subtle) {
    throw new Error('متصفحك لا يدعم التشفير الآمن (Web Crypto API) لحساب بصمة الصورة.');
  }
  const buffer = await blob.arrayBuffer();
  const digest = await crypto.subtle.digest('SHA-256', buffer);
  const bytes = Array.from(new Uint8Array(digest));
  return bytes.map((b) => b.toString(16).padStart(2, '0')).join('');
}

/**
 * Strict Supabase Storage upload for Group Daily Proofs & Group Private Chat attachments.
 * - Compresses while keeping screenshot text readable (1440px, quality 0.82).
 * - Computes SHA-256 hex checksum of uploaded bytes.
 * - NEVER falls back to Base64 or LocalStorage. Throws a clear Arabic error on offline or upload failure.
 */
export async function uploadStrictPrivateGroupImage(params: {
  file: File;
  bucket: 'group-proofs' | 'chat-uploads';
  groupId: string;
  appId: string;
  onProgress?: (percent: number) => void;
}): Promise<StrictGroupImageUploadResult> {
  const { file, bucket, groupId, appId, onProgress } = params;

  const check = validateImageFile(file);
  if (!check.valid) {
    throw new Error(check.error || 'ملف الصورة غير صالح.');
  }

  const currentFbUser = auth?.currentUser;
  if (!currentFbUser?.uid) {
    throw new Error('يجب تسجيل الدخول بحساب Firebase موثق لرفع صور الإثبات والمحادثة.');
  }

  if (!isSupabaseConfigured) {
    throw new Error('خدمة التخزين السحابي غير مهيأة حالياً.');
  }

  if (typeof navigator !== 'undefined' && navigator.onLine === false) {
    throw new Error('انقطع الاتصال بالإنترنت. يرجى التحقق من الشبكة والمحاولة مجدداً لرفع الصورة.');
  }

  const cleanGroupId = groupId.trim();
  const cleanAppId = appId.trim().replace(/[^A-Za-z0-9_-]/g, '_');
  if (!cleanGroupId || !cleanAppId) {
    throw new Error('معرّف المجموعة أو التطبيق غير مكتمل لرفع الصورة.');
  }

  onProgress?.(15);

  let uploadBlob: Blob = file;
  let compressionTimeoutId: ReturnType<typeof setTimeout> | undefined;
  try {
    // Keep screenshot typography crisp while reducing weight
    uploadBlob = await Promise.race<Blob>([
      compressImageToWebp(file, 1440, 0.82),
      new Promise<Blob>((_, reject) => {
        compressionTimeoutId = setTimeout(
          () => reject(new Error('compression_timeout')),
          COMPRESSION_RACE_TIMEOUT_MS
        );
      }),
    ]);
  } catch (compErr) {
    if (file.size <= MAX_IMAGE_SIZE_BYTES) {
      uploadBlob = file;
    } else {
      throw compErr instanceof Error
        ? compErr
        : new Error('تعذر ضغط الصورة. يرجى اختيار لقطة شاشة بحجم أقل من 5 ميجابايت.');
    }
  } finally {
    if (compressionTimeoutId) clearTimeout(compressionTimeoutId);
  }

  onProgress?.(40);
  const fileHash = await computeBlobSha256Hex(uploadBlob);
  const { ext, contentType } = getExtensionAndContentType(uploadBlob);
  const uid = currentFbUser.uid;
  const randomStr = Math.random().toString(36).substring(2, 8);
  const storagePath = `${uid}/${cleanGroupId}/${cleanAppId}/${Date.now()}_${randomStr}.${ext}`;

  await refreshFirebaseIdTokenForSupabase();

  onProgress?.(65);
  let res = await tryUploadWithTimeout(bucket, storagePath, uploadBlob, contentType, 20000);

  // Single idempotent retry if transient network drop occurred before completion
  let finalStoragePath = storagePath;
  if (!res.downloadUrl && res.error) {
    const msg = String(asErrorLike(res.error).message || '').toLowerCase();
    const isTransient = msg.includes('timeout') || msg.includes('مهلة') || msg.includes('fetch') || msg.includes('network');
    if (isTransient) {
      finalStoragePath = `${uid}/${cleanGroupId}/${cleanAppId}/${Date.now()}_${Math.random().toString(36).substring(2, 8)}.${ext}`;
      res = await tryUploadWithTimeout(bucket, finalStoragePath, uploadBlob, contentType, 20000);
    }
  }

  if (!res.downloadUrl) {
    throw new Error(
      formatSupabaseError(
        res.error,
        'فشل رفع الصورة إلى التخزين السحابي الخاص. لم يتم حفظ أي نسخة مؤقتة، يرجى المحاولة مجدداً.'
      )
    );
  }

  onProgress?.(100);
  return {
    storagePath: finalStoragePath,
    bucketPath: `${bucket}/${finalStoragePath}`,
    bucket,
    fileHash,
    byteSize: uploadBlob.size,
    contentType,
  };
}

export interface StrictIndividualProofUploadResult {
  storagePath: string;
  bucket: 'proofs';
  fileHash: string;
  byteSize: number;
  contentType: string;
}

/**
 * Strict Supabase Storage upload for Individual Testing Download & Daily Proofs.
 * Uploads to private `proofs` bucket under `<uid>/<taskId>/<filename>`.
 * Computes SHA-256 checksum to prevent reusing screenshots across days.
 */
export async function uploadStrictIndividualProofImage(params: {
  file: File;
  taskId: string;
  onProgress?: (percent: number) => void;
}): Promise<StrictIndividualProofUploadResult> {
  const { file, taskId, onProgress } = params;

  const check = validateImageFile(file);
  if (!check.valid) {
    throw new Error(check.error || 'ملف الصورة غير صالح.');
  }

  const currentFbUser = auth?.currentUser;
  if (!currentFbUser?.uid) {
    throw new Error('يجب تسجيل الدخول بحساب Firebase موثق لرفع صور الإثبات.');
  }

  if (!isSupabaseConfigured) {
    throw new Error('خدمة التخزين السحابي غير مهيأة حالياً.');
  }

  if (typeof navigator !== 'undefined' && navigator.onLine === false) {
    throw new Error('انقطع الاتصال بالإنترنت. يرجى التحقق من الشبكة والمحاولة مجدداً.');
  }

  const cleanTaskId = taskId.trim();
  if (!cleanTaskId) {
    throw new Error('معرّف مهمة الاختبار غير مكتمل لرفع الإثبات.');
  }

  onProgress?.(15);

  let uploadBlob: Blob = file;
  let compressionTimeoutId: ReturnType<typeof setTimeout> | undefined;
  try {
    uploadBlob = await Promise.race<Blob>([
      compressImageToWebp(file, 1440, 0.82),
      new Promise<Blob>((_, reject) => {
        compressionTimeoutId = setTimeout(
          () => reject(new Error('compression_timeout')),
          COMPRESSION_RACE_TIMEOUT_MS
        );
      }),
    ]);
  } catch (compErr) {
    if (file.size <= MAX_IMAGE_SIZE_BYTES) {
      uploadBlob = file;
    } else {
      throw compErr instanceof Error
        ? compErr
        : new Error('تعذر ضغط الصورة. يرجى اختيار لقطة شاشة بحجم أقل من 5 ميجابايت.');
    }
  } finally {
    if (compressionTimeoutId) clearTimeout(compressionTimeoutId);
  }

  onProgress?.(40);
  const fileHash = await computeBlobSha256Hex(uploadBlob);
  const { ext, contentType } = getExtensionAndContentType(uploadBlob);
  const uid = currentFbUser.uid;
  const randomStr = Math.random().toString(36).substring(2, 8);
  const storagePath = `${uid}/${cleanTaskId}/${Date.now()}_${randomStr}.${ext}`;

  await refreshFirebaseIdTokenForSupabase();

  onProgress?.(65);
  let res = await tryUploadWithTimeout('proofs', storagePath, uploadBlob, contentType, 20000);

  let finalStoragePath = storagePath;
  if (!res.downloadUrl && res.error) {
    const msg = String(asErrorLike(res.error).message || '').toLowerCase();
    const isTransient = msg.includes('timeout') || msg.includes('مهلة') || msg.includes('fetch') || msg.includes('network');
    if (isTransient) {
      finalStoragePath = `${uid}/${cleanTaskId}/${Date.now()}_${Math.random().toString(36).substring(2, 8)}.${ext}`;
      res = await tryUploadWithTimeout('proofs', finalStoragePath, uploadBlob, contentType, 20000);
    }
  }

  if (!res.downloadUrl) {
    throw new Error(
      formatSupabaseError(
        res.error,
        'فشل رفع صورة الإثبات إلى الحاوية الخاصة (proofs). يرجى المحاولة مجدداً.'
      )
    );
  }

  onProgress?.(100);
  return {
    storagePath: finalStoragePath,
    bucket: 'proofs',
    fileHash,
    byteSize: uploadBlob.size,
    contentType,
  };
}

export function redactUrlSecrets(raw?: string | null): string {
  if (!raw || typeof raw !== 'string') return '';
  const trimmed = raw.trim();
  if (!trimmed) return '';
  if (trimmed.startsWith('data:')) {
    return `${trimmed.slice(0, 32)}...[truncated]`;
  }
  try {
    const clean = trimmed
      .replace(/([?&])(token|access_token|apikey|key|sig|signature|Authorization)=([^&#]+)/gi, '$1$2=[REDACTED]')
      .replace(/Bearer\s+[A-Za-z0-9._-]+/gi, 'Bearer [REDACTED]');
    return sanitizeDiagnosticText(clean).slice(0, 180);
  } catch {
    return '[redacted-url]';
  }
}

export function classifyImagePathType(src?: string | null): AppImagePathType {
  if (!src || typeof src !== 'string') return 'empty';
  const trimmed = src.trim();
  if (!trimmed) return 'empty';
  const lower = trimmed.toLowerCase();
  if (
    lower === 'null' ||
    lower === 'undefined' ||
    lower === 'nan' ||
    lower === 'none' ||
    lower === '[object object]' ||
    /[\r\n\t]/.test(trimmed)
  ) {
    return 'malformed';
  }
  if (lower.startsWith('blob:')) return 'blob_url';
  if (lower.startsWith('data:')) {
    return /^data:image\/(png|jpeg|jpg|webp|gif|svg\+xml);/i.test(trimmed)
      ? 'data_url'
      : 'malformed';
  }
  if (trimmed.includes('/storage/v1/object/sign/')) return 'storage_signed_url';
  if (trimmed.includes('/storage/v1/object/public/')) return 'storage_public_url';
  if (lower.startsWith('https://')) {
    try {
      const parsed = new URL(trimmed);
      return parsed.hostname ? 'full_https_url' : 'malformed';
    } catch {
      return 'malformed';
    }
  }
  if (lower.startsWith('http://')) {
    try {
      const parsed = new URL(trimmed);
      return parsed.hostname ? 'full_http_url' : 'malformed';
    } catch {
      return 'malformed';
    }
  }
  if (isUsableAppIconUrl(trimmed) || isStorageRelativePath(trimmed)) {
    return 'storage_relative_path';
  }
  return 'malformed';
}

function parseBucketAndPath(
  pathOrUrl: string,
  defaultBucket: StorageBucketName = 'proofs'
): { bucket: StorageBucketName; path: string } | null {
  if (!pathOrUrl) return null;
  const cleanWithoutQuery = pathOrUrl.split('?')[0].split('#')[0].trim();
  if (!cleanWithoutQuery) return null;

  const knownBuckets: StorageBucketName[] = ['public-assets', 'proofs', 'chat-uploads', 'group-proofs'];
  for (const b of knownBuckets) {
    if (cleanWithoutQuery.startsWith(`${b}/`)) {
      const extracted = safeDecodeUriComponent(cleanWithoutQuery.slice(b.length + 1)).replace(/^\/+/, '');
      if (extracted) return { bucket: b, path: extracted };
    }
    const storageObjRegex = new RegExp(`/storage/v1/object/(?:public|sign|authenticated)/${b}/(.+)$`);
    const match = cleanWithoutQuery.match(storageObjRegex);
    if (match?.[1]) {
      const extracted = safeDecodeUriComponent(match[1]).replace(/^\/+/, '');
      if (extracted) return { bucket: b, path: extracted };
    }
  }

  if (!cleanWithoutQuery.startsWith('http://') && !cleanWithoutQuery.startsWith('https://')) {
    const extracted = safeDecodeUriComponent(cleanWithoutQuery).replace(/^\/+/, '');
    if (!extracted) return null;
    return {
      bucket: defaultBucket,
      path: extracted,
    };
  }

  return null;
}

export function normalizeAppIconStorageValue(
  rawUrl?: string | null
): string {
  if (!rawUrl || typeof rawUrl !== 'string') return '';
  const trimmed = rawUrl.trim();
  if (!trimmed) return '';
  const pathType = classifyImagePathType(trimmed);
  if (pathType === 'malformed' || pathType === 'empty' || pathType === 'blob_url') {
    return '';
  }
  if (pathType === 'data_url') {
    return isUsableAppIconUrl(trimmed) ? trimmed : '';
  }
  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    return trimmed;
  }
  if (!isSupabaseConfigured) {
    return trimmed;
  }
  const cleanPath = safeDecodeUriComponent(trimmed).replace(/^public-assets\//, '').replace(/^\/+/, '');
  if (!cleanPath) return '';
  try {
    const { data } = supabase.storage.from('public-assets').getPublicUrl(cleanPath);
    return data?.publicUrl || trimmed;
  } catch {
    return trimmed;
  }
}

export function canTrySignedStorageFallback(
  pathOrUrl?: string | null,
  defaultBucket: StorageBucketName = 'public-assets'
): boolean {
  if (!pathOrUrl || !isSupabaseConfigured) return false;
  const pathType = classifyImagePathType(pathOrUrl);
  if (pathType === 'empty' || pathType === 'malformed' || pathType === 'blob_url' || pathType === 'data_url') {
    return false;
  }
  const parsed = parseBucketAndPath(pathOrUrl, defaultBucket);
  if (!parsed || !parsed.path) return false;
  // Already signed URL
  if (pathOrUrl.includes('/storage/v1/object/sign/') && pathOrUrl.includes('token=')) {
    return false;
  }
  return Boolean(parsed.bucket);
}

export function classifyStorageSignError(
  error: unknown
): { category: StorageSignedFailureCategory; errorCode: string; reason: string } {
  const errObj = asErrorLike(error);
  const status = Number(errObj.statusCode ?? errObj.status ?? 0);
  const rawCode = String(errObj.code ?? errObj.statusCode ?? errObj.status ?? '').trim();
  const rawMessage = sanitizeDiagnosticText(
    String(
      errObj.message ??
        errObj.error_description ??
        errObj.error ??
        (error instanceof Error ? error.message : '')
    )
  );
  const combined = `${rawCode} ${rawMessage}`.trim();
  const lower = combined.toLowerCase();

  if (
    status === 401 ||
    rawCode === '401' ||
    lower.includes('pgrst301') ||
    lower.includes('pgrst302') ||
    lower.includes('invalidjwt') ||
    lower.includes('invalid jwt') ||
    lower.includes('jwt expired') ||
    lower.includes('jwserror') ||
    lower.includes('jwsinvalidsignature') ||
    lower.includes('exp claim') ||
    lower.includes('token is expired') ||
    lower.includes('token expired') ||
    lower.includes('firebase authentication required') ||
    lower.includes('firebase id token') ||
    lower.includes('no suitable key') ||
    lower.includes('wrong key type') ||
    lower.includes('header parameter value not allowed') ||
    lower.includes('bad_jwt')
  ) {
    return {
      category: 'token',
      errorCode: rawCode || (status ? String(status) : 'TOKEN_INVALID'),
      reason: rawMessage || 'firebase_or_jwt_token_rejected',
    };
  }

  if (
    status === 403 ||
    rawCode === '403' ||
    rawCode === '42501' ||
    lower.includes('row-level security') ||
    lower.includes('rls') ||
    lower.includes('permission') ||
    lower.includes('forbidden') ||
    lower.includes('accessdenied') ||
    lower.includes('access denied') ||
    lower.includes('policy') ||
    lower.includes('unauthorized')
  ) {
    return {
      category: 'permission',
      errorCode: rawCode || (status ? String(status) : '403'),
      reason: rawMessage || 'storage_rls_permission_denied',
    };
  }

  if (
    status === 404 ||
    rawCode === '404' ||
    lower.includes('nosuchkey') ||
    lower.includes('object not found') ||
    lower.includes('not_found') ||
    lower.includes('bucket not found') ||
    lower.includes('does not exist')
  ) {
    return {
      category: 'not_found',
      errorCode: rawCode || '404',
      reason: rawMessage || 'object_not_found',
    };
  }

  if (
    (typeof navigator !== 'undefined' && navigator.onLine === false) ||
    status === 429 ||
    status === 502 ||
    status === 503 ||
    status === 504 ||
    lower.includes('timeout') ||
    lower.includes('مهلة') ||
    lower.includes('aborterror') ||
    lower.includes('failed to fetch') ||
    lower.includes('networkerror') ||
    lower.includes('network request failed') ||
    lower.includes('network')
  ) {
    return {
      category: 'network',
      errorCode: rawCode || (status ? String(status) : 'NETWORK_ERROR'),
      reason: rawMessage || 'network_or_timeout',
    };
  }

  return {
    category: 'unknown',
    errorCode: rawCode || (status ? String(status) : 'SIGN_URL_FAILED'),
    reason: rawMessage || 'empty_signed_url',
  };
}

export async function resolveStorageImageUrlDetailed(
  pathOrUrl?: string | null,
  defaultBucket: StorageBucketName = 'public-assets',
  options?: { forceSigned?: boolean },
  deps?: ResolveStorageImageDeps
): Promise<ResolveStorageImageDetailedResult> {
  if (!pathOrUrl) {
    return {
      url: '',
      bucket: null,
      pathType: 'empty',
      requiresSigning: false,
      signedSuccess: false,
    };
  }

  const trimmed = pathOrUrl.trim();
  const pathType = classifyImagePathType(trimmed);
  if (pathType === 'empty' || pathType === 'malformed') {
    return {
      url: '',
      bucket: null,
      pathType,
      requiresSigning: false,
      signedSuccess: false,
      errorCode: 'INVALID_IMAGE_PATH',
      failureCategory: 'unknown',
      failureReason: `invalid_${pathType}`,
    };
  }

  if (pathType === 'blob_url' || pathType === 'data_url') {
    return {
      url: trimmed,
      bucket: null,
      pathType,
      requiresSigning: false,
      signedSuccess: false,
    };
  }

  const parsed = parseBucketAndPath(trimmed, defaultBucket);
  const forceSigned = Boolean(options?.forceSigned);
  const configured = deps?.isConfigured ?? isSupabaseConfigured;

  // External HTTP(S) URLs (not pointing to Supabase storage or explicitly public-assets without forceSigned)
  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    if (!parsed) {
      return {
        url: trimmed,
        bucket: null,
        pathType,
        requiresSigning: false,
        signedSuccess: false,
      };
    }
    if (parsed.bucket === 'public-assets' && !forceSigned) {
      return {
        url: trimmed,
        bucket: 'public-assets',
        pathType,
        requiresSigning: false,
        signedSuccess: false,
      };
    }
    // Already an active signed URL with query token (unless forceSigned explicitly asks to re-sign)
    if (!forceSigned && trimmed.includes('/storage/v1/object/sign/') && trimmed.includes('token=')) {
      return {
        url: trimmed,
        bucket: parsed.bucket,
        pathType,
        requiresSigning: true,
        signedSuccess: true,
      };
    }
  }

  if (!parsed || !parsed.path) {
    return {
      url: trimmed,
      bucket: parsed?.bucket ?? null,
      pathType,
      requiresSigning: false,
      signedSuccess: false,
    };
  }

  if (!configured) {
    return {
      url: parsed.bucket === 'public-assets' ? trimmed : '',
      bucket: parsed.bucket,
      pathType,
      requiresSigning: parsed.bucket !== 'public-assets' || forceSigned,
      signedSuccess: false,
      errorCode: 'SUPABASE_NOT_CONFIGURED',
      failureCategory: 'not_configured',
      failureReason: 'supabase_not_configured',
    };
  }

  if (parsed.bucket === 'public-assets' && !forceSigned) {
    const getPub =
      deps?.getPublicUrl ||
      ((b: StorageBucketName, p: string) => supabase.storage.from(b).getPublicUrl(p));
    const { data } = getPub('public-assets', parsed.path);
    return {
      url: data?.publicUrl || '',
      bucket: 'public-assets',
      pathType,
      requiresSigning: false,
      signedSuccess: false,
    };
  }

  const authUid = getSafeAuthUid(deps?.getCurrentUid);
  syncSignedUrlCacheSession(authUid);

  if (authUid === 'anon') {
    const diag: ResolveStorageImageDetailedResult = {
      url: '',
      bucket: parsed.bucket,
      pathType,
      requiresSigning: true,
      signedSuccess: false,
      errorCode: 'FIREBASE_AUTH_MISSING',
      failureCategory: 'token',
      failureReason: 'missing_firebase_user_session',
    };
    console.warn('[TestHub Image] Signed URL skipped — missing Firebase session:', {
      bucket: parsed.bucket,
      pathType,
      path: redactUrlSecrets(parsed.path),
      signedSuccess: false,
      errorCode: diag.errorCode,
      failureCategory: diag.failureCategory,
    });
    return diag;
  }

  const cacheKey = `${authUid}::${parsed.bucket}/${parsed.path}`;
  if (forceSigned) {
    signedUrlCache.delete(cacheKey);
  } else {
    const cached = signedUrlCache.get(cacheKey);
    if (cached && cached.expiresAt > Date.now()) {
      return {
        url: cached.url,
        bucket: parsed.bucket,
        pathType,
        requiresSigning: true,
        signedSuccess: true,
      };
    }
  }

  const existingPromise = !forceSigned ? inFlightSignedUrlRequests.get(cacheKey) : undefined;
  if (existingPromise) {
    return existingPromise;
  }

  const signStorageFn =
    deps?.createSignedUrl ||
    ((b: StorageBucketName, p: string, exp: number) =>
      supabase.storage.from(b).createSignedUrl(p, exp));
  const refreshTokenFn = deps?.refreshToken || refreshFirebaseIdTokenForSupabase;

  const signPromise = (async (): Promise<ResolveStorageImageDetailedResult> => {
    let retriedWithTokenRefresh = false;

    const attemptSign = async (): Promise<{ signedUrl: string; error?: unknown }> => {
      try {
        const { data, error } = await signStorageFn(
          parsed.bucket,
          parsed.path,
          SIGNED_URL_EXPIRY_SECONDS
        );
        if (error || !data?.signedUrl) {
          return {
            signedUrl: '',
            error: error || new Error('empty_signed_url'),
          };
        }
        return { signedUrl: data.signedUrl };
      } catch (err: unknown) {
        return { signedUrl: '', error: err };
      }
    };

    try {
      let attemptRes = await attemptSign();
      if (attemptRes.signedUrl) {
        signedUrlCache.set(cacheKey, {
          url: attemptRes.signedUrl,
          expiresAt: Date.now() + SIGNED_URL_CACHE_TTL_MS,
        });
        return {
          url: attemptRes.signedUrl,
          bucket: parsed.bucket,
          pathType,
          requiresSigning: true,
          signedSuccess: true,
          retriedWithTokenRefresh: false,
        };
      }

      let classified = classifyStorageSignError(attemptRes.error);

      // Single safe retry after refreshing Firebase ID Token ONLY on token-related failure
      if (classified.category === 'token') {
        try {
          await refreshTokenFn();
          retriedWithTokenRefresh = true;
          attemptRes = await attemptSign();
          if (attemptRes.signedUrl) {
            signedUrlCache.set(cacheKey, {
              url: attemptRes.signedUrl,
              expiresAt: Date.now() + SIGNED_URL_CACHE_TTL_MS,
            });
            return {
              url: attemptRes.signedUrl,
              bucket: parsed.bucket,
              pathType,
              requiresSigning: true,
              signedSuccess: true,
              retriedWithTokenRefresh: true,
            };
          }
          classified = classifyStorageSignError(attemptRes.error);
        } catch (refreshErr: unknown) {
          classified = classifyStorageSignError(refreshErr);
        }
      }

      console.warn('[TestHub Image] Signed URL resolution failed:', {
        bucket: parsed.bucket,
        pathType,
        path: redactUrlSecrets(parsed.path),
        signedSuccess: false,
        errorCode: classified.errorCode,
        failureCategory: classified.category,
        retriedWithTokenRefresh,
        reason: classified.reason,
      });

      return {
        url: '',
        bucket: parsed.bucket,
        pathType,
        requiresSigning: true,
        signedSuccess: false,
        errorCode: classified.errorCode,
        failureCategory: classified.category,
        failureReason: classified.reason,
        retriedWithTokenRefresh,
      };
    } finally {
      inFlightSignedUrlRequests.delete(cacheKey);
    }
  })();

  if (!forceSigned) {
    inFlightSignedUrlRequests.set(cacheKey, signPromise);
  }
  return signPromise;
}

export async function resolveStorageImageUrl(
  pathOrUrl?: string | null,
  defaultBucket: StorageBucketName = 'public-assets',
  options?: { forceSigned?: boolean }
): Promise<string> {
  const result = await resolveStorageImageUrlDetailed(pathOrUrl, defaultBucket, options);
  return result.url;
}

export async function deleteImageFromStorage(pathOrUrl: string, bucketName?: StorageBucketName): Promise<void> {
  if (!pathOrUrl || pathOrUrl.startsWith('data:') || pathOrUrl.startsWith('blob:') || !isSupabaseConfigured) {
    return;
  }

  const parsed = parseBucketAndPath(pathOrUrl, bucketName || 'public-assets');
  if (!parsed || !parsed.path) return;

  const { error } = await supabase.storage.from(parsed.bucket).remove([parsed.path]);
  if (error) {
    console.warn(`Could not delete image (${parsed.bucket}/${parsed.path}) from Supabase Storage:`, error.message);
  }
}

const FRAME_TARGET_WIDTH = 1000;
const FRAME_TARGET_HEIGHT = 750;
const MAX_FRAME_WORK_DIM = 1400;

function rgbDistance(
  r1: number,
  g1: number,
  b1: number,
  r2: number,
  g2: number,
  b2: number
): number {
  const dr = r1 - r2;
  const dg = g1 - g2;
  const db = b1 - b2;
  return Math.sqrt(dr * dr + dg * dg + db * db);
}

function samplePatchAverageRgb(
  data: Uint8ClampedArray,
  width: number,
  height: number,
  cx: number,
  cy: number,
  radius: number,
  minAlpha = 180
): [number, number, number] | null {
  let sumR = 0;
  let sumG = 0;
  let sumB = 0;
  let count = 0;

  const x0 = Math.max(0, cx - radius);
  const x1 = Math.min(width - 1, cx + radius);
  const y0 = Math.max(0, cy - radius);
  const y1 = Math.min(height - 1, cy + radius);

  for (let y = y0; y <= y1; y++) {
    for (let x = x0; x <= x1; x++) {
      const idx = (y * width + x) * 4;
      if (data[idx + 3] >= minAlpha) {
        sumR += data[idx];
        sumG += data[idx + 1];
        sumB += data[idx + 2];
        count += 1;
      }
    }
  }

  if (count === 0) return null;
  return [Math.round(sumR / count), Math.round(sumG / count), Math.round(sumB / count)];
}

function loadImageElementFromFile(file: File): Promise<HTMLImageElement> {
  return new Promise((resolve, reject) => {
    let settled = false;
    const img = new Image();
    const objectUrl = URL.createObjectURL(file);

    const cleanup = () => {
      clearTimeout(timer);
      URL.revokeObjectURL(objectUrl);
    };

    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        cleanup();
        reject(new Error('انتهت مهلة قراءة صورة نموذج الإطار.'));
      }
    }, 15000);

    img.onload = () => {
      if (settled) return;
      settled = true;
      cleanup();
      resolve(img);
    };

    img.onerror = () => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(new Error('تعذر قراءة ملف صورة الإطار. تأكد من أن الملف صورة صالحة.'));
    };

    img.src = objectUrl;
  });
}

function canvasToPngBlob(canvas: HTMLCanvasElement): Promise<Blob> {
  return new Promise((resolve, reject) => {
    canvas.toBlob(
      (blob) => {
        if (blob && blob.size > 0) {
          resolve(blob);
        } else {
          reject(new Error('تعذر تصدير صورة الإطار بصيغة PNG شفافة.'));
        }
      },
      'image/png'
    );
  });
}

/**
 * Processes an uploaded frame template into a 1000x750 transparent PNG:
 * - Optionally extracts the frame by clearing outer corner background & hollowing the center cavity.
 * - Auto-trims transparent outer margins and scales corners/edges cleanly to 1000x750.
 * - Always exports as lossless `image/png` to preserve full alpha transparency.
 */
export async function processUploadedFrameTemplate(
  file: File,
  options?: { extractFromBackground?: boolean }
): Promise<Blob> {
  const check = validateImageFile(file);
  if (!check.valid) {
    throw new Error(check.error || 'ملف صورة الإطار غير صالح.');
  }

  if (typeof document === 'undefined') {
    throw new Error('معالجة صور الإطارات متاحة داخل المتصفح فقط.');
  }

  const extractFromBackground = options?.extractFromBackground !== false;
  const img = await loadImageElementFromFile(file);
  const natW = img.naturalWidth || img.width;
  const natH = img.naturalHeight || img.height;

  if (!natW || !natH) {
    throw new Error('أبعاد صورة الإطار غير صالحة.');
  }

  let workW = natW;
  let workH = natH;
  if (workW > MAX_FRAME_WORK_DIM || workH > MAX_FRAME_WORK_DIM) {
    if (workW >= workH) {
      workH = Math.max(1, Math.round((workH * MAX_FRAME_WORK_DIM) / workW));
      workW = MAX_FRAME_WORK_DIM;
    } else {
      workW = Math.max(1, Math.round((workW * MAX_FRAME_WORK_DIM) / workH));
      workH = MAX_FRAME_WORK_DIM;
    }
  }

  const workCanvas = document.createElement('canvas');
  workCanvas.width = workW;
  workCanvas.height = workH;
  const workCtx = workCanvas.getContext('2d', { willReadFrequently: true });
  if (!workCtx) {
    throw new Error('تعذر تهيئة أداة معالجة الإطار في المتصفح.');
  }

  workCtx.clearRect(0, 0, workW, workH);
  workCtx.imageSmoothingEnabled = true;
  workCtx.imageSmoothingQuality = 'high';
  workCtx.drawImage(img, 0, 0, workW, workH);

  const imgData = workCtx.getImageData(0, 0, workW, workH);
  const data = imgData.data;

  if (extractFromBackground) {
    // Check if the center region is already transparent
    const cx0 = Math.floor(workW * 0.35);
    const cx1 = Math.min(workW - 1, Math.ceil(workW * 0.65));
    const cy0 = Math.floor(workH * 0.35);
    const cy1 = Math.min(workH - 1, Math.ceil(workH * 0.65));
    const step = Math.max(1, Math.floor(Math.min(workW, workH) / 48));

    let centerSamples = 0;
    let centerOpaqueCount = 0;
    for (let y = cy0; y <= cy1; y += step) {
      for (let x = cx0; x <= cx1; x += step) {
        centerSamples += 1;
        if (data[(y * workW + x) * 4 + 3] >= 245) {
          centerOpaqueCount += 1;
        }
      }
    }

    const isCenterOpaque =
      centerSamples > 0 && centerOpaqueCount / centerSamples >= 0.7;

    if (isCenterOpaque) {
      // 1) Identify outer corner background colors and flood-fill clear from edges
      const cornerCoords: Array<[number, number]> = [
        [Math.min(workW - 1, 2), Math.min(workH - 1, 2)],
        [Math.max(0, workW - 3), Math.min(workH - 1, 2)],
        [Math.min(workW - 1, 2), Math.max(0, workH - 3)],
        [Math.max(0, workW - 3), Math.max(0, workH - 3)],
      ];
      const cornerSeeds: Array<[number, number, number]> = [];
      for (const [sx, sy] of cornerCoords) {
        const avg = samplePatchAverageRgb(data, workW, workH, sx, sy, 2, 180);
        if (avg) cornerSeeds.push(avg);
      }

      const outerCleared = new Uint8Array(workW * workH);
      const totalPixels = workW * workH;
      const queue = new Int32Array(totalPixels);

      const minDistToCorners = (r: number, g: number, b: number): number => {
        if (cornerSeeds.length === 0) return Infinity;
        let best = Infinity;
        for (const [cr, cg, cb] of cornerSeeds) {
          const d = rgbDistance(r, g, b, cr, cg, cb);
          if (d < best) best = d;
        }
        return best;
      };

      if (cornerSeeds.length > 0) {
        let qHead = 0;
        let qTail = 0;
        const outerTolerance = 38;

        const tryEnqueueOuter = (x: number, y: number) => {
          const pIdx = y * workW + x;
          if (outerCleared[pIdx]) return;
          const dIdx = pIdx * 4;
          const a = data[dIdx + 3];
          if (a === 0) {
            outerCleared[pIdx] = 1;
            queue[qTail++] = pIdx;
            return;
          }
          if (minDistToCorners(data[dIdx], data[dIdx + 1], data[dIdx + 2]) <= outerTolerance) {
            outerCleared[pIdx] = 1;
            data[dIdx + 3] = 0;
            queue[qTail++] = pIdx;
          }
        };

        for (let x = 0; x < workW; x++) {
          tryEnqueueOuter(x, 0);
          tryEnqueueOuter(x, workH - 1);
        }
        for (let y = 1; y < workH - 1; y++) {
          tryEnqueueOuter(0, y);
          tryEnqueueOuter(workW - 1, y);
        }

        while (qHead < qTail) {
          const cur = queue[qHead++];
          const cx = cur % workW;
          const cy = (cur - cx) / workW;
          if (cx > 0) tryEnqueueOuter(cx - 1, cy);
          if (cx + 1 < workW) tryEnqueueOuter(cx + 1, cy);
          if (cy > 0) tryEnqueueOuter(cx, cy - 1);
          if (cy + 1 < workH) tryEnqueueOuter(cx, cy + 1);
        }

        // Feather outer edges adjacent to cleared background
        const featherOuterMax = 56;
        for (let y = 0; y < workH; y++) {
          for (let x = 0; x < workW; x++) {
            const pIdx = y * workW + x;
            if (outerCleared[pIdx]) continue;
            const dIdx = pIdx * 4;
            if (data[dIdx + 3] === 0) continue;

            const touchesCleared =
              (x > 0 && outerCleared[pIdx - 1] === 1) ||
              (x + 1 < workW && outerCleared[pIdx + 1] === 1) ||
              (y > 0 && outerCleared[pIdx - workW] === 1) ||
              (y + 1 < workH && outerCleared[pIdx + workW] === 1);

            if (touchesCleared) {
              const dist = minDistToCorners(data[dIdx], data[dIdx + 1], data[dIdx + 2]);
              if (dist <= featherOuterMax) {
                const factor = Math.max(0, Math.min(1, (dist - outerTolerance) / (featherOuterMax - outerTolerance)));
                data[dIdx + 3] = Math.round(data[dIdx + 3] * factor);
              }
            }
          }
        }
      }

      // 2) Flood-Fill dominant inner color starting from center
      const midX = Math.floor(workW / 2);
      const midY = Math.floor(workH / 2);
      const centerColor = samplePatchAverageRgb(data, workW, workH, midX, midY, 3, 180);

      if (centerColor) {
        const [cR, cG, cB] = centerColor;
        const centerTolerance = 40;
        const centerVisited = new Uint8Array(totalPixels);
        let cHead = 0;
        let cTail = 0;

        const tryEnqueueCenter = (x: number, y: number) => {
          const pIdx = y * workW + x;
          if (centerVisited[pIdx] || outerCleared[pIdx]) return;
          const dIdx = pIdx * 4;
          if (data[dIdx + 3] === 0) return;
          if (rgbDistance(data[dIdx], data[dIdx + 1], data[dIdx + 2], cR, cG, cB) <= centerTolerance) {
            centerVisited[pIdx] = 1;
            data[dIdx + 3] = 0;
            queue[cTail++] = pIdx;
          }
        };

        for (let dy = -4; dy <= 4; dy++) {
          for (let dx = -4; dx <= 4; dx++) {
            const sx = midX + dx;
            const sy = midY + dy;
            if (sx >= 0 && sx < workW && sy >= 0 && sy < workH) {
              tryEnqueueCenter(sx, sy);
            }
          }
        }

        while (cHead < cTail) {
          const cur = queue[cHead++];
          const cx = cur % workW;
          const cy = (cur - cx) / workW;
          if (cx > 0) tryEnqueueCenter(cx - 1, cy);
          if (cx + 1 < workW) tryEnqueueCenter(cx + 1, cy);
          if (cy > 0) tryEnqueueCenter(cx, cy - 1);
          if (cy + 1 < workH) tryEnqueueCenter(cx, cy + 1);
        }

        const featherInnerMax = 58;
        for (let y = 0; y < workH; y++) {
          for (let x = 0; x < workW; x++) {
            const pIdx = y * workW + x;
            if (centerVisited[pIdx] || outerCleared[pIdx]) continue;
            const dIdx = pIdx * 4;
            if (data[dIdx + 3] === 0) continue;

            const touchesCenter =
              (x > 0 && centerVisited[pIdx - 1] === 1) ||
              (x + 1 < workW && centerVisited[pIdx + 1] === 1) ||
              (y > 0 && centerVisited[pIdx - workW] === 1) ||
              (y + 1 < workH && centerVisited[pIdx + workW] === 1);

            if (touchesCenter) {
              const dist = rgbDistance(data[dIdx], data[dIdx + 1], data[dIdx + 2], cR, cG, cB);
              if (dist <= featherInnerMax) {
                const factor = Math.max(0, Math.min(1, (dist - centerTolerance) / (featherInnerMax - centerTolerance)));
                data[dIdx + 3] = Math.round(data[dIdx + 3] * factor);
              }
            }
          }
        }
      }

      // 3) Guarantee at least the middle ~72% of the frame bounds is transparent with smooth feathering
      let bMinX = workW;
      let bMinY = workH;
      let bMaxX = -1;
      let bMaxY = -1;
      for (let y = 0; y < workH; y++) {
        for (let x = 0; x < workW; x++) {
          if (data[(y * workW + x) * 4 + 3] > 16) {
            if (x < bMinX) bMinX = x;
            if (x > bMaxX) bMaxX = x;
            if (y < bMinY) bMinY = y;
            if (y > bMaxY) bMaxY = y;
          }
        }
      }

      if (bMaxX > bMinX && bMaxY > bMinY) {
        const bw = bMaxX - bMinX + 1;
        const bh = bMaxY - bMinY + 1;
        // 14% inset from each edge leaves central 72% width x 72% height completely hollowed
        const innerX0 = bMinX + Math.round(bw * 0.14);
        const innerX1 = bMaxX - Math.round(bw * 0.14);
        const innerY0 = bMinY + Math.round(bh * 0.14);
        const innerY1 = bMaxY - Math.round(bh * 0.14);
        const featherPx = Math.max(8, Math.round(Math.min(bw, bh) * 0.025));

        if (innerX1 > innerX0 && innerY1 > innerY0) {
          for (let y = innerY0; y <= innerY1; y++) {
            for (let x = innerX0; x <= innerX1; x++) {
              const distToEdge = Math.min(x - innerX0, innerX1 - x, y - innerY0, innerY1 - y);
              const dIdx = (y * workW + x) * 4;
              if (data[dIdx + 3] === 0) continue;
              if (distToEdge >= featherPx) {
                data[dIdx + 3] = 0;
              } else {
                const factor = 1 - distToEdge / featherPx;
                data[dIdx + 3] = Math.min(data[dIdx + 3], Math.round(data[dIdx + 3] * factor));
              }
            }
          }
        }
      }
    }

    workCtx.putImageData(imgData, 0, 0);
  }

  // Auto-Trim outer transparent margins
  const finalData = workCtx.getImageData(0, 0, workW, workH).data;
  let minX = workW;
  let minY = workH;
  let maxX = -1;
  let maxY = -1;

  for (let y = 0; y < workH; y++) {
    for (let x = 0; x < workW; x++) {
      if (finalData[(y * workW + x) * 4 + 3] > 8) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
      }
    }
  }

  if (maxX <= minX || maxY <= minY) {
    throw new Error(
      'لم يتم العثور على حدود إطار واضحة بعد التفريغ. جرّب إلغاء خيار التفريغ التلقائي أو اختيار صورة بإطار أوضح.'
    );
  }

  const trimW = maxX - minX + 1;
  const trimH = maxY - minY + 1;

  const outCanvas = document.createElement('canvas');
  outCanvas.width = FRAME_TARGET_WIDTH;
  outCanvas.height = FRAME_TARGET_HEIGHT;
  const outCtx = outCanvas.getContext('2d');
  if (!outCtx) {
    throw new Error('تعذر إنشاء لوحة الإطار النهائية.');
  }

  outCtx.clearRect(0, 0, FRAME_TARGET_WIDTH, FRAME_TARGET_HEIGHT);
  outCtx.imageSmoothingEnabled = true;
  outCtx.imageSmoothingQuality = 'high';

  const trimAspect = trimW / trimH;
  const isCloseToTargetAspect = trimAspect >= 1.15 && trimAspect <= 1.55;

  if (isCloseToTargetAspect || trimW < 64 || trimH < 64) {
    outCtx.drawImage(
      workCanvas,
      minX,
      minY,
      trimW,
      trimH,
      0,
      0,
      FRAME_TARGET_WIDTH,
      FRAME_TARGET_HEIGHT
    );
  } else {
    // 9-slice draw keeps corner decorations crisp & uniform on non-4:3 frame templates
    const srcSliceX = Math.max(8, Math.round(trimW * 0.14));
    const srcSliceY = Math.max(8, Math.round(trimH * 0.14));
    const dstSlice = Math.round(Math.min(FRAME_TARGET_WIDTH, FRAME_TARGET_HEIGHT) * 0.14);

    const srcMidW = Math.max(1, trimW - srcSliceX * 2);
    const srcMidH = Math.max(1, trimH - srcSliceY * 2);
    const dstMidW = FRAME_TARGET_WIDTH - dstSlice * 2;
    const dstMidH = FRAME_TARGET_HEIGHT - dstSlice * 2;

    // Corners
    outCtx.drawImage(workCanvas, minX, minY, srcSliceX, srcSliceY, 0, 0, dstSlice, dstSlice);
    outCtx.drawImage(
      workCanvas,
      minX + trimW - srcSliceX,
      minY,
      srcSliceX,
      srcSliceY,
      FRAME_TARGET_WIDTH - dstSlice,
      0,
      dstSlice,
      dstSlice
    );
    outCtx.drawImage(
      workCanvas,
      minX,
      minY + trimH - srcSliceY,
      srcSliceX,
      srcSliceY,
      0,
      FRAME_TARGET_HEIGHT - dstSlice,
      dstSlice,
      dstSlice
    );
    outCtx.drawImage(
      workCanvas,
      minX + trimW - srcSliceX,
      minY + trimH - srcSliceY,
      srcSliceX,
      srcSliceY,
      FRAME_TARGET_WIDTH - dstSlice,
      FRAME_TARGET_HEIGHT - dstSlice,
      dstSlice,
      dstSlice
    );

    // Top & Bottom edges
    outCtx.drawImage(
      workCanvas,
      minX + srcSliceX,
      minY,
      srcMidW,
      srcSliceY,
      dstSlice,
      0,
      dstMidW,
      dstSlice
    );
    outCtx.drawImage(
      workCanvas,
      minX + srcSliceX,
      minY + trimH - srcSliceY,
      srcMidW,
      srcSliceY,
      dstSlice,
      FRAME_TARGET_HEIGHT - dstSlice,
      dstMidW,
      dstSlice
    );

    // Left & Right edges
    outCtx.drawImage(
      workCanvas,
      minX,
      minY + srcSliceY,
      srcSliceX,
      srcMidH,
      0,
      dstSlice,
      dstSlice,
      dstMidH
    );
    outCtx.drawImage(
      workCanvas,
      minX + trimW - srcSliceX,
      minY + srcSliceY,
      srcSliceX,
      srcMidH,
      FRAME_TARGET_WIDTH - dstSlice,
      dstSlice,
      dstSlice,
      dstMidH
    );

    // Center area
    outCtx.drawImage(
      workCanvas,
      minX + srcSliceX,
      minY + srcSliceY,
      srcMidW,
      srcMidH,
      dstSlice,
      dstSlice,
      dstMidW,
      dstMidH
    );
  }

  const outputBlob = await canvasToPngBlob(outCanvas);
  if (outputBlob.size > MAX_IMAGE_SIZE_BYTES) {
    throw new Error('حجم صورة نموذج الإطار بعد المعالجة يتجاوز الحد المسموح (5 ميجابايت).');
  }

  return outputBlob;
}

export async function uploadGroupFrameTemplateImage(fileOrBlob: File | Blob): Promise<UploadImageResult> {
  if (!isSupabaseConfigured) {
    throw new Error('لم يتم تهيئة Supabase Storage في البيئة الحالية.');
  }

  const currentFbUser = auth?.currentUser;
  if (!currentFbUser) {
    throw new Error('يجب تسجيل الدخول بحساب مدير لرفع نماذج الإطارات.');
  }

  if (!fileOrBlob || fileOrBlob.size <= 0) {
    throw new Error('ملف الصورة المختار فارغ.');
  }
  if (fileOrBlob.size > MAX_IMAGE_SIZE_BYTES) {
    throw new Error('حجم صورة نموذج الإطار يتجاوز الحد المسموح (5 ميجابايت).');
  }

  const mime = (fileOrBlob.type || '').toLowerCase();
  const extFromName =
    fileOrBlob instanceof File && fileOrBlob.name.includes('.')
      ? fileOrBlob.name.split('.').pop()?.toLowerCase() || ''
      : '';
  const isWebp = mime === 'image/webp' || (!mime && extFromName === 'webp');
  const isPng = mime === 'image/png' || (!mime && extFromName === 'png');

  if (fileOrBlob instanceof File && !isPng && !isWebp) {
    throw new Error('يرجى تمرير صورة نموذج الإطار بصيغة PNG شفافة قبل الرفع.');
  }

  const safeUid = currentFbUser.uid.replace(/[^a-zA-Z0-9_-]/g, '_');
  const ext = isWebp ? 'webp' : 'png';
  const contentType = isWebp ? 'image/webp' : 'image/png';
  const uniqueId =
    typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
      ? crypto.randomUUID()
      : Math.random().toString(36).slice(2, 10);
  const fileName = `${Date.now()}_${uniqueId}.${ext}`;

  const primaryPath = `frame-templates/${safeUid}/${fileName}`;
  const rlsFallbackPath = `${safeUid}/frame-templates/${fileName}`;

  const attemptUpload = async (targetPath: string) =>
    tryUploadWithTimeout('public-assets', targetPath, fileOrBlob, contentType, 20000);

  let usedPath = primaryPath;
  let result = await attemptUpload(primaryPath);

  if (result.error) {
    const errLike = asErrorLike(result.error);
    const errMsg = String(errLike.message || '').toLowerCase();
    const statusCode = Number(errLike.statusCode ?? errLike.status ?? 0);

    if (statusCode === 401 || errMsg.includes('jwt') || errMsg.includes('token') || errMsg.includes('unauthorized')) {
      try {
        await refreshFirebaseIdTokenForSupabase();
        result = await attemptUpload(usedPath);
      } catch {
        // Keep original error if token refresh fails
      }
    }

    const updatedErrMsg = String(asErrorLike(result.error).message || '').toLowerCase();
    if (
      result.error &&
      (statusCode === 403 ||
        updatedErrMsg.includes('row-level security') ||
        updatedErrMsg.includes('violates'))
    ) {
      usedPath = rlsFallbackPath;
      result = await attemptUpload(rlsFallbackPath);
    }
  }

  if (result.error || !result.downloadUrl) {
    throw new Error(formatSupabaseError(result.error, 'فشل رفع صورة نموذج الإطار إلى Supabase Storage.'));
  }

  return {
    downloadUrl: result.downloadUrl,
    storagePath: usedPath,
    bucket: 'public-assets',
  };
}

export async function migrateBase64ImagesToStorage(currentUserId?: string): Promise<{ migratedCount: number; errors: number }> {
  if (!isSupabaseConfigured || !currentUserId || !auth?.currentUser) {
    return { migratedCount: 0, errors: 0 };
  }

  let migratedCount = 0;
  let errors = 0;

  try {
    const { data: userRow } = await supabase
      .from('users')
      .select('id, avatar_url')
      .eq('id', currentUserId)
      .maybeSingle();

    if (userRow?.avatar_url && typeof userRow.avatar_url === 'string' && userRow.avatar_url.startsWith('data:image/')) {
      try {
        const res = await compressAndUploadImage(userRow.avatar_url, currentUserId, undefined, 'public_assets');
        const { error: updErr } = await supabase
          .from('users')
          .update({ avatar_url: res.downloadUrl })
          .eq('id', currentUserId);
        if (!updErr) migratedCount += 1;
        else errors += 1;
      } catch {
        errors += 1;
      }
    }

    const { data: userCards } = await supabase
      .from('cards')
      .select('id, app_icon_url')
      .eq('owner_id', currentUserId);

    if (userCards && Array.isArray(userCards)) {
      for (const c of userCards) {
        if (c.app_icon_url && typeof c.app_icon_url === 'string' && c.app_icon_url.startsWith('data:image/')) {
          try {
            const res = await compressAndUploadImage(c.app_icon_url, currentUserId, undefined, 'public_assets');
            const { error: updErr } = await supabase
              .from('cards')
              .update({ app_icon_url: res.downloadUrl })
              .eq('id', c.id);
            if (!updErr) migratedCount += 1;
            else errors += 1;
          } catch {
            errors += 1;
          }
        }
      }
    }
  } catch (err) {
    console.warn('Base64 image migration warning:', err);
  }

  return { migratedCount, errors };
}