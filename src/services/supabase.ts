import { createClient } from '@supabase/supabase-js';
import { auth, firebaseProjectId } from './firebase';
import type { CreateCardDiagnosticError, CreateCardErrorCategory, CreateCardStage } from '../types';

export const supabaseUrl = (import.meta.env.VITE_SUPABASE_URL || '').trim();
export const supabaseAnonKey = (import.meta.env.VITE_SUPABASE_ANON_KEY || '').trim();

export const SUPABASE_REQUEST_TIMEOUT_MS = 15000;

export function checkSupabaseConfigured(): boolean {
  return Boolean(
    supabaseUrl &&
      supabaseAnonKey &&
      !supabaseUrl.includes('placeholder.supabase.co') &&
      !supabaseUrl.includes('your-supabase-project.supabase.co') &&
      !supabaseAnonKey.includes('placeholder-anon-key') &&
      !supabaseAnonKey.includes('your-supabase-anon')
  );
}

export const isSupabaseConfigured = checkSupabaseConfigured();

if (!isSupabaseConfigured) {
  console.warn(
    '[TestHub] متغيرات البيئة VITE_SUPABASE_URL أو VITE_SUPABASE_ANON_KEY غير مضبوطة أو تحتوي على قيم افتراضية. ' +
      'لن تعمل المزامنة السحابية حتى يتم ضبط مفاتيح مشروع Supabase الجديد في ملف .env.local.'
  );
}

function extractBearerToken(headersInit?: HeadersInit): string | null {
  if (!headersInit) return null;
  if (headersInit instanceof Headers) {
    const val = headersInit.get('Authorization') || headersInit.get('authorization');
    return val?.startsWith('Bearer ') ? val.slice(7).trim() : null;
  }
  if (Array.isArray(headersInit)) {
    for (const [k, v] of headersInit) {
      if (k.toLowerCase() === 'authorization' && v.startsWith('Bearer ')) {
        return v.slice(7).trim();
      }
    }
    return null;
  }
  for (const [k, v] of Object.entries(headersInit)) {
    if (k.toLowerCase() === 'authorization' && typeof v === 'string' && v.startsWith('Bearer ')) {
      return v.slice(7).trim();
    }
  }
  return null;
}

export interface ParsedJwtClaims {
  headerAlg?: string;
  exp?: number;
  sub?: string;
  iss?: string;
  aud?: string;
  role?: string;
  email?: string;
  emailVerified?: boolean;
}

export function inspectFirebaseIdTokenClaims(token: string): ParsedJwtClaims | null {
  if (typeof token !== 'string') return null;
  const parts = token.split('.');
  if (parts.length !== 3 || !parts[0] || !parts[1] || !parts[2]) {
    return null;
  }
  try {
    const decodeB64Url = (segment: string) => {
      const padded =
        segment.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((segment.length + 3) % 4);
      const binary = atob(padded);
      const bytes = Uint8Array.from(binary, (c) => c.charCodeAt(0));
      const utf8 = new TextDecoder().decode(bytes);
      return JSON.parse(utf8);
    };
    const header = decodeB64Url(parts[0]);
    const payload = decodeB64Url(parts[1]);
    return {
      headerAlg: typeof header?.alg === 'string' ? header.alg : undefined,
      exp: typeof payload?.exp === 'number' ? payload.exp : undefined,
      sub: typeof payload?.sub === 'string' ? payload.sub : undefined,
      iss: typeof payload?.iss === 'string' ? payload.iss : undefined,
      aud: typeof payload?.aud === 'string' ? payload.aud : undefined,
      role: typeof payload?.role === 'string' ? payload.role.trim() : undefined,
      email: typeof payload?.email === 'string' ? payload.email.trim().toLowerCase() : undefined,
      emailVerified:
        typeof payload?.email_verified === 'boolean'
          ? payload.email_verified
          : typeof payload?.email_verified === 'string'
            ? payload.email_verified.toLowerCase() === 'true'
            : undefined,
    };
  } catch {
    return null;
  }
}

function parseJwtMetadataSafe(token: string): ParsedJwtClaims | null {
  return inspectFirebaseIdTokenClaims(token);
}

export type AuthSyncStage =
  | 'firebase_auth'
  | 'jwt_claims'
  | 'supabase_third_party_auth'
  | 'rpc_sync_user'
  | 'wallet_init';

export const AUTH_SYNC_STAGE_LABELS: Record<AuthSyncStage, string> = {
  firebase_auth: 'مصادقة Firebase Auth',
  jwt_claims: 'التحقق من صلاحيات التوكن (Firebase JWT Claims)',
  supabase_third_party_auth: 'ربط Firebase مع Supabase Third-Party Auth',
  rpc_sync_user: 'مزامنة المستخدم عبر دالة sync_verified_user_profile_atomic',
  wallet_init: 'التحقق من إنشاء محفظة المستخدم (user_wallets)',
};

export class AuthSyncDiagnosticError extends Error {
  public readonly stage: AuthSyncStage;
  public readonly stageLabel: string;
  public readonly code: string;
  public readonly technicalReason: string;

  constructor(params: {
    stage: AuthSyncStage;
    code: string;
    userMessage: string;
    technicalReason?: string;
  }) {
    const stageLabel = AUTH_SYNC_STAGE_LABELS[params.stage];
    const cleanCode = (params.code || 'SYNC_ERROR').trim();
    const cleanMsg = sanitizeDiagnosticText(params.userMessage);
    const cleanReason = sanitizeDiagnosticText(params.technicalReason || '');
    const formatted =
      cleanReason && !cleanMsg.includes(cleanReason)
        ? `[${stageLabel} | ${cleanCode}] ${cleanMsg} (${cleanReason})`
        : `[${stageLabel} | ${cleanCode}] ${cleanMsg}`;
    super(formatted);
    this.name = 'AuthSyncDiagnosticError';
    this.stage = params.stage;
    this.stageLabel = stageLabel;
    this.code = cleanCode;
    this.technicalReason = cleanReason || cleanMsg;
  }
}

export class MissingAuthenticatedRoleClaimError extends AuthSyncDiagnosticError {
  public readonly observedRole?: string;

  constructor(observedRole?: string) {
    const roleDesc = observedRole ? `"${sanitizeDiagnosticText(observedRole)}"` : 'غير موجود';
    super({
      stage: 'jwt_claims',
      code: 'MISSING_AUTHENTICATED_ROLE_CLAIM',
      userMessage:
        `رمز مصادقة Firebase ID Token لا يحتوي على الصلاحية المطلوبة ("role": "authenticated")؛ القيمة الحالية: ${roleDesc}. ` +
        'تم إيقاف المزامنة لأن Supabase سيعامل الطلب كـ anon ويرفض الوصول لجدول المستخدمين. ' +
        'يرجى نشر دوال Firebase Custom Claims وتنفيذ سكريبت التحديث للحسابات الحالية لمشروع testhub-50e79.',
      technicalReason: `Expected JWT claim role="authenticated", received ${roleDesc}`,
    });
    this.name = 'MissingAuthenticatedRoleClaimError';
    this.observedRole = observedRole;
  }
}

export const DEFAULT_CLAIM_RETRY_DELAYS_MS = [0, 700, 1400, 2200] as const;

export interface TokenRoleVerificationUserLike {
  uid: string;
  getIdToken: (forceRefresh?: boolean) => Promise<string>;
  getIdTokenResult?: (forceRefresh?: boolean) => Promise<{ claims?: Record<string, unknown> }>;
}

/**
 * Forces Firebase ID token refresh and verifies that the minted JWT carries
 * `role: "authenticated"` before any Supabase request is attempted.
 * Retries cleanly with bounded backoff to handle async onCreate claim propagation.
 */
export async function verifyFirebaseTokenHasAuthenticatedRole(
  fbUser: TokenRoleVerificationUserLike,
  options?: {
    retryDelaysMs?: readonly number[];
    expectedProjectId?: string;
    reloadUser?: () => Promise<void>;
  }
): Promise<{ token: string; claims: ParsedJwtClaims }> {
  const delays =
    options?.retryDelaysMs && options.retryDelaysMs.length > 0
      ? options.retryDelaysMs
      : DEFAULT_CLAIM_RETRY_DELAYS_MS;
  const expectedProjectId = (options?.expectedProjectId ?? firebaseProjectId ?? '').trim();

  let lastClaims: ParsedJwtClaims | null = null;
  let lastRole: string | undefined = undefined;

  for (let attempt = 0; attempt < delays.length; attempt++) {
    const waitMs = Math.max(0, delays[attempt] ?? 0);
    if (attempt > 0 && waitMs > 0) {
      await new Promise((resolve) => setTimeout(resolve, waitMs));
      if (options?.reloadUser) {
        await options.reloadUser().catch(() => {});
      }
    }

    const token = await fbUser.getIdToken(true);
    if (!token) {
      throw new AuthSyncDiagnosticError({
        stage: 'jwt_claims',
        code: 'EMPTY_FIREBASE_ID_TOKEN',
        userMessage: 'تعذر الحصول على رمز مصادقة Firebase ID Token من الجلسة الحالية.',
      });
    }

    const claims = inspectFirebaseIdTokenClaims(token);
    if (!claims) {
      throw new AuthSyncDiagnosticError({
        stage: 'jwt_claims',
        code: 'INVALID_FIREBASE_JWT_FORMAT',
        userMessage:
          'صيغة Firebase ID Token غير صالحة ولا يمكن التحقق من بيانات الصلاحية (Custom Claims).',
      });
    }

    if (claims.sub && fbUser.uid && claims.sub !== fbUser.uid) {
      throw new AuthSyncDiagnosticError({
        stage: 'jwt_claims',
        code: 'TOKEN_UID_MISMATCH',
        userMessage: 'معرّف المستخدم داخل Firebase ID Token لا يطابق الجلسة النشطة.',
      });
    }

    if (expectedProjectId && claims.aud && claims.aud !== expectedProjectId) {
      throw new AuthSyncDiagnosticError({
        stage: 'jwt_claims',
        code: 'TOKEN_PROJECT_MISMATCH',
        userMessage: `رمز المصادقة صادر لمشروع Firebase (${claims.aud}) بدلاً من المشروع المطلوب (${expectedProjectId}).`,
      });
    }

    let resolvedRole = claims.role;
    if (!resolvedRole && typeof fbUser.getIdTokenResult === 'function') {
      try {
        const res = await fbUser.getIdTokenResult(false);
        const rawRole = res?.claims?.role;
        if (typeof rawRole === 'string' && rawRole.trim()) {
          resolvedRole = rawRole.trim();
        }
      } catch {
        // Ignore optional getIdTokenResult failures when JWT payload was already inspected
      }
    }

    lastClaims = { ...claims, role: resolvedRole };
    lastRole = resolvedRole;

    if (resolvedRole === 'authenticated') {
      return { token, claims: lastClaims };
    }
  }

  throw new MissingAuthenticatedRoleClaimError(lastRole ?? lastClaims?.role);
}

export async function getValidatedFirebaseIdToken(forceRefresh = false): Promise<string | null> {
  const current = auth?.currentUser;
  if (!current) return null;

  try {
    let token = await current.getIdToken(forceRefresh);
    let claims = token ? parseJwtMetadataSafe(token) : null;

    if (!claims) {
      token = await current.getIdToken(true);
      claims = token ? parseJwtMetadataSafe(token) : null;
    }

    if (!claims) {
      throw new Error('Firebase ID Token format is invalid.');
    }

    const nowSec = Math.floor(Date.now() / 1000);
    if (!forceRefresh && claims.exp !== undefined && claims.exp <= nowSec + 45) {
      token = await current.getIdToken(true);
      claims = token ? parseJwtMetadataSafe(token) : null;
      if (!claims) {
        throw new Error('Refreshed Firebase ID Token format is invalid.');
      }
    }

    if (claims.sub && claims.sub !== current.uid) {
      throw new Error('Firebase ID Token subject mismatch.');
    }

    return token;
  } catch (err) {
    throw new Error(
      err instanceof Error
        ? `تعذر الحصول على رمز المصادقة (Firebase ID Token): ${sanitizeDiagnosticText(err.message)}`
        : 'تعذر الحصول على رمز المصادقة (Firebase ID Token). يرجى تسجيل الدخول مجدداً.'
    );
  }
}

export async function refreshFirebaseIdTokenForSupabase(): Promise<string> {
  const current = auth?.currentUser;
  if (!current?.uid) {
    throw new Error('Firebase authentication required');
  }
  const token = await getValidatedFirebaseIdToken(true);
  if (!token) {
    throw new Error('Firebase authentication required');
  }
  return token;
}

const JWT_REJECTION_PATTERN =
  /pgrst301|pgrst302|jwserror|jwsinvalidsignature|no suitable key|wrong key type|invalid jwt|invalidjwt|signature verification failed|bad_jwt|could not verify jwt|header parameter value not allowed|"alg" \(algorithm\)|alg.*not allowed/i;

const THIRD_PARTY_AUTH_PATTERN =
  /header parameter value not allowed|"alg" \(algorithm\)|algorithm.*not allowed|no suitable key|wrong key type|jwks|could not verify jwt/i;

async function fetchWithTimeout(
  input: RequestInfo | URL,
  init?: RequestInit
): Promise<Response> {
  if (typeof navigator !== 'undefined' && navigator.onLine === false) {
    throw new Error('لا يوجد اتصال بالإنترنت حالياً. يرجى التحقق من الشبكة والمحاولة مجدداً.');
  }

  const method = (init?.method || 'GET').toUpperCase();
  const canRetryNetwork = method === 'GET' || method === 'HEAD';
  const maxAttempts = canRetryNetwork ? 2 : 1;

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    const controller = new AbortController();
    const existingSignal = init?.signal;

    const onAbort = () => controller.abort();
    if (existingSignal) {
      if (existingSignal.aborted) {
        controller.abort();
      } else {
        existingSignal.addEventListener('abort', onAbort, { once: true });
      }
    }

    const timeoutId = setTimeout(() => {
      controller.abort();
    }, SUPABASE_REQUEST_TIMEOUT_MS);

    try {
      const response = await fetch(input, {
        ...init,
        signal: controller.signal,
      });

      // If Supabase rejected an expired Firebase JWT while a Firebase user is signed in,
      // attempt at most ONE forced Firebase token refresh. Never fall back to the anon key.
      if (
        (response.status === 401 || response.status === 400 || response.status === 403) &&
        auth?.currentUser &&
        !(init?.body instanceof ReadableStream)
      ) {
        const sentBearer = extractBearerToken(init?.headers);
        if (sentBearer && sentBearer !== supabaseAnonKey) {
          const bodyText = await response.clone().text().catch(() => '');
          if (JWT_REJECTION_PATTERN.test(bodyText)) {
            try {
              const refreshedToken = await getValidatedFirebaseIdToken(true);
              if (refreshedToken && refreshedToken !== sentBearer) {
                const retryHeaders = new Headers(init?.headers);
                retryHeaders.set('Authorization', `Bearer ${refreshedToken}`);
                return await fetch(input, {
                  ...init,
                  headers: retryHeaders,
                  signal: controller.signal,
                });
              }
            } catch {
              // Fall through and return the original 401/403 response
            }
          }
        }
      }

      return response;
    } catch (err: any) {
      const isCallerAborted = Boolean(existingSignal?.aborted);
      if (err?.name === 'AbortError') {
        if (isCallerAborted || attempt >= maxAttempts) {
          throw new Error('انتهت مهلة الاتصال بالخادم (Timeout). يرجى المحاولة مرة أخرى.');
        }
      } else {
        const msg = String(err?.message || '').toLowerCase();
        const isNetworkBlip =
          msg.includes('failed to fetch') ||
          msg.includes('networkerror') ||
          msg.includes('network request failed');
        if (!isNetworkBlip || attempt >= maxAttempts || (typeof navigator !== 'undefined' && navigator.onLine === false)) {
          throw err;
        }
      }
      await new Promise((resolve) => setTimeout(resolve, 450));
    } finally {
      clearTimeout(timeoutId);
      if (existingSignal) {
        existingSignal.removeEventListener('abort', onAbort);
      }
    }
  }

  throw new Error('تعذر الاتصال بالخادم السحابي. يرجى التحقق من اتصال الإنترنت وإعدادات Supabase.');
}

// Create a single supabase client that forwards verified Firebase ID tokens to Supabase.
// Authenticated users MUST use their Firebase ID token (never downgraded to anon key).
export const supabase = createClient(
  supabaseUrl || 'https://placeholder.supabase.co',
  supabaseAnonKey || 'placeholder-anon-key',
  {
    auth: {
      persistSession: false,
      autoRefreshToken: false,
      detectSessionInUrl: false,
    },
    accessToken: () => getValidatedFirebaseIdToken(false),
    global: {
      fetch: fetchWithTimeout,
    },
  }
);

let lastRealtimeAuthUid: string | null = null;
let lastRealtimeAuthToken: string | null = null;
let resolvedSessionIdentity: { fbUid: string; dbUserId: string } | null = null;

export function setResolvedSessionIdentity(fbUid: string, dbUserId: string): void {
  const cleanFb = (fbUid || '').trim();
  const cleanDb = (dbUserId || '').trim();
  if (!cleanFb || !cleanDb) return;
  resolvedSessionIdentity = { fbUid: cleanFb, dbUserId: cleanDb };
}

export function clearResolvedSessionIdentity(): void {
  resolvedSessionIdentity = null;
}

export function hasResolvedSessionIdentityFor(fbUid?: string | null): boolean {
  const activeFbUid = (fbUid ?? auth?.currentUser?.uid ?? '').trim();
  if (!activeFbUid) return false;
  return Boolean(resolvedSessionIdentity && resolvedSessionIdentity.fbUid === activeFbUid);
}

export function getEffectiveSessionUserId(fallbackFbUid?: string | null): string | null {
  const activeFbUid = (fallbackFbUid ?? auth?.currentUser?.uid ?? '').trim();
  if (!activeFbUid) return null;
  if (resolvedSessionIdentity && resolvedSessionIdentity.fbUid === activeFbUid) {
    return resolvedSessionIdentity.dbUserId;
  }
  return activeFbUid;
}

export function isCurrentEffectiveUserId(targetUserId?: string | null): boolean {
  const cleanTarget = (targetUserId || '').trim();
  const activeFbUid = (auth?.currentUser?.uid || '').trim();
  if (!cleanTarget || !activeFbUid) return false;
  if (cleanTarget === activeFbUid) return true;
  return Boolean(
    resolvedSessionIdentity &&
      resolvedSessionIdentity.fbUid === activeFbUid &&
      resolvedSessionIdentity.dbUserId === cleanTarget
  );
}

/**
 * Synchronizes the verified Firebase ID token with Supabase Realtime WebSocket
 * using the installed @supabase/supabase-js v2.119.0 `realtime.setAuth()` API.
 * Clears auth immediately when logged out or unverified so stale user tokens never persist.
 */
export async function syncSupabaseRealtimeAuth(options?: {
  forceRefresh?: boolean;
  clear?: boolean;
  expectedUid?: string;
}): Promise<{ authenticated: boolean; uid: string | null; reason?: string }> {
  if (!isSupabaseConfigured) {
    return { authenticated: false, uid: null, reason: 'supabase_not_configured' };
  }

  const current = auth?.currentUser;
  if (
    options?.clear ||
    !current ||
    !current.uid ||
    !current.emailVerified ||
    (options?.expectedUid && current.uid !== options.expectedUid)
  ) {
    if (lastRealtimeAuthToken !== null || lastRealtimeAuthUid !== null) {
      lastRealtimeAuthUid = null;
      lastRealtimeAuthToken = null;
      try {
        await supabase.realtime.setAuth(null);
      } catch (err) {
        console.warn('[TestHub Realtime Auth] Failed to clear realtime auth:', sanitizeDiagnosticText(String(err || '')));
      }
    }
    return { authenticated: false, uid: null, reason: 'no_verified_firebase_user' };
  }

  try {
    const token = await getValidatedFirebaseIdToken(Boolean(options?.forceRefresh));
    if (!token) {
      await supabase.realtime.setAuth(null);
      lastRealtimeAuthUid = null;
      lastRealtimeAuthToken = null;
      return { authenticated: false, uid: null, reason: 'empty_firebase_token' };
    }

    const claims = parseJwtMetadataSafe(token);
    if (claims?.sub && claims.sub !== current.uid) {
      return { authenticated: false, uid: null, reason: 'uid_mismatch' };
    }
    if (!claims || claims.role !== 'authenticated') {
      if (lastRealtimeAuthToken !== null || lastRealtimeAuthUid !== null) {
        lastRealtimeAuthUid = null;
        lastRealtimeAuthToken = null;
        await supabase.realtime.setAuth(null).catch(() => {});
      }
      return { authenticated: false, uid: current.uid, reason: 'missing_authenticated_role_claim' };
    }

    if (lastRealtimeAuthUid !== current.uid || lastRealtimeAuthToken !== token) {
      lastRealtimeAuthUid = current.uid;
      lastRealtimeAuthToken = token;
      await supabase.realtime.setAuth(token);
    }

    return { authenticated: true, uid: current.uid };
  } catch (err) {
    const safeMsg = sanitizeDiagnosticText(err instanceof Error ? err.message : String(err || ''));
    console.warn('[TestHub Realtime Auth] Token sync failed:', safeMsg);
    return { authenticated: false, uid: current.uid, reason: safeMsg || 'token_sync_error' };
  }
}

export const CREATE_CARD_STAGE_LABELS: Record<CreateCardStage, string> = {
  validation: 'التحقق من البيانات',
  image_processing: 'تجهيز الصورة',
  image_upload: 'رفع الصورة إلى Supabase Storage',
  card_publish: 'نشر البطاقة عبر الخادم',
  wallet_bonus: 'إضافة مكافأة النجوم للمحفظة',
  completed: 'اكتمال النشر',
};

export class CreateCardDiagnosticException extends Error {
  public readonly diagnostic: CreateCardDiagnosticError;

  constructor(diagnostic: CreateCardDiagnosticError) {
    super(diagnostic.userMessage);
    this.name = 'CreateCardDiagnosticException';
    this.diagnostic = diagnostic;
  }
}

export class IdentityConflictError extends Error {
  public readonly code = 'IDENTITY_EMAIL_CONFLICT';
  public readonly email?: string;

  constructor(email?: string, customMessage?: string) {
    const cleanEmail = (email || '').trim();
    const defaultMsg = cleanEmail
      ? `تعارض في هوية الحساب: البريد الإلكتروني (${cleanEmail}) مسجل مسبقاً في قاعدة البيانات بمعرّف حساب (Firebase UID) مختلف. تم إيقاف المزامنة لحماية بيانات الحساب الأصلي وعدم نقل الملكية تلقائياً؛ يرجى تسجيل الدخول بالحساب الأصلي المرتبط بهذا البريد أو التواصل مع الإدارة.`
      : 'تعارض في هوية الحساب: هذا البريد الإلكتروني مسجل مسبقاً في قاعدة البيانات بمعرّف حساب (Firebase UID) مختلف. تم إيقاف المزامنة لحماية بيانات الحساب الأصلي وعدم نقل الملكية تلقائياً.';
    super(customMessage || defaultMsg);
    this.name = 'IdentityConflictError';
    this.email = cleanEmail || undefined;
  }
}

export function isIdentityConflictError(error: unknown): boolean {
  if (!error) return false;
  if (error instanceof IdentityConflictError) return true;
  const obj = typeof error === 'object' ? (error as Record<string, unknown>) : null;
  const code = String(obj?.code || '').trim();
  const msg = String(
    (obj?.message ?? (error instanceof Error ? error.message : error)) || ''
  ).toLowerCase();
  const details = String(obj?.details || '').toLowerCase();
  const combined = `${msg} ${details}`;
  if (code === 'IDENTITY_EMAIL_CONFLICT') return true;
  if (combined.includes('identity_email_conflict')) return true;
  if (combined.includes('idx_users_email_unique')) return true;
  if (code === '23505' && combined.includes('email') && combined.includes('users')) return true;
  return false;
}

export function sanitizeDiagnosticText(input: string): string {
  return String(input || '')
    .replace(/Bearer\s+[A-Za-z0-9\-._~+/]+=*/gi, 'Bearer [REDACTED]')
    .replace(/sb_(?:secret|publishable)_[A-Za-z0-9_-]+/gi, '[SUPABASE_KEY_REDACTED]')
    .replace(/apikey=[^&\s]+/gi, 'apikey=[REDACTED]')
    .replace(/eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]*/g, '[JWT_REDACTED]')
    .trim();
}

export function classifyCreateCardError(
  error: any,
  context?: { stage?: CreateCardStage; durationMs?: number }
): CreateCardDiagnosticError {
  if (error instanceof CreateCardDiagnosticException) {
    return error.diagnostic;
  }

  const stage: CreateCardStage = context?.stage || 'card_publish';
  const stageLabel = CREATE_CARD_STAGE_LABELS[stage];
  const timestamp = new Date().toISOString();
  const durationMs = context?.durationMs;

  const code = String(error?.code || error?.statusCode || error?.status || '').trim();
  const status = Number(error?.statusCode || error?.status || 0);
  const rawMessage = sanitizeDiagnosticText(
    String(error?.message || error?.error_description || error?.details || '')
  );
  const hint = sanitizeDiagnosticText(String(error?.hint || ''));
  const combined = `${rawMessage} ${hint}`.trim();
  const lower = combined.toLowerCase();

  const build = (
    category: CreateCardErrorCategory,
    userMessage: string,
    recommendedAction: string,
    overrideCode?: string
  ): CreateCardDiagnosticError => ({
    category,
    stage,
    stageLabel,
    userMessage,
    technicalReason: combined || 'غير متوفر من الخادم',
    recommendedAction,
    errorCode: overrideCode || code || (status ? String(status) : undefined),
    timestamp,
    durationMs,
  });

  if (typeof navigator !== 'undefined' && navigator.onLine === false || lower === 'offline') {
    return build(
      'network_timeout',
      'انقطع الاتصال بالإنترنت أثناء تنفيذ العملية.',
      'تأكد من اتصال الإنترنت ثم اضغط إعادة المحاولة الآمنة.',
      'OFFLINE'
    );
  }

  if (
    lower.includes('firebase authentication required') ||
    lower.includes('firebase id token') ||
    lower.includes('حساب firebase')
  ) {
    return build(
      'firebase_auth_required',
      'تعذر المصادقة عبر Firebase Authentication.',
      'تأكد من تسجيل الدخول بحساب Firebase مفعّل بالبريد الإلكتروني ثم أعد المحاولة.',
      'FIREBASE_AUTH_REQUIRED'
    );
  }

  if (THIRD_PARTY_AUTH_PATTERN.test(combined)) {
    const projectHint = firebaseProjectId ? ` (${firebaseProjectId})` : '';
    return build(
      'supabase_third_party_auth_error',
      'رفض خادم Supabase التحقق من رمز Firebase (Third-Party Auth / خوارزمية RS256 غير مفعّلة).',
      `فعّل Firebase Third-Party Auth في لوحة تحكم Supabase بمعرف مشروع Firebase${projectHint}.`,
      code || 'SUPABASE_THIRD_PARTY_AUTH_REQUIRED'
    );
  }

  if (
    code === 'PGRST301' ||
    code === 'PGRST302' ||
    lower.includes('jwserror') ||
    lower.includes('jwsinvalidsignature') ||
    lower.includes('invalid jwt') ||
    lower.includes('invalidjwt') ||
    lower.includes('jwt expired') ||
    lower.includes('bad_jwt')
  ) {
    return build(
      'jwt_invalid',
      'رمز المصادقة (JWT) منتهي الصلاحية أو غير صالح في Supabase.',
      'سجّل الخروج ثم أعد تسجيل الدخول لتحديث رمز الجلسة والمحاولة مجدداً.',
      code || 'JWT_INVALID'
    );
  }

  if (isIdentityConflictError(error)) {
    return build(
      'identity_conflict',
      'تعارض في هوية الحساب: البريد الإلكتروني مسجل مسبقاً بمعرّف Firebase UID مختلف في قاعدة البيانات.',
      'سجّل الخروج وأعد تسجيل الدخول بالحساب الأصلي المرتبط بهذا البريد أو تواصل مع الإدارة لحل تعارض الهوية قبل نشر أي تطبيق.',
      'IDENTITY_EMAIL_CONFLICT'
    );
  }

  if (lower.includes('user profile not registered in database')) {
    return build(
      'auth_expired',
      'لم تكتمل مزامنة ملف الحساب في قاعدة البيانات بعد.',
      'سجّل الخروج ثم أعد تسجيل الدخول لإتمام مزامنة الحساب قبل نشر التطبيق.',
      'USER_PROFILE_NOT_SYNCED'
    );
  }

  if (lower.includes('account frozen') || lower.includes('مجمد')) {
    return build(
      'account_frozen',
      rawMessage || 'حسابك مجمد حالياً بسبب تجاوز الحد الأقصى للمخالفات.',
      'تواصل مع الإدارة لمراجعة المخالفات وفك تجميد الحساب.',
      'ACCOUNT_FROZEN'
    );
  }

  if (stage === 'image_processing') {
    if (lower.includes('5 ميجابايت') || lower.includes('فارغ') || lower.includes('حجم')) {
      return build(
        'invalid_image_size',
        rawMessage || 'حجم الصورة غير مسموح به (الحد الأقصى 5 ميجابايت).',
        'اختر صورة بحجم أقل من 5 ميجابايت ثم أعد المحاولة.',
        'INVALID_IMAGE_SIZE'
      );
    }
    if (lower.includes('صيغة') || lower.includes('مدعوم') || lower.includes('mime') || lower.includes('webp') || lower.includes('png')) {
      return build(
        'invalid_image_type',
        rawMessage || 'صيغة الملف غير مدعومة.',
        'استخدم صورة بصيغة PNG أو JPEG أو WebP فقط.',
        'INVALID_IMAGE_TYPE'
      );
    }
    return build(
      'image_processing_failed',
      rawMessage || 'تعذر تجهيز أو ضغط أيقونة التطبيق.',
      'جرّب اختيار صورة أخرى سليمة بصيغة PNG أو JPEG أو WebP.',
      'IMAGE_PROCESSING_FAILED'
    );
  }

  if (stage === 'image_upload') {
    if (lower.includes('bucket not found') || lower.includes('no such bucket') || (lower.includes('حاوية') && lower.includes('غير موجودة'))) {
      return build(
        'storage_bucket_missing',
        'حاوية تخزين أيقونات التطبيقات (public-assets) غير موجودة في Supabase Storage.',
        'تأكد من تشغيل ترحيلات Supabase لإنشاء الحاوية public-assets.',
        code || 'STORAGE_BUCKET_MISSING'
      );
    }
    if (lower.includes('exceeded the maximum allowed size') || lower.includes('payload too large') || status === 413) {
      return build(
        'invalid_image_size',
        'تجاوزت الصورة الحد الأقصى المسموح به في حاوية التخزين (5 ميجابايت).',
        'اختر صورة أصغر حجماً ثم أعد المحاولة.',
        '413'
      );
    }
    if (lower.includes('mime type') && lower.includes('not supported')) {
      return build(
        'invalid_image_type',
        'رفضت حاوية Storage صيغة الملف لأنها غير مسموحة.',
        'استخدم صورة بصيغة PNG أو JPEG أو WebP.',
        'UNSUPPORTED_MIME_TYPE'
      );
    }
    if (
      code === '42501' ||
      status === 401 ||
      status === 403 ||
      lower.includes('row-level security') ||
      lower.includes('permission') ||
      lower.includes('unauthorized') ||
      lower.includes('accessdenied') ||
      lower.includes('policy')
    ) {
      return build(
        'storage_permission_denied',
        'رفضت سياسة أمان Supabase Storage صلاحية رفع الأيقونة إلى public-assets.',
        'تأكد من تسجيل الدخول بحساب مفعّل غير مجمد.',
        code || String(status || '403')
      );
    }
    if (lower.includes('timeout') || lower.includes('مهلة') || lower.includes('aborterror')) {
      return build(
        'network_timeout',
        'انتهت مهلة رفع الأيقونة إلى Supabase Storage بسبب بطء الاتصال أو انقطاعه.',
        'أعد المحاولة عند استقرار الشبكة أو اختر صورة أصغر حجماً.',
        'STORAGE_TIMEOUT'
      );
    }
    return build(
      'image_upload_failed',
      rawMessage || 'فشل رفع أيقونة التطبيق إلى Supabase Storage.',
      'تحقق من الاتصال بالإنترنت ثم أعد المحاولة.',
      code || 'IMAGE_UPLOAD_FAILED'
    );
  }

  if (
    lower.includes('aborterror') ||
    lower.includes('timeout') ||
    lower.includes('مهلة') ||
    lower.includes('failed to fetch') ||
    lower.includes('networkerror') ||
    lower.includes('network request failed')
  ) {
    return build(
      'network_timeout',
      'انتهت مهلة الاتصال أو انقطعت الشبكة أثناء التواصل مع خادم Supabase.',
      'اضغط «إعادة المحاولة الآمنة»؛ سيستخدم النظام نفس معرّف البطاقة لمنع التكرار.',
      code || 'NETWORK_TIMEOUT'
    );
  }

  if (code === 'PGRST202' || code === '42883' || lower.includes('could not find the function')) {
    return build(
      'missing_rpc',
      'دالة الخادم publish_individual_card_atomic غير موجودة في قاعدة بيانات Supabase أو لم يُحدَّث Schema Cache بعد.',
      'تأكد من تشغيل ترحيل 017_testhub_individual_star_system.sql في Supabase SQL Editor.',
      code || 'PGRST202'
    );
  }

  if (code === 'PGRST002' || (lower.includes('schema cache') && !lower.includes('column'))) {
    return build(
      'schema_cache_stale',
      'ذاكرة PostgREST Schema Cache قديمة أو قيد التحديث في Supabase.',
      "شغّل NOTIFY pgrst, 'reload schema'; في Supabase SQL Editor ثم أعد المحاولة.",
      code || 'PGRST002'
    );
  }

  if (
    code === '42501' ||
    status === 403 ||
    lower.includes('row-level security') ||
    lower.includes('permission denied') ||
    lower.includes('restricted or banned') ||
    lower.includes('forbidden: account is restricted')
  ) {
    return build(
      'rls_denied',
      'تم رفض العملية وفق سياسات الأمان أو تقييد الحساب.',
      'تأكد من أن الحساب مفعّل وغير مقيد أو مجمد.',
      code || '42501'
    );
  }

  if (
    code === '42P01' ||
    code === 'PGRST205' ||
    code === 'PGRST204' ||
    code === '42703' ||
    lower.includes('column') ||
    lower.includes('relation')
  ) {
    return build(
      'card_creation_failed',
      'تعذر حفظ البطاقة لوجود نقص في أعمدة أو جداول قاعدة البيانات في Supabase.',
      'تأكد من تشغيل ترحيل 017_testhub_individual_star_system.sql في Supabase SQL Editor.',
      code || 'SCHEMA_MISMATCH'
    );
  }

  return build(
    'card_creation_failed',
    rawMessage || 'تعذر إتمام نشر بطاقة التطبيق في قاعدة البيانات.',
    'راجع السبب التقني أدناه ثم اضغط إعادة المحاولة الآمنة.',
    code || undefined
  );
}

export function formatSupabaseError(error: any, fallbackMessage: string): string {
  if (!error) return fallbackMessage;
  if (error instanceof AuthSyncDiagnosticError) {
    return error.message;
  }

  if (typeof navigator !== 'undefined' && navigator.onLine === false) {
    return 'انقطع الاتصال بالإنترنت. يرجى التحقق من الشبكة والمحاولة مرة أخرى.';
  }

  const code = String(error?.code || error?.statusCode || error?.status || '').trim();
  const status = Number(error?.statusCode || error?.status || 0);
  const rawMessage = sanitizeDiagnosticText(
    String(error?.message || error?.error_description || error?.details || '')
  );
  const lower = rawMessage.toLowerCase();

  if (
    lower.includes('auth_role_not_authenticated') ||
    lower.includes('invalid_jwt_role_claim')
  ) {
    return rawMessage;
  }
  if (lower.includes('aborterror') || lower.includes('timeout') || lower.includes('مهلة')) {
    return `انتهت مهلة الاتصال بقاعدة البيانات. يرجى المحاولة مجدداً.${code ? ` [${code}]` : ''}`;
  }
  if (lower.includes('failed to fetch') || lower.includes('networkerror') || lower.includes('network')) {
    return `تعذر الاتصال بالخادم السحابي. يرجى التحقق من اتصال الإنترنت وإعدادات Supabase.${rawMessage ? ` (${rawMessage})` : ''}`;
  }
  if (
    lower.includes('firebase authentication required') ||
    lower.includes('firebase id token') ||
    lower.includes('حساب firebase')
  ) {
    return `تعذر التحقق من حساب Firebase Authentication. يرجى تسجيل الدخول بحساب مفعّل والمحاولة مجدداً.${rawMessage ? ` (${rawMessage})` : ''}`;
  }
  if (THIRD_PARTY_AUTH_PATTERN.test(rawMessage)) {
    const projectHint = firebaseProjectId ? ` (${firebaseProjectId})` : '';
    return `رفض Supabase التحقق من رمز Firebase (Third-Party Auth / RS256 غير مفعّل). فعّل موفّر Firebase في Supabase Dashboard بمعرف المشروع${projectHint}.${code ? ` [${code}]` : ''}${rawMessage ? ` — ${rawMessage}` : ''}`;
  }
  if (
    code === 'PGRST301' ||
    code === 'PGRST302' ||
    lower.includes('jwserror') ||
    lower.includes('jwsinvalidsignature') ||
    lower.includes('invalid jwt') ||
    lower.includes('invalidjwt') ||
    lower.includes('jwt expired') ||
    lower.includes('bad_jwt')
  ) {
    return `انتهت صلاحية رمز المصادقة (JWT) أو تعذر التحقق منه في Supabase [${code || 'JWT_ERROR'}]. يرجى تسجيل الخروج ثم إعادة الدخول.${rawMessage ? ` — ${rawMessage}` : ''}`;
  }
  if (lower.includes('account frozen') || lower.includes('مجمد')) {
    return rawMessage || 'حسابك مجمد حالياً بسبب تجاوز الحد الأقصى للمخالفات. تواصل مع الإدارة.';
  }
  if (lower.includes('self-testing forbidden')) {
    return 'لا يمكنك اختبار تطبيقك الشخصي. اختر تطبيقاً لمطور آخر.';
  }
  if (lower.includes('duplicate screenshot rejected')) {
    return 'لا يمكن إعادة استخدام نفس صورة الإثبات أكثر من مرة في نفس المهمة. التقط لقطة شاشة جديدة لليوم.';
  }
  if (lower.includes('download proof required')) {
    return 'يجب اعتماد إثبات التحميل الأول أولاً قبل رفع الإثبات اليومي.';
  }
  if (lower.includes('sequential guard')) {
    return rawMessage;
  }
  if (lower.includes('rejection reason required')) {
    return 'يجب كتابة سبب الرفض بوضوح عند رفض الإثبات.';
  }
  if (lower.includes('daily proof already submitted')) {
    return 'تم رفع الإثبات اليومي لهذا التطبيق اليوم (بتوقيت UTC) بالفعل.';
  }
  if (lower.includes('bucket not found') || lower.includes('no such bucket')) {
    return 'حاوية التخزين المطلوبة غير موجودة في Supabase Storage.';
  }
  if (lower.includes('exceeded the maximum allowed size') || lower.includes('payload too large') || status === 413) {
    return 'تجاوز حجم الصورة الحد الأقصى المسموح به (5 ميجابايت).';
  }
  if (lower.includes('mime type') && lower.includes('not supported')) {
    return 'نوع الملف غير مدعوم في حاوية التخزين (المسموح: PNG و JPEG و WebP).';
  }
  if (
    rawMessage.includes('CALLER_NOT_FOUND') ||
    rawMessage.includes('CALLER_NOT_ADMIN') ||
    rawMessage.includes('CALLER_BANNED') ||
    rawMessage.includes('CALLER_UNVERIFIED') ||
    rawMessage.includes('CALLER_INSUFFICIENT_PERMISSION') ||
    lower.includes('origin not allowed')
  ) {
    return rawMessage;
  }
  if (
    code === '42501' ||
    status === 403 ||
    lower.includes('row-level security') ||
    lower.includes('permission denied') ||
    lower.includes('accessdenied')
  ) {
    return (
      'تم رفض العملية وفق سياسات الأمان (RLS / Storage Policy)' +
      (rawMessage ? `: ${rawMessage}` : '.')
    );
  }
  if (isIdentityConflictError(error)) {
    return error instanceof IdentityConflictError
      ? error.message
      : 'تعارض في هوية الحساب: البريد الإلكتروني مسجل مسبقاً بمعرّف حساب (Firebase UID) مختلف. تم إيقاف العملية لحماية بيانات الحساب الأصلي وعدم نقل الملكية تلقائياً.';
  }
  if (lower.includes('user profile not registered in database')) {
    return 'تعذر إتمام العملية لأن سجل الحساب غير متزامن بعد مع قاعدة البيانات. يرجى تسجيل الخروج وإعادة الدخول.';
  }
  if (code === '23505' || lower.includes('duplicate key') || lower.includes('already exists')) {
    return 'هذا السجل موجود مسبقاً ولا يمكن تكراره.';
  }
  if (code === '23503' || lower.includes('foreign key')) {
    return 'تعذر إتمام العملية لارتباطها بسجل غير موجود أو تم حذفه.';
  }
  if (
    code === 'PGRST202' ||
    code === '42883' ||
    lower.includes('could not find the function')
  ) {
    return (
      'دالة الخادم المطلوبة في قاعدة بيانات Supabase غير موجودة أو لم يتم تحديث schema cache بعد. يرجى تشغيل ترحيل 017 في Supabase SQL Editor.' +
      (rawMessage ? ` (${rawMessage})` : '')
    );
  }
  if (
    code === '42P01' ||
    code === 'PGRST205' ||
    lower.includes('could not find the table') ||
    (lower.includes('relation') && lower.includes('does not exist'))
  ) {
    return (
      'توجد جداول مفقودة في قاعدة بيانات Supabase؛ يرجى تشغيل ترحيل 017 في Supabase SQL Editor.' +
      (rawMessage ? ` (${rawMessage})` : '')
    );
  }
  if (code === 'PGRST204' || code === '42703' || lower.includes('column') || lower.includes('schema cache')) {
    return (
      'توجد أعمدة مفقودة في قاعدة بيانات Supabase؛ يرجى تشغيل ترحيل 017 في Supabase SQL Editor.' +
      (rawMessage ? ` (${rawMessage})` : '')
    );
  }
  if (lower.includes('restricted or banned')) {
    return 'حسابك مقيد أو محظور حالياً من قِبل الإدارة ولا يمكنك تنفيذ هذه العملية.';
  }

  return rawMessage || fallbackMessage;
}