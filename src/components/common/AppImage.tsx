import React, { useEffect, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import {
  X,
  ZoomIn,
  ZoomOut,
  RotateCcw,
  ExternalLink,
  Download,
  ImageOff,
  Loader2,
  Smartphone,
  User,
} from 'lucide-react';
import {
  canTrySignedStorageFallback,
  classifyImagePathType,
  invalidateSignedUrlCache,
  isStorageRelativePath,
  normalizeAppIconStorageValue,
  redactUrlSecrets,
  resolveStorageImageUrlDetailed,
  StorageBucketName,
  StorageSignedFailureCategory,
} from '../../services/imageService';
import { auth } from '../../services/firebase';
import { AppImageDiagnosticInfo, AppImageLoadStatus } from '../../types';

interface AppImageProps {
  src?: string | null;
  alt: string;
  appId?: string;
  imageSource?: string;
  fallbackUrls?: Array<string | null | undefined>;
  onLoadStatusChange?: (diag: AppImageDiagnosticInfo) => void;
  className?: string;
  containerClassName?: string;
  enableLightbox?: boolean;
  fallbackType?: 'app' | 'avatar' | 'proof';
  defaultBucket?: StorageBucketName;
  lazy?: boolean;
  showErrorDiagnostic?: boolean;
  thumbnailSize?: number;
}

// Module-level in-memory cache to make icon rendering instant across views within the same user session
const SIGNED_URL_CACHE_TTL_MS = 45 * 60 * 1000;

interface CachedResolvedUrlEntry {
  url: string;
  expiresAt: number | null;
}

const RESOLVED_URL_CACHE = new Map<string, CachedResolvedUrlEntry>();
const LOADED_IMAGE_CACHE = new Set<string>();
let lastAppImageCacheUid: string | null = null;

function getCurrentAppImageAuthUid(): string {
  try {
    const uid = auth?.currentUser?.uid;
    return typeof uid === 'string' && uid.trim() ? uid.trim() : 'anon';
  } catch {
    return 'anon';
  }
}

function syncAppImageCacheSession(uid: string): void {
  if (lastAppImageCacheUid !== null && lastAppImageCacheUid !== uid) {
    RESOLVED_URL_CACHE.clear();
    LOADED_IMAGE_CACHE.clear();
  }
  lastAppImageCacheUid = uid;
}

export function clearAppImageCaches(): void {
  RESOLVED_URL_CACHE.clear();
  LOADED_IMAGE_CACHE.clear();
  lastAppImageCacheUid = null;
}

function buildResolvedCacheKey(
  candidate: string,
  bucketHint: StorageBucketName,
  authUid: string
): string {
  return `${authUid}::${bucketHint}::${candidate}`;
}

function isSignedStorageUrl(url: string): boolean {
  return url.includes('/storage/v1/object/sign/');
}

function getCachedResolvedUrl(
  candidate: string,
  bucketHint: StorageBucketName,
  authUid: string
): string | undefined {
  if (!candidate) return undefined;
  syncAppImageCacheSession(authUid);
  const key = buildResolvedCacheKey(candidate, bucketHint, authUid);
  const entry = RESOLVED_URL_CACHE.get(key);
  if (!entry) return undefined;
  if (entry.expiresAt !== null && entry.expiresAt <= Date.now()) {
    RESOLVED_URL_CACHE.delete(key);
    LOADED_IMAGE_CACHE.delete(entry.url);
    return undefined;
  }
  return entry.url;
}

function setCachedResolvedUrl(
  candidate: string,
  bucketHint: StorageBucketName,
  authUid: string,
  url: string
): void {
  if (!candidate || !url) return;
  syncAppImageCacheSession(authUid);
  const key = buildResolvedCacheKey(candidate, bucketHint, authUid);
  const expiresAt = isSignedStorageUrl(url) ? Date.now() + SIGNED_URL_CACHE_TTL_MS : null;
  RESOLVED_URL_CACHE.set(key, { url, expiresAt });
}

function deleteCachedResolvedUrl(
  candidate: string,
  bucketHint: StorageBucketName,
  authUid: string,
  brokenUrl?: string
): void {
  if (candidate) {
    const key = buildResolvedCacheKey(candidate, bucketHint, authUid);
    const existing = RESOLVED_URL_CACHE.get(key);
    if (existing?.url) {
      LOADED_IMAGE_CACHE.delete(existing.url);
    }
    RESOLVED_URL_CACHE.delete(key);
    invalidateSignedUrlCache(candidate, bucketHint, authUid);
  }
  if (brokenUrl) {
    LOADED_IMAGE_CACHE.delete(brokenUrl);
  }
}

export const AppImage: React.FC<AppImageProps> = ({
  src,
  alt,
  appId,
  imageSource,
  fallbackUrls,
  onLoadStatusChange,
  className = '',
  containerClassName = '',
  enableLightbox = true,
  fallbackType = 'app',
  defaultBucket,
  lazy = true,
  showErrorDiagnostic = true,
  thumbnailSize,
}) => {
  const bucketHint: StorageBucketName =
    defaultBucket || (fallbackType === 'proof' ? 'proofs' : 'public-assets');
  const currentAuthUid = getCurrentAppImageAuthUid();
  syncAppImageCacheSession(currentAuthUid);

  const containerRef = useRef<HTMLDivElement | null>(null);
  const [inView, setInView] = useState<boolean>(() => {
    if (!lazy) return true;
    if (typeof window === 'undefined' || !('IntersectionObserver' in window)) return true;
    return false;
  });

  const candidateKey = `${currentAuthUid}::${bucketHint}::${src || ''}||${(fallbackUrls || []).filter(Boolean).join('|')}`;
  const candidatesRef = useRef<string[]>([]);
  const [candidateIndex, setCandidateIndex] = useState<number>(0);

  candidatesRef.current = (() => {
    const raw = [src, ...(fallbackUrls || [])];
    const seen = new Set<string>();
    const out: string[] = [];
    for (const item of raw) {
      if (typeof item !== 'string') continue;
      const clean = item.trim();
      if (!clean || seen.has(clean)) continue;
      seen.add(clean);
      out.push(clean);
    }
    return out;
  })();

  const activeCandidate = candidatesRef.current[candidateIndex] || '';

  const initialCached = activeCandidate
    ? getCachedResolvedUrl(activeCandidate, bucketHint, currentAuthUid)
    : undefined;
  const [resolvedUrl, setResolvedUrl] = useState<string>(initialCached || '');
  const [resolving, setResolving] = useState<boolean>(Boolean(activeCandidate) && !initialCached);
  const [loading, setLoading] = useState<boolean>(Boolean(activeCandidate) && (!initialCached || !LOADED_IMAGE_CACHE.has(initialCached)));
  const [error, setError] = useState<boolean>(!activeCandidate);
  const [signedFallbackTried, setSignedFallbackTried] = useState<boolean>(false);
  const [isOpen, setIsOpen] = useState<boolean>(false);
  const [zoomLevel, setZoomLevel] = useState<number>(1);
  const imgRef = useRef<HTMLImageElement | null>(null);
  const isMountedRef = useRef<boolean>(true);
  const resolveGenRef = useRef<number>(0);
  const candidateIndexRef = useRef<number>(candidateIndex);
  candidateIndexRef.current = candidateIndex;
  const errorHandlingRef = useRef<boolean>(false);
  const signedFallbackTriedRef = useRef<boolean>(false);
  const failedUrlsRef = useRef<Set<string>>(new Set());
  const attemptedErrorKeysRef = useRef<Set<string>>(new Set());
  const onLoadStatusChangeRef = useRef(onLoadStatusChange);
  onLoadStatusChangeRef.current = onLoadStatusChange;

  useEffect(() => {
    isMountedRef.current = true;
    return () => {
      isMountedRef.current = false;
    };
  }, []);

  // Viewport intersection observer for true lazy loading
  useEffect(() => {
    if (!lazy || inView) return;
    const el = containerRef.current;
    if (!el) return;

    if (typeof window === 'undefined' || !('IntersectionObserver' in window)) {
      setInView(true);
      return;
    }

    // Immediate viewport check so already-visible slots do not wait behind a spinner
    try {
      const rect = el.getBoundingClientRect();
      const vw = window.innerWidth || document.documentElement.clientWidth || 1200;
      const vh = window.innerHeight || document.documentElement.clientHeight || 800;
      if (
        (rect.width > 0 || rect.height > 0) &&
        rect.bottom >= -250 &&
        rect.top <= vh + 250 &&
        rect.right >= -250 &&
        rect.left <= vw + 250
      ) {
        setInView(true);
        return;
      }
    } catch {
      // Ignore layout measurement issues and fall back to IntersectionObserver
    }

    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (entry.isIntersecting) {
            setInView(true);
            observer.disconnect();
            break;
          }
        }
      },
      { rootMargin: '250px 0px' }
    );

    observer.observe(el);
    return () => {
      observer.disconnect();
    };
  }, [lazy, inView]);

  interface SafeDiagExtra {
    bucket?: StorageBucketName | null;
    signedSuccess?: boolean;
    errorCode?: string;
    failureCategory?: StorageSignedFailureCategory;
    retriedWithTokenRefresh?: boolean;
  }

  const emitDiagnostic = (
    loadStatus: AppImageLoadStatus,
    candidateRaw: string,
    failureReason?: string,
    extra?: SafeDiagExtra
  ) => {
    const diag: AppImageDiagnosticInfo = {
      appId,
      imageSource: imageSource || fallbackType,
      pathType: classifyImagePathType(candidateRaw),
      loadStatus,
      failureReason,
    };
    onLoadStatusChangeRef.current?.(diag);
    if (loadStatus === 'fallback_icon' || loadStatus === 'invalid_url') {
      console.warn('[TestHub Image]', {
        ...diag,
        bucket: extra?.bucket ?? bucketHint,
        signedSuccess: extra?.signedSuccess,
        errorCode: extra?.errorCode,
        failureCategory: extra?.failureCategory,
        retriedWithTokenRefresh: extra?.retriedWithTokenRefresh,
        target: redactUrlSecrets(candidateRaw),
      });
    }
  };

  useEffect(() => {
    candidateIndexRef.current = 0;
    errorHandlingRef.current = false;
    signedFallbackTriedRef.current = false;
    failedUrlsRef.current.clear();
    attemptedErrorKeysRef.current.clear();
    setCandidateIndex(0);
    setSignedFallbackTried(false);
    if (candidatesRef.current.length === 0) {
      setResolvedUrl('');
      setResolving(false);
      setLoading(false);
      setError(true);
    } else {
      setError(false);
    }
  }, [candidateKey]);

  const tryAdvanceCandidate = (
    reason: string,
    fromIndex = candidateIndexRef.current,
    extra?: SafeDiagExtra
  ): boolean => {
    if (!isMountedRef.current) return false;
    const nextIdx = fromIndex + 1;
    errorHandlingRef.current = false;
    signedFallbackTriedRef.current = false;
    setSignedFallbackTried(false);
    setResolvedUrl('');
    if (nextIdx < candidatesRef.current.length) {
      candidateIndexRef.current = nextIdx;
      setCandidateIndex(nextIdx);
      setError(false);
      setLoading(true);
      return true;
    }
    emitDiagnostic('fallback_icon', activeCandidate, reason, extra);
    setLoading(false);
    setError(true);
    return false;
  };

  useEffect(() => {
    let active = true;
    const currentGen = ++resolveGenRef.current;
    errorHandlingRef.current = false;
    signedFallbackTriedRef.current = false;
    setSignedFallbackTried(false);

    if (!activeCandidate) {
      setResolvedUrl('');
      setResolving(false);
      setLoading(false);
      setError(true);
      emitDiagnostic('fallback_icon', '', 'empty_src');
      return;
    }

    // Fast-path: check in-memory cache first (automatically evicts expired signed URLs)
    const cached = getCachedResolvedUrl(activeCandidate, bucketHint, currentAuthUid);
    if (cached) {
      setResolvedUrl(cached);
      setResolving(false);
      setLoading(!LOADED_IMAGE_CACHE.has(cached));
      setError(false);
      return;
    }

    const pathType = classifyImagePathType(activeCandidate);
    const isRemoteAppIconSlot =
      imageSource === 'group_card_preview' ||
      imageSource === 'group_detail_card' ||
      imageSource === 'group_workspace';

    if (
      pathType === 'malformed' ||
      pathType === 'empty' ||
      (isRemoteAppIconSlot && pathType === 'blob_url')
    ) {
      setResolvedUrl('');
      setResolving(false);
      if (candidateIndex + 1 < candidatesRef.current.length) {
        setCandidateIndex((prev) => prev + 1);
      } else {
        setLoading(false);
        setError(true);
        emitDiagnostic('invalid_url', activeCandidate, `rejected_${pathType}`);
      }
      return;
    }

    // Synchronous public URL resolution for public-assets relative paths (avoids async/lazy spinner traps)
    if (
      bucketHint === 'public-assets' &&
      (pathType === 'storage_relative_path' || isStorageRelativePath(activeCandidate)) &&
      !activeCandidate.startsWith('proofs/') &&
      !activeCandidate.startsWith('group-proofs/') &&
      !activeCandidate.startsWith('chat-uploads/')
    ) {
      const publicUrl = normalizeAppIconStorageValue(activeCandidate);
      if (publicUrl && (publicUrl.startsWith('https://') || publicUrl.startsWith('http://'))) {
        setCachedResolvedUrl(activeCandidate, bucketHint, currentAuthUid, publicUrl);
        setResolvedUrl(publicUrl);
        setResolving(false);
        setLoading(!LOADED_IMAGE_CACHE.has(publicUrl));
        setError(false);
        return;
      }
    }

    const needsAsyncResolution =
      pathType === 'storage_relative_path' ||
      (pathType === 'storage_signed_url' && !activeCandidate.includes('token=')) ||
      isStorageRelativePath(activeCandidate) ||
      activeCandidate.startsWith('group-proofs/') ||
      activeCandidate.startsWith('chat-uploads/') ||
      activeCandidate.includes('/storage/v1/object/public/proofs/') ||
      activeCandidate.includes('/storage/v1/object/public/chat-uploads/') ||
      activeCandidate.includes('/storage/v1/object/public/group-proofs/') ||
      activeCandidate.includes('/storage/v1/object/authenticated/proofs/') ||
      activeCandidate.includes('/storage/v1/object/authenticated/chat-uploads/') ||
      activeCandidate.includes('/storage/v1/object/authenticated/group-proofs/') ||
      activeCandidate.includes('/storage/v1/object/authenticated/public-assets/');

    if (!needsAsyncResolution) {
      setCachedResolvedUrl(activeCandidate, bucketHint, currentAuthUid, activeCandidate);
      setResolvedUrl(activeCandidate);
      setResolving(false);
      setLoading(!LOADED_IMAGE_CACHE.has(activeCandidate));
      setError(false);
      return;
    }

    // Wait until element is in or near viewport before firing private storage network requests
    if (lazy && !inView) {
      setResolving(true);
      return;
    }

    setResolving(true);
    setLoading(true);
    setError(false);

    resolveStorageImageUrlDetailed(activeCandidate, bucketHint)
      .then((res) => {
        if (!active || !isMountedRef.current || resolveGenRef.current !== currentGen) return;
        if (res.url) {
          setCachedResolvedUrl(activeCandidate, bucketHint, currentAuthUid, res.url);
          setResolvedUrl(res.url);
          setLoading(!LOADED_IMAGE_CACHE.has(res.url));
          setError(false);
        } else {
          setResolvedUrl('');
          const diagReason = res.errorCode
            ? `${res.failureCategory || 'unknown'}:${res.errorCode}`
            : res.failureReason || 'storage_url_resolution_empty';
          if (candidateIndex + 1 < candidatesRef.current.length) {
            setCandidateIndex((prev) => prev + 1);
          } else {
            setError(true);
            setLoading(false);
            emitDiagnostic('fallback_icon', activeCandidate, diagReason, {
              bucket: res.bucket ?? bucketHint,
              signedSuccess: res.signedSuccess,
              errorCode: res.errorCode,
              failureCategory: res.failureCategory,
              retriedWithTokenRefresh: res.retriedWithTokenRefresh,
            });
          }
        }
      })
      .catch(() => {
        if (!active || resolveGenRef.current !== currentGen) return;
        setResolvedUrl('');
        if (candidateIndex + 1 < candidatesRef.current.length) {
          setCandidateIndex((prev) => prev + 1);
        } else {
          setError(true);
          setLoading(false);
          emitDiagnostic('fallback_icon', activeCandidate, 'storage_url_resolution_error', {
            bucket: bucketHint,
            signedSuccess: false,
          });
        }
      })
      .finally(() => {
        if (active && resolveGenRef.current === currentGen) setResolving(false);
      });

    return () => {
      active = false;
    };
  }, [activeCandidate, candidateIndex, candidateKey, bucketHint, currentAuthUid, imageSource, lazy, inView]);

  const handleImageError = async () => {
    if (!isMountedRef.current || resolving || errorHandlingRef.current) return;

    const currentIndex = candidateIndexRef.current;
    const failedUrl = resolvedUrl;
    const errorKey = `${currentIndex}::${failedUrl}`;
    if (attemptedErrorKeysRef.current.has(errorKey)) return;

    errorHandlingRef.current = true;
    attemptedErrorKeysRef.current.add(errorKey);
    if (failedUrl) {
      failedUrlsRef.current.add(failedUrl);
    }

    // Evict broken resolved URL from both AppImage and imageService caches so it won't be served again
    deleteCachedResolvedUrl(activeCandidate, bucketHint, currentAuthUid, failedUrl);

    const currentGen = resolveGenRef.current;
    const triedSignedBefore = signedFallbackTriedRef.current || signedFallbackTried;
    let lastSignedExtra: SafeDiagExtra | undefined;

    // Automatic Signed URL fallback once per candidate (forces a fresh sign without cache reuse)
    if (
      !triedSignedBefore &&
      canTrySignedStorageFallback(activeCandidate, bucketHint)
    ) {
      signedFallbackTriedRef.current = true;
      setSignedFallbackTried(true);
      setResolving(true);
      setLoading(true);
      try {
        const signedRes = await resolveStorageImageUrlDetailed(activeCandidate, bucketHint, {
          forceSigned: true,
        });
        if (!isMountedRef.current || resolveGenRef.current !== currentGen) return;
        if (
          signedRes.url &&
          signedRes.url !== failedUrl &&
          !failedUrlsRef.current.has(signedRes.url)
        ) {
          setCachedResolvedUrl(activeCandidate, bucketHint, currentAuthUid, signedRes.url);
          setResolvedUrl(signedRes.url);
          setError(false);
          setResolving(false);
          errorHandlingRef.current = false;
          return;
        }
        lastSignedExtra = {
          bucket: signedRes.bucket ?? bucketHint,
          signedSuccess: signedRes.signedSuccess,
          errorCode: signedRes.errorCode,
          failureCategory: signedRes.failureCategory,
          retriedWithTokenRefresh: signedRes.retriedWithTokenRefresh,
        };
      } catch {
        lastSignedExtra = {
          bucket: bucketHint,
          signedSuccess: false,
          failureCategory: 'unknown',
        };
      } finally {
        if (isMountedRef.current && resolveGenRef.current === currentGen) {
          setResolving(false);
        }
      }
    }

    if (!isMountedRef.current || resolveGenRef.current !== currentGen) {
      errorHandlingRef.current = false;
      return;
    }

    const reason = lastSignedExtra?.errorCode
      ? `${lastSignedExtra.failureCategory || 'unknown'}:${lastSignedExtra.errorCode}`
      : triedSignedBefore
        ? 'img_error_after_signed_retry'
        : 'img_load_error';

    tryAdvanceCandidate(reason, currentIndex, lastSignedExtra);
  };

  const currentSrc = resolving || error || !resolvedUrl ? '' : resolvedUrl;
  const shouldLoadEager = !lazy || inView || (Boolean(currentSrc) && isSignedStorageUrl(currentSrc));
  const showLoader = resolving || (Boolean(currentSrc) && loading && shouldLoadEager);
  const hasExplicitSrc = candidatesRef.current.length > 0;

  // Handle cached <img> elements that finish before React attaches handlers and guard against stalled loads
  useEffect(() => {
    const imgEl = imgRef.current;
    if (!imgEl || !resolvedUrl || resolving || error || errorHandlingRef.current) return;

    if (imgEl.complete && imgEl.naturalWidth > 0) {
      LOADED_IMAGE_CACHE.add(resolvedUrl);
      setLoading(false);
      setError(false);
      return;
    }

    // Only treat complete && naturalWidth === 0 as a failure if it persists with an active eager src
    if (imgEl.complete && imgEl.naturalWidth === 0 && imgEl.currentSrc && shouldLoadEager) {
      let cancelled = false;
      const timerId = window.setTimeout(() => {
        if (cancelled || !isMountedRef.current || errorHandlingRef.current) return;
        const el = imgRef.current;
        if (
          el &&
          el === imgEl &&
          el.complete &&
          el.naturalWidth === 0 &&
          el.currentSrc
        ) {
          void handleImageError();
        }
      }, 150);
      return () => {
        cancelled = true;
        clearTimeout(timerId);
      };
    }

    // Watchdog: if an eager image neither loaded nor errored within 10s, recover cleanly instead of spinning forever
    if (loading && shouldLoadEager) {
      let cancelled = false;
      const watchdogId = window.setTimeout(() => {
        if (cancelled || !isMountedRef.current || errorHandlingRef.current) return;
        const el = imgRef.current;
        if (el && el.complete && el.naturalWidth > 0) {
          LOADED_IMAGE_CACHE.add(resolvedUrl);
          setLoading(false);
          setError(false);
          return;
        }
        setLoading(false);
        void handleImageError();
      }, 10000);
      return () => {
        cancelled = true;
        clearTimeout(watchdogId);
      };
    }
  }, [resolvedUrl, resolving, error, loading, shouldLoadEager]);

  const handleZoomIn = (e: React.MouseEvent) => {
    e.stopPropagation();
    setZoomLevel((prev) => Math.min(prev + 0.3, 3));
  };

  const handleZoomOut = (e: React.MouseEvent) => {
    e.stopPropagation();
    setZoomLevel((prev) => Math.max(prev - 0.3, 0.6));
  };

  const handleResetZoom = (e: React.MouseEvent) => {
    e.stopPropagation();
    setZoomLevel(1);
  };

  const handleDownload = (e: React.MouseEvent) => {
    e.stopPropagation();
    if (!currentSrc) return;
    const a = document.createElement('a');
    a.href = currentSrc;
    a.download = `${alt.replace(/\s+/g, '_')}_${Date.now()}.jpg`;
    a.target = '_blank';
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
  };

  const renderFallback = () => {
    const iconColor = error && hasExplicitSrc ? 'text-amber-400/90' : 'text-slate-500';
    return (
      <div
        className={`w-full h-full flex-1 self-stretch flex flex-col items-center justify-center bg-slate-900/90 border border-slate-700/50 rounded-inherit ${iconColor}`}
        title={
          error && hasExplicitSrc
            ? `تعذر تحميل الصورة (${alt})`
            : alt
        }
      >
        {error && hasExplicitSrc ? (
          <ImageOff className="w-4 h-4 shrink-0" />
        ) : fallbackType === 'avatar' ? (
          <User className="w-4 h-4 shrink-0" />
        ) : (
          <Smartphone className="w-4 h-4 shrink-0" />
        )}
      </div>
    );
  };

  return (
    <>
      <div
        ref={containerRef}
        className={`relative overflow-hidden inline-flex items-center justify-center ${containerClassName}`}
        style={thumbnailSize ? { width: thumbnailSize, height: thumbnailSize } : undefined}
      >
        {showLoader && (
          <div className="absolute inset-0 bg-slate-800/60 backdrop-blur-2xs flex items-center justify-center rounded-inherit z-10">
            <Loader2 className="w-4 h-4 text-indigo-400 animate-spin" />
          </div>
        )}

        {currentSrc ? (
          <img
            ref={imgRef}
            src={currentSrc}
            alt={alt}
            width={thumbnailSize}
            height={thumbnailSize}
            loading={shouldLoadEager ? 'eager' : 'lazy'}
            decoding="async"
            onLoad={() => {
              if (currentSrc) LOADED_IMAGE_CACHE.add(currentSrc);
              setLoading(false);
              setError(false);
            }}
            onError={() => {
              if (currentSrc) LOADED_IMAGE_CACHE.delete(currentSrc);
              void handleImageError();
            }}
            onClick={(e) => {
              if (enableLightbox && currentSrc) {
                e.stopPropagation();
                setIsOpen(true);
                setZoomLevel(1);
              }
            }}
            className={`${className} ${enableLightbox ? 'cursor-pointer hover:opacity-95 transition-opacity' : ''}`}
          />
        ) : (
          renderFallback()
        )}

        {showErrorDiagnostic && error && hasExplicitSrc && !resolving && (
          <div
            className="absolute bottom-0.5 right-0.5 z-10 bg-slate-950/90 border border-amber-500/40 p-0.5 rounded-full text-amber-400 pointer-events-none"
            title={`تعذر تحميل الصورة (${alt})`}
          >
            <ImageOff className="w-2.5 h-2.5" />
          </div>
        )}
      </div>

      {/* Lightbox Fullscreen Modal */}
      {isOpen &&
        currentSrc &&
        typeof document !== 'undefined' &&
        createPortal(
          <div
            className="fixed inset-0 z-70 flex items-center justify-center p-3 sm:p-6 bg-slate-950/90 backdrop-blur-md animate-in fade-in"
            onClick={(e) => {
              e.stopPropagation();
              setIsOpen(false);
            }}
            dir="rtl"
          >
            {/* Controls Bar */}
            <div
              className="absolute top-4 left-4 right-4 z-80 flex items-center justify-between pointer-events-auto"
              onClick={(e) => e.stopPropagation()}
            >
              <div className="flex items-center gap-2 bg-slate-900/90 border border-slate-800 p-2 rounded-2xl shadow-xl text-white">
                <span className="text-xs font-bold px-3 text-slate-300 max-w-[200px] truncate">
                  {alt}
                </span>

                <div className="h-4 w-px bg-slate-700 mx-1" />

                <button
                  type="button"
                  onClick={handleZoomIn}
                  className="p-2 rounded-xl hover:bg-slate-800 text-slate-300 hover:text-white transition"
                  title="تكبير الصورة"
                >
                  <ZoomIn className="w-4 h-4" />
                </button>

                <button
                  type="button"
                  onClick={handleZoomOut}
                  className="p-2 rounded-xl hover:bg-slate-800 text-slate-300 hover:text-white transition"
                  title="تصغير الصورة"
                >
                  <ZoomOut className="w-4 h-4" />
                </button>

                <button
                  type="button"
                  onClick={handleResetZoom}
                  className="p-2 rounded-xl hover:bg-slate-800 text-slate-300 hover:text-white transition"
                  title="إعادة الحجم الافتراضي"
                >
                  <RotateCcw className="w-4 h-4" />
                </button>

                <button
                  type="button"
                  onClick={handleDownload}
                  className="p-2 rounded-xl hover:bg-slate-800 text-emerald-400 hover:text-emerald-300 transition"
                  title="تحميل الصورة"
                >
                  <Download className="w-4 h-4" />
                </button>

                <a
                  href={currentSrc}
                  target="_blank"
                  rel="noreferrer"
                  className="p-2 rounded-xl hover:bg-slate-800 text-indigo-400 hover:text-indigo-300 transition"
                  title="فتح الرابط الأصلي"
                >
                  <ExternalLink className="w-4 h-4" />
                </a>
              </div>

              <button
                type="button"
                onClick={() => setIsOpen(false)}
                className="p-3 rounded-2xl bg-slate-900/90 border border-slate-800 text-slate-300 hover:text-white hover:bg-rose-950/80 transition shadow-xl"
              >
                <X className="w-5 h-5" />
              </button>
            </div>

            {/* High-Res View Container */}
            <div
              className="max-w-5xl max-h-[85vh] overflow-auto flex items-center justify-center p-2 transition-transform duration-200"
              onClick={(e) => e.stopPropagation()}
            >
              <img
                src={currentSrc}
                alt={alt}
                loading="lazy"
                decoding="async"
                style={{ transform: `scale(${zoomLevel})` }}
                className="max-w-full max-h-[80vh] rounded-2xl object-contain shadow-2xl border border-slate-800 transition-transform duration-200"
              />
            </div>
          </div>,
          document.body
        )}
    </>
  );
};