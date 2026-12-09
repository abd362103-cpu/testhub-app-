import {
  supabase,
  supabaseUrl,
  supabaseAnonKey,
  isSupabaseConfigured,
  getCurrentAuthUid,
  getCurrentAuthEmail,
  isCurrentAuthEmailVerified,
  getSupabaseAccessToken,
  formatSupabaseError,
  classifyCreateCardError,
  CreateCardDiagnosticException,
  CREATE_CARD_STAGE_LABELS,
  IdentityConflictError,
  isIdentityConflictError,
  AuthSyncDiagnosticError,
  sanitizeDiagnosticText,
  syncSupabaseRealtimeAuth,
  setResolvedSessionIdentity,
  clearResolvedSessionIdentity,
  getEffectiveSessionUserId,
  isCurrentEffectiveUserId,
} from './supabase';
import {
  assertSafePersistedImageUrl,
  deleteImageFromStorage,
  isStorageRelativePath,
  isValidPersistedImageUrl,
  normalizeAppIconStorageValue,
} from './imageService';
import {
  UserAccount,
  TestCard,
  CardStatus,
  NotificationItem,
  UserReview,
  AnnouncementMarqueeSettings,
  StaffRole,
  StaffPermissionKey,
  StaffPermissions,
  StarSystemSettings,
  UserWallet,
  StarTransaction,
  StarTransfer,
  IndividualTestTask,
  IndividualProof,
  IndividualProofAttempt,
  UserViolation,
  AdminAuditLog,
  PublishIndividualCardResult,
  StartIndividualTestResult,
  MyIndividualTestingState,
  AdminStarDashboardState,
  CreateCardStage,
  IdentityAuditSummary,
  IdentityConflictInspection,
} from '../types';

export const ANNOUNCEMENT_MARQUEE_MAX_LENGTH = 500;

export const DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS: AnnouncementMarqueeSettings = {
  isEnabled: false,
  text: '',
  textColor: '#0f172a',
  backgroundColor: '#facc15',
  borderColor: '#eab308',
  borderWidth: 1,
  durationSeconds: 20,
};

export const DEFAULT_STAR_SYSTEM_SETTINGS: StarSystemSettings = {
  publishRewardStars: 5,
  downloadProofRewardStars: 3,
  dailyProofRewardStars: 1,
  missedDayPenaltyStars: 2,
  commitmentBonusStars: 5,
  commitmentPointsPerCleanRun: 10,
  graceDaysBeforeCardDelete: 3,
  maxViolationsBeforeFreeze: 3,
  testingDurationDays: 14,
  badgeRules: {
    committedTesterPoints: 10,
    trustedTesterPoints: 30,
    testingExpertPoints: 60,
    zeroViolationRuns: 1,
  },
};

export function normalizeAnnouncementMarqueeSettings(raw?: {
  isEnabled?: unknown;
  is_enabled?: unknown;
  text?: unknown;
  marquee_text?: unknown;
  textColor?: unknown;
  text_color?: unknown;
  backgroundColor?: unknown;
  background_color?: unknown;
  borderColor?: unknown;
  border_color?: unknown;
  borderWidth?: unknown;
  border_width?: unknown;
  durationSeconds?: unknown;
  duration_seconds?: unknown;
} | null): AnnouncementMarqueeSettings {
  const sanitizeColor = (val: unknown, fallback: string) => {
    const str = String(val ?? '').trim();
    return /^#[0-9A-Fa-f]{6}$/.test(str) ? str.toLowerCase() : fallback;
  };

  const rawEnabled = raw?.isEnabled ?? raw?.is_enabled;
  const isEnabled =
    typeof rawEnabled === 'boolean' ? rawEnabled : DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.isEnabled;

  const rawTextVal = raw?.text ?? raw?.marquee_text;
  const text =
    typeof rawTextVal === 'string'
      ? rawTextVal.slice(0, ANNOUNCEMENT_MARQUEE_MAX_LENGTH)
      : DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.text;

  const widthNum = Number(raw?.borderWidth ?? raw?.border_width);
  const borderWidth = Number.isFinite(widthNum)
    ? Math.min(6, Math.max(0, Math.round(widthNum)))
    : DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.borderWidth;

  const durationNum = Number(raw?.durationSeconds ?? raw?.duration_seconds);
  const durationSeconds = Number.isFinite(durationNum)
    ? Math.min(60, Math.max(5, Math.round(durationNum)))
    : DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.durationSeconds;

  return {
    isEnabled,
    text,
    textColor: sanitizeColor(
      raw?.textColor ?? raw?.text_color,
      DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.textColor
    ),
    backgroundColor: sanitizeColor(
      raw?.backgroundColor ?? raw?.background_color,
      DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.backgroundColor
    ),
    borderColor: sanitizeColor(
      raw?.borderColor ?? raw?.border_color,
      DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.borderColor
    ),
    borderWidth,
    durationSeconds,
  };
}

const POLL_INTERVAL_MS = 8000;
const HEALTHY_BACKUP_POLL_MS = 20000;
const DEFAULT_AVATAR_URL =
  'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=120&auto=format&fit=crop&q=80';

function createAdaptivePoller(onTick: () => void, initialMs: number) {
  let disposed = false;
  let timer: ReturnType<typeof setInterval> | null = null;
  let currentMs = -1;

  const setIntervalMs = (nextMs: number) => {
    if (disposed) return;
    if (timer && currentMs === nextMs) return;
    if (timer) {
      clearInterval(timer);
      timer = null;
    }
    currentMs = nextMs;
    timer = setInterval(() => {
      if (!disposed) onTick();
    }, nextMs);
  };

  const stop = () => {
    disposed = true;
    if (timer) {
      clearInterval(timer);
      timer = null;
    }
    currentMs = -1;
  };

  setIntervalMs(initialMs);
  return { setIntervalMs, stop };
}

let sharedAudioContext: AudioContext | null = null;

function getSharedAudioContext(): AudioContext | null {
  if (typeof window === 'undefined') return null;
  const AudioContextClass = window.AudioContext || (window as any).webkitAudioContext;
  if (!AudioContextClass) return null;
  if (!sharedAudioContext || sharedAudioContext.state === 'closed') {
    sharedAudioContext = new AudioContextClass();
  }
  return sharedAudioContext;
}

function scheduleNotificationChime(
  ctx: AudioContext,
  type: 'success' | 'warning' | 'error' | 'info'
): void {
  const osc = ctx.createOscillator();
  const gain = ctx.createGain();
  osc.connect(gain);
  gain.connect(ctx.destination);

  osc.onended = () => {
    try {
      osc.disconnect();
    } catch {
      // Ignore
    }
    try {
      gain.disconnect();
    } catch {
      // Ignore
    }
  };

  const now = ctx.currentTime;
  if (type === 'error' || type === 'warning' || type === ('uninstall_warning' as any)) {
    osc.type = 'sawtooth';
    osc.frequency.setValueAtTime(320, now);
    osc.frequency.setValueAtTime(220, now + 0.15);
    gain.gain.setValueAtTime(0.25, now);
    gain.gain.exponentialRampToValueAtTime(0.001, now + 0.4);
    osc.start(now);
    osc.stop(now + 0.4);
  } else {
    osc.type = 'sine';
    osc.frequency.setValueAtTime(523.25, now);
    osc.frequency.setValueAtTime(659.25, now + 0.1);
    osc.frequency.setValueAtTime(783.99, now + 0.2);
    gain.gain.setValueAtTime(0.2, now);
    gain.gain.exponentialRampToValueAtTime(0.001, now + 0.45);
    osc.start(now);
    osc.stop(now + 0.45);
  }
}

export const playNotificationChime = (type: 'success' | 'warning' | 'error' | 'info' = 'info') => {
  try {
    const ctx = getSharedAudioContext();
    if (!ctx) return;

    if (ctx.state === 'suspended') {
      void ctx
        .resume()
        .then(() => {
          if (ctx.state === 'running') {
            scheduleNotificationChime(ctx, type);
          }
        })
        .catch(() => {});
      return;
    }

    scheduleNotificationChime(ctx, type);
  } catch (e) {
    console.warn('Audio notification unavailable:', e);
  }
};

function isRpcMissingError(error: any): boolean {
  const code = error?.code || '';
  const msg = String(error?.message || '').toLowerCase();
  return (
    code === '42883' ||
    code === 'PGRST202' ||
    msg.includes('could not find the function') ||
    msg.includes('does not exist')
  );
}

function isColumnMismatchError(error: any): boolean {
  if (isRpcMissingError(error)) return false;
  const code = error?.code || '';
  const msg = String(error?.message || '').toLowerCase();
  return code === 'PGRST204' || code === '42703' || msg.includes('column') || msg.includes('schema cache');
}

function isTransientNetworkError(error: unknown): boolean {
  const raw =
    error instanceof Error
      ? error.message
      : typeof error === 'object' && error !== null && 'message' in error
        ? String((error as { message?: unknown }).message || '')
        : String(error || '');
  const lower = raw.toLowerCase();
  return (
    lower.includes('failed to fetch') ||
    lower.includes('networkerror') ||
    lower.includes('network request failed') ||
    lower.includes('aborterror') ||
    lower.includes('timeout') ||
    lower.includes('مهلة الاتصال') ||
    lower.includes('تعذر الاتصال بالخادم السحابي') ||
    lower.includes('انقطع الاتصال بالإنترنت')
  );
}

function deduplicateById<T extends { id: string }>(items: T[]): T[] {
  const map = new Map<string, T>();
  for (const item of items) {
    if (item && item.id) {
      map.set(item.id, item);
    }
  }
  return Array.from(map.values());
}

function sortByCreatedAtDesc<T extends { createdAt?: string; lastUpdated?: string }>(items: T[]): T[] {
  return [...items].sort((a, b) => {
    const timeA = new Date(a.createdAt || a.lastUpdated || 0).getTime();
    const timeB = new Date(b.createdAt || b.lastUpdated || 0).getTime();
    return timeB - timeA;
  });
}

export function extractPackageNameFromAppUrls(
  downloadUrl?: string,
  webOptInUrl?: string
): string {
  const candidates = [downloadUrl, webOptInUrl];
  for (const raw of candidates) {
    if (!raw || typeof raw !== 'string') continue;
    const trimmed = raw.trim();
    try {
      const parsed = new URL(trimmed);
      const idParam = parsed.searchParams.get('id');
      if (idParam && idParam.trim()) {
        return idParam.trim();
      }
      const testingMatch = parsed.pathname.match(/\/apps\/testing\/([a-zA-Z0-9._-]+)/i);
      if (testingMatch?.[1]) {
        return testingMatch[1].trim();
      }
    } catch {
      const idRegexMatch = trimmed.match(/[?&]id=([a-zA-Z0-9._-]+)/i);
      if (idRegexMatch?.[1]) return idRegexMatch[1].trim();
      const testingRegexMatch = trimmed.match(/\/apps\/testing\/([a-zA-Z0-9._-]+)/i);
      if (testingRegexMatch?.[1]) return testingRegexMatch[1].trim();
    }
  }
  return '';
}

function normalizeCardStatus(row: any): CardStatus {
  const raw = String(row?.status || '').trim();
  if (
    raw === 'available' ||
    raw === 'testing' ||
    raw === 'completed' ||
    raw === 'insufficient_balance' ||
    raw === 'suspended' ||
    raw === 'deleted_violations'
  ) {
    if (Boolean(row?.is_suspended) && raw !== 'deleted_violations') {
      return 'suspended';
    }
    return raw;
  }
  if (Boolean(row?.is_suspended)) return 'suspended';
  if (Boolean(row?.is_paused)) return 'insufficient_balance';
  return 'available';
}

export function mapCardRow(row: any): TestCard {
  const downloadUrl = row.download_url ?? row.play_store_url ?? '';
  const webOptInUrl = row.web_opt_in_url ?? row.opt_in_url ?? '';
  const packageName =
    row.package_name ?? extractPackageNameFromAppUrls(downloadUrl, webOptInUrl) ?? undefined;
  const dlSnap = Number(row.download_reward_snapshot ?? 3);
  const dailySnap = Number(row.daily_reward_snapshot ?? 1);
  const maxDays = Number(row.max_daily_days ?? 14) || 14;
  const rewardSnap = Number(row.reward_stars_snapshot ?? dlSnap + dailySnap * maxDays);

  return {
    id: String(row.id ?? ''),
    localCode: row.local_code ?? '',
    ownerId: String(row.owner_id ?? ''),
    ownerName: row.owner_name ?? 'مطور',
    ownerAvatar: row.owner_avatar ?? '',
    appIcon: normalizeAppIconStorageValue(row.app_icon_url ?? '') || (row.app_icon_url ?? ''),
    appName: row.app_name ?? '',
    packageName,
    status: normalizeCardStatus(row),
    rewardStarsSnapshot: Number.isFinite(rewardSnap) ? rewardSnap : 17,
    downloadRewardSnapshot: Number.isFinite(dlSnap) ? dlSnap : 3,
    dailyRewardSnapshot: Number.isFinite(dailySnap) ? dailySnap : 1,
    requiredTestersCount:
      row.required_testers_count !== undefined && row.required_testers_count !== null
        ? Number(row.required_testers_count)
        : undefined,
    joinedTestersCount: Number(row.joined_testers_count ?? 0) || 0,
    activeTestersCount: Number(row.active_testers_count ?? 0) || 0,
    completedTestersCount: Number(row.completed_testers_count ?? 0) || 0,
    testingDaysCount: Number(row.testing_days_count ?? 0) || 0,
    maxDailyDays: maxDays,
    testingStartDate: row.testing_start_date ?? undefined,
    insufficientBalanceSince: row.insufficient_balance_since ?? null,
    deletedReason: row.deleted_reason ?? null,
    deletedAt: row.deleted_at ?? null,
    deletedBy: row.deleted_by ?? null,
    groupUrl: row.group_url ?? '',
    webOptInUrl,
    downloadUrl,
    isPaused: Boolean(row.is_paused ?? false),
    isPinned: Boolean(row.is_pinned ?? false),
    isSuspended: Boolean(row.is_suspended ?? false),
    createdAt: row.created_at ?? new Date().toISOString(),
  };
}

const VALID_STAFF_PERMISSION_KEYS: StaffPermissionKey[] = [
  'view_users',
  'moderate_users',
  'manage_cards',
  'grant_badges',
  'manage_ui',
];

function normalizeStaffRole(raw: unknown): StaffRole {
  if (raw === 'supervisor' || raw === 'moderator') return raw;
  return 'user';
}

function normalizeUserBadges(raw: unknown): string[] {
  if (!Array.isArray(raw)) return [];
  const seen = new Set<string>();
  for (const item of raw) {
    if (typeof item === 'string') {
      const cleaned = item.trim();
      if (cleaned && cleaned.length <= 64) {
        seen.add(cleaned);
      }
    }
  }
  return Array.from(seen);
}

function normalizeStaffPermissions(raw: unknown): StaffPermissions {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return {};
  const source = raw as Record<string, unknown>;
  const result: StaffPermissions = {};
  for (const key of VALID_STAFF_PERMISSION_KEYS) {
    if (source[key] === true) {
      result[key] = true;
    }
  }
  return result;
}

export function mapUserRow(row: any): UserAccount {
  return {
    id: row?.id ?? '',
    email: row?.email ?? '',
    name: row?.name ?? 'مطور TestHub',
    avatarUrl: row?.avatar_url ?? '',
    isEmailVerified: Boolean(row?.is_email_verified ?? false),
    isAdmin: Boolean(row?.is_admin ?? row?.isAdmin ?? false),
    isBanned: Boolean(row?.is_banned ?? row?.isBanned ?? false),
    isRestricted: Boolean(row?.is_restricted ?? row?.isRestricted ?? false),
    isVerifiedBadge: Boolean(row?.is_verified_badge ?? row?.isVerifiedBadge ?? false),
    userBadges: normalizeUserBadges(row?.user_badges ?? row?.userBadges),
    staffRole: normalizeStaffRole(row?.staff_role ?? row?.staffRole),
    staffPermissions: normalizeStaffPermissions(row?.staff_permissions ?? row?.staffPermissions),
    negativeNotesCount: Number(row?.negative_notes_count ?? row?.negativeNotesCount ?? 0) || 0,
    createdAt: row?.created_at ?? new Date().toISOString(),
  };
}

export function buildSafeSelfProfileUpdatePayload(params: {
  email: string;
  name: string;
  avatarUrl: string;
  isEmailVerified: boolean;
  nowIso?: string;
}): {
  email: string;
  name: string;
  avatar_url: string;
  is_email_verified: boolean;
  updated_at: string;
} {
  return {
    email: params.email,
    name: params.name || 'مطور TestHub',
    avatar_url: params.avatarUrl,
    is_email_verified: Boolean(params.isEmailVerified),
    updated_at: params.nowIso || new Date().toISOString(),
  };
}

export interface SyncUserIdentityDeps {
  callSyncRpc: (params: {
    name: string | null;
    avatarUrl: string | null;
  }) => Promise<{ data: any; error: any }>;
  fetchUserById?: (uid: string) => Promise<{ data: any; error: any }>;
  findUserByEmail?: (email: string) => Promise<any | null>;
  updateUserById?: (
    uid: string,
    payload: ReturnType<typeof buildSafeSelfProfileUpdatePayload>
  ) => Promise<{ data: any; error: any }>;
  insertUser?: (row: Record<string, any>) => Promise<{ data: any; error: any }>;
  verifyMappedIdentity?: (fbUid: string, resolvedUserId: string) => Promise<boolean>;
  verifyWalletInitialized?: (resolvedUserId: string) => Promise<boolean>;
}

const THIRD_PARTY_AUTH_SYNC_REGEX =
  /pgrst301|pgrst302|jwserror|jwsinvalidsignature|no suitable key|wrong key type|header parameter value not allowed|"alg" \(algorithm\)|alg.*not allowed|could not verify jwt|jwks|invalid jwt|invalidjwt/i;

export async function resolveAndSyncUserIdentity(
  deps: SyncUserIdentityDeps,
  account: UserAccount,
  hints?: {
    defaultAvatar?: string;
    overrideName?: string;
    overrideAvatar?: string;
    fbDisplayName?: string;
    fbPhotoUrl?: string;
    fbEmail?: string;
  }
): Promise<UserAccount> {
  const cleanUid = (account.id || '').trim();
  if (!cleanUid) {
    throw new AuthSyncDiagnosticError({
      stage: 'firebase_auth',
      code: 'MISSING_FIREBASE_UID',
      userMessage: 'معرّف Firebase UID مفقود ولا يمكن مزامنة الحساب بدونه.',
    });
  }

  if (!account.isEmailVerified) {
    throw new AuthSyncDiagnosticError({
      stage: 'firebase_auth',
      code: 'EMAIL_VERIFICATION_REQUIRED',
      userMessage: 'يجب تأكيد البريد الإلكتروني أولاً قبل مزامنة الحساب.',
    });
  }

  const rawEmail = (hints?.fbEmail || account.email || '').trim().slice(0, 254);
  if (
    !rawEmail ||
    rawEmail.toLowerCase() === 'developer@testhub.local' ||
    !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(rawEmail)
  ) {
    throw new AuthSyncDiagnosticError({
      stage: 'firebase_auth',
      code: 'INVALID_FIREBASE_EMAIL',
      userMessage: 'تعذر التحقق من بريد إلكتروني صالح وموثق لحساب Firebase الحالي.',
    });
  }
  const normalizedEmail = rawEmail.toLowerCase();

  const defaultAvatar = (hints?.defaultAvatar || DEFAULT_AVATAR_URL).slice(0, 2048);
  const safeOverrideAvatar =
    hints?.overrideAvatar && isValidPersistedImageUrl(hints.overrideAvatar)
      ? hints.overrideAvatar.trim().slice(0, 2048)
      : undefined;
  const safeFbAvatar =
    hints?.fbPhotoUrl && isValidPersistedImageUrl(hints.fbPhotoUrl)
      ? hints.fbPhotoUrl.trim().slice(0, 2048)
      : undefined;
  const rawAccountAvatar =
    !hints && isValidPersistedImageUrl(account.avatarUrl)
      ? account.avatarUrl.trim().slice(0, 2048)
      : undefined;

  const rpcNameCandidate =
    (hints?.overrideName || hints?.fbDisplayName || account.name || '').trim().slice(0, 100) || null;
  const rawRpcAvatar = safeOverrideAvatar || safeFbAvatar || rawAccountAvatar || null;
  const rpcAvatarCandidate =
    rawRpcAvatar && rawRpcAvatar !== defaultAvatar ? rawRpcAvatar : null;

  // Strictly use the server-authoritative SECURITY DEFINER RPC (zero direct client INSERT/UPDATE fallback)
  const { data: rpcData, error: rpcErr } = await deps.callSyncRpc({
    name: rpcNameCandidate,
    avatarUrl: rpcAvatarCandidate,
  });

  if (!rpcErr && rpcData) {
    const parsed = Array.isArray(rpcData) ? rpcData[0] : rpcData;
    const returnedId = String(parsed?.id || '').trim();
    const returnedEmail = String(parsed?.email || '').trim().toLowerCase();
    if (!parsed || !returnedId) {
      throw new IdentityConflictError(
        normalizedEmail,
        'تعارض في هوية الحساب: معرّف السجل المرجع من قاعدة البيانات غير صالح أو مفقود.'
      );
    }
    if (returnedId !== cleanUid) {
      const mappingVerified =
        returnedEmail === normalizedEmail && deps.verifyMappedIdentity
          ? await deps.verifyMappedIdentity(cleanUid, returnedId)
          : false;
      if (!mappingVerified) {
        throw new IdentityConflictError(
          normalizedEmail,
          'تعارض في هوية الحساب: معرّف السجل المرجع من قاعدة البيانات لا يطابق معرّف Firebase UID الحالي دون ربط هوية موثق.'
        );
      }
    }
    const mappedUser = mapUserRow(parsed);
    if (deps.verifyWalletInitialized) {
      const walletExists = await deps.verifyWalletInitialized(mappedUser.id);
      if (!walletExists) {
        throw new AuthSyncDiagnosticError({
          stage: 'wallet_init',
          code: 'WALLET_NOT_INITIALIZED',
          userMessage:
            'تمت مزامنة الحساب ولكن تعذر التحقق من إنشاء محفظة النجوم (user_wallets). يرجى التأكد من تطبيق الترحيل 033 في Supabase.',
          technicalReason: `user_wallets row missing for user_id=${mappedUser.id}`,
        });
      }
    }
    return mappedUser;
  }

  if (isIdentityConflictError(rpcErr)) {
    throw new IdentityConflictError(normalizedEmail);
  }

  const errCode = String(rpcErr?.code || rpcErr?.statusCode || rpcErr?.status || '').trim();
  const rawMsg = sanitizeDiagnosticText(
    String(rpcErr?.message || rpcErr?.error_description || rpcErr?.details || rpcErr?.hint || '')
  );
  const combinedLower = `${errCode} ${rawMsg}`.toLowerCase();

  if (THIRD_PARTY_AUTH_SYNC_REGEX.test(combinedLower)) {
    throw new AuthSyncDiagnosticError({
      stage: 'supabase_third_party_auth',
      code: errCode || 'SUPABASE_THIRD_PARTY_AUTH_ERROR',
      userMessage:
        'رفض خادم Supabase رمز مصادقة Firebase في مرحلة Third-Party Auth. تأكد من تفعيل مزوّد Firebase لمشروع testhub-50e79 في Supabase.',
      technicalReason: rawMsg || errCode || 'JWT rejected by Supabase Third-Party Auth',
    });
  }

  if (
    combinedLower.includes('auth_role_not_authenticated') ||
    combinedLower.includes('invalid_jwt_role_claim')
  ) {
    throw new AuthSyncDiagnosticError({
      stage: 'rpc_sync_user',
      code: errCode || 'AUTH_ROLE_NOT_AUTHENTICATED',
      userMessage:
        'تم رفض مزامنة الحساب لأن جلسة الطلب داخل Supabase ليست بصلاحية authenticated. تحقق من Custom Claims ثم أعد تسجيل الدخول.',
      technicalReason: rawMsg,
    });
  }

  if (errCode === 'PGRST202' || errCode === '42883' || combinedLower.includes('could not find the function')) {
    throw new AuthSyncDiagnosticError({
      stage: 'rpc_sync_user',
      code: errCode || 'PGRST202',
      userMessage:
        'دالة الخادم sync_verified_user_profile_atomic غير متوفرة أو غير مُحدَّثة في Supabase Schema Cache.',
      technicalReason: rawMsg || 'sync_verified_user_profile_atomic missing',
    });
  }

  const formattedUserMsg = formatSupabaseError(
    rpcErr,
    'فشل مزامنة بيانات الحساب عبر دالة الخادم sync_verified_user_profile_atomic.'
  );
  throw new AuthSyncDiagnosticError({
    stage: 'rpc_sync_user',
    code: errCode || (rpcData ? 'RPC_SYNC_FAILED' : 'EMPTY_RPC_RESPONSE'),
    userMessage: formattedUserMsg,
    technicalReason: rawMsg || (!rpcData ? 'Empty response from sync_verified_user_profile_atomic' : undefined),
  });
}

export interface PublishIndividualCardDeps {
  assertAuthenticatedSession: (action: string) => void;
  isEmailVerified: () => boolean;
  callPublishRpc: (args: {
    p_card_id: string;
    p_app_icon_url: string;
    p_app_name: string;
    p_group_url: string;
    p_web_opt_in_url: string;
    p_download_url: string;
    p_package_name: string | null;
  }) => Promise<{ data: any; error: any }>;
  onCardPublished?: (card: TestCard) => void;
}

export async function publishIndividualCardWithDeps(
  deps: PublishIndividualCardDeps,
  params: {
    cardId?: string;
    appIcon: string;
    appName: string;
    groupUrl: string;
    webOptInUrl: string;
    downloadUrl: string;
    onStageChange?: (stage: CreateCardStage) => void;
  }
): Promise<PublishIndividualCardResult> {
  const startMs = Date.now();
  try {
    deps.assertAuthenticatedSession('نشر تطبيق جديد');
    if (!deps.isEmailVerified()) {
      throw new Error('يجب تأكيد البريد الإلكتروني أولاً قبل نشر التطبيق.');
    }
  } catch (authErr) {
    throw new CreateCardDiagnosticException(
      classifyCreateCardError(authErr, { stage: 'validation', durationMs: Date.now() - startMs })
    );
  }

  const rawIcon = String(params.appIcon || '').trim();
  if (!rawIcon || rawIcon.startsWith('data:') || rawIcon.startsWith('blob:')) {
    throw new CreateCardDiagnosticException(
      classifyCreateCardError(
        new Error('أيقونة التطبيق يجب أن تكون رابط HTTPS مرفوعاً في Supabase Storage.'),
        { stage: 'image_upload', durationMs: Date.now() - startMs }
      )
    );
  }

  const validatedIcon = assertSafePersistedImageUrl(rawIcon, 'أيقونة التطبيق') || '';
  const cardId =
    (params.cardId || '').trim() ||
    `card_${Date.now()}_${Math.random().toString(36).substring(2, 7)}`;
  const pkgName =
    extractPackageNameFromAppUrls(params.downloadUrl, params.webOptInUrl) || null;

  params.onStageChange?.('card_publish');
  const publishStart = Date.now();

  const { data, error } = await deps.callPublishRpc({
    p_card_id: cardId,
    p_app_icon_url: validatedIcon,
    p_app_name: params.appName.trim(),
    p_group_url: params.groupUrl.trim(),
    p_web_opt_in_url: params.webOptInUrl.trim(),
    p_download_url: params.downloadUrl.trim(),
    p_package_name: pkgName,
  });

  if (error || !data) {
    throw new CreateCardDiagnosticException(
      classifyCreateCardError(
        error || new Error('لم يُرجع الخادم بيانات البطاقة المنشورة.'),
        { stage: 'card_publish', durationMs: Date.now() - publishStart }
      )
    );
  }

  params.onStageChange?.('wallet_bonus');

  const payload: any = Array.isArray(data) ? data[0] : data;
  const card = mapCardRow(payload.card);
  const wallet = mapWalletRow(payload.wallet);
  const bonusAwarded = Number(payload.bonus_awarded ?? 0);

  deps.onCardPublished?.(card);

  return {
    card,
    wallet,
    bonusAwarded,
  };
}

function mapReviewRow(row: any): UserReview {
  const ratingNum = typeof row.rating === 'number' ? row.rating : 5;
  return {
    id: row.id,
    targetUserId: row.target_user_id ?? row.reviewed_user_id ?? '',
    targetCardId: row.card_id ?? row.target_card_id ?? undefined,
    reviewerId: row.reviewer_id ?? '',
    reviewerName: row.reviewer_name ?? 'مطور',
    reviewerAvatar: row.reviewer_avatar ?? '',
    type: row.type ?? (ratingNum >= 4 ? 'positive' : 'negative'),
    reason: row.reason ?? row.comment ?? 'تقييم عام',
    comment: row.comment ?? undefined,
    createdAt: row.created_at ?? new Date().toISOString(),
  };
}

function mapNotificationRow(row: any): NotificationItem {
  return {
    id: row.id,
    recipientId: row.recipient_id ?? row.user_id ?? '',
    title: row.title ?? '',
    message: row.message ?? row.body ?? '',
    type: row.type ?? 'info',
    isRead: Boolean(row.is_read ?? false),
    createdAt: row.created_at ?? new Date().toISOString(),
  };
}

export function mapStarSettingsRow(raw: any): StarSystemSettings {
  if (!raw || typeof raw !== 'object') return DEFAULT_STAR_SYSTEM_SETTINGS;
  const rules = raw.badge_rules || raw.badgeRules || {};
  return {
    publishRewardStars: Number(raw.publish_reward_stars ?? raw.publishRewardStars ?? 5),
    downloadProofRewardStars: Number(
      raw.download_proof_reward_stars ?? raw.downloadProofRewardStars ?? 3
    ),
    dailyProofRewardStars: Number(raw.daily_proof_reward_stars ?? raw.dailyProofRewardStars ?? 1),
    missedDayPenaltyStars: Number(raw.missed_day_penalty_stars ?? raw.missedDayPenaltyStars ?? 2),
    commitmentBonusStars: Number(raw.commitment_bonus_stars ?? raw.commitmentBonusStars ?? 5),
    commitmentPointsPerCleanRun: Number(
      raw.commitment_points_per_clean_run ?? raw.commitmentPointsPerCleanRun ?? 10
    ),
    graceDaysBeforeCardDelete: Number(
      raw.grace_days_before_card_delete ?? raw.graceDaysBeforeCardDelete ?? 3
    ),
    maxViolationsBeforeFreeze: Number(
      raw.max_violations_before_freeze ?? raw.maxViolationsBeforeFreeze ?? 3
    ),
    testingDurationDays: Number(raw.testing_duration_days ?? raw.testingDurationDays ?? 14),
    badgeRules: {
      committedTesterPoints: Number(
        rules.committed_tester_points ?? rules.committedTesterPoints ?? 10
      ),
      trustedTesterPoints: Number(rules.trusted_tester_points ?? rules.trustedTesterPoints ?? 30),
      testingExpertPoints: Number(rules.testing_expert_points ?? rules.testingExpertPoints ?? 60),
      zeroViolationRuns: Number(rules.zero_violation_runs ?? rules.zeroViolationRuns ?? 1),
    },
    updatedAt: raw.updated_at ?? undefined,
    updatedBy: raw.updated_by ?? null,
  };
}

export function mapWalletRow(raw: any): UserWallet {
  return {
    userId: String(raw?.user_id ?? raw?.userId ?? ''),
    availableStars: Number(raw?.available_stars ?? raw?.availableStars ?? 0),
    reservedStars: Number(raw?.reserved_stars ?? raw?.reservedStars ?? 0),
    totalEarnedStars: Number(raw?.total_earned_stars ?? raw?.totalEarnedStars ?? 0),
    totalSpentStars: Number(raw?.total_spent_stars ?? raw?.totalSpentStars ?? 0),
    totalPenaltiesPaid: Number(raw?.total_penalties_paid ?? raw?.totalPenaltiesPaid ?? 0),
    totalPenaltiesReceived: Number(
      raw?.total_penalties_received ?? raw?.totalPenaltiesReceived ?? 0
    ),
    violationsCount: Number(raw?.violations_count ?? raw?.violationsCount ?? 0),
    commitmentPoints: Number(raw?.commitment_points ?? raw?.commitmentPoints ?? 0),
    negativeNotesCount: Number(raw?.negative_notes_count ?? raw?.negativeNotesCount ?? 0),
    isFrozen: Boolean(raw?.is_frozen ?? raw?.isFrozen ?? false),
    freezeReason: raw?.freeze_reason ?? raw?.freezeReason ?? null,
    frozenAt: raw?.frozen_at ?? raw?.frozenAt ?? null,
    frozenBy: raw?.frozen_by ?? raw?.frozenBy ?? null,
    updatedAt: String(raw?.updated_at ?? raw?.updatedAt ?? new Date().toISOString()),
    userName: raw?.user_name ?? undefined,
    userEmail: raw?.user_email ?? undefined,
    userAvatar: raw?.user_avatar ?? undefined,
    isVerifiedBadge: raw?.is_verified_badge !== undefined ? Boolean(raw.is_verified_badge) : undefined,
    userBadges: Array.isArray(raw?.user_badges) ? normalizeUserBadges(raw.user_badges) : undefined,
    isBanned: raw?.is_banned !== undefined ? Boolean(raw.is_banned) : undefined,
    isRestricted: raw?.is_restricted !== undefined ? Boolean(raw.is_restricted) : undefined,
  };
}

export function mapTaskRow(raw: any): IndividualTestTask {
  return {
    id: String(raw.id),
    cardId: String(raw.card_id),
    appOwnerId: String(raw.app_owner_id),
    testerId: String(raw.tester_id),
    status: raw.status,
    googleGroupJoined: Boolean(raw.google_group_joined),
    webOptInCompleted: Boolean(raw.web_opt_in_completed),
    downloadLinkClicked: Boolean(raw.download_link_clicked),
    googleGroupJoinedAt: raw.google_group_joined_at ?? null,
    webOptInCompletedAt: raw.web_opt_in_completed_at ?? null,
    downloadLinkClickedAt: raw.download_link_clicked_at ?? null,
    downloadProofStatus: raw.download_proof_status ?? 'not_submitted',
    downloadProofRewarded: Boolean(raw.download_proof_rewarded),
    downloadRewardStars: Number(raw.download_reward_stars ?? 3),
    dailyRewardStars: Number(raw.daily_reward_stars ?? 1),
    reservedStarsTotal: Number(raw.reserved_stars_total ?? 17),
    reservedStarsRemaining: Number(raw.reserved_stars_remaining ?? 0),
    totalRewardPaid: Number(raw.total_reward_paid ?? 0),
    daysCompleted: Number(raw.days_completed ?? 0),
    targetDays: Number(raw.target_days ?? 14),
    violationsCount: Number(raw.violations_count ?? 0),
    testingStartedAt: raw.testing_started_at ?? null,
    testingEndsAt: raw.testing_ends_at ?? null,
    lastSettledUtcDate: raw.last_settled_utc_date ?? null,
    commitmentRewarded: Boolean(raw.commitment_rewarded),
    createdAt: String(raw.created_at ?? new Date().toISOString()),
    updatedAt: String(raw.updated_at ?? new Date().toISOString()),
    appName: raw.app_name ?? undefined,
    appIconUrl: raw.app_icon_url
      ? normalizeAppIconStorageValue(raw.app_icon_url) || raw.app_icon_url
      : undefined,
    groupUrl: raw.group_url || undefined,
    webOptInUrl: raw.web_opt_in_url || raw.opt_in_url || undefined,
    downloadUrl: raw.download_url || raw.play_store_url || undefined,
    packageName: raw.package_name ?? undefined,
    ownerName: raw.owner_name ?? undefined,
    ownerAvatar: raw.owner_avatar ?? undefined,
    testerName: raw.tester_name ?? undefined,
    cardStatus: raw.card_status ? (raw.card_status as CardStatus) : undefined,
  };
}

function mapProofAttemptRow(raw: any): IndividualProofAttempt {
  return {
    id: String(raw.id),
    proofId: String(raw.proof_id),
    taskId: String(raw.task_id),
    attemptNumber: Number(raw.attempt_number ?? 1),
    proofKind: raw.proof_kind === 'download' ? 'download' : 'daily',
    storagePath: String(raw.storage_path || ''),
    fileHash: String(raw.file_hash || ''),
    testerNote: raw.tester_note ?? null,
    status: raw.status,
    rejectionReason: raw.rejection_reason ?? null,
    submittedAt: String(raw.submitted_at ?? new Date().toISOString()),
    reviewedAt: raw.reviewed_at ?? null,
    reviewedBy: raw.reviewed_by ?? null,
  };
}

export function mapProofRow(raw: any): IndividualProof {
  return {
    id: String(raw.id),
    taskId: String(raw.task_id),
    cardId: String(raw.card_id),
    appOwnerId: String(raw.app_owner_id),
    testerId: String(raw.tester_id),
    proofKind: raw.proof_kind === 'download' ? 'download' : 'daily',
    proofUtcDate: String(raw.proof_utc_date ?? ''),
    dayNumber: raw.day_number !== null && raw.day_number !== undefined ? Number(raw.day_number) : null,
    storagePath: String(raw.storage_path || ''),
    fileHash: String(raw.file_hash || ''),
    testerNote: raw.tester_note ?? null,
    status: raw.status,
    attemptNumber: Number(raw.attempt_number ?? 1),
    rejectionReason: raw.rejection_reason ?? null,
    rewardStarsPaid: Number(raw.reward_stars_paid ?? 0),
    submittedAt: String(raw.submitted_at ?? new Date().toISOString()),
    reviewedAt: raw.reviewed_at ?? null,
    reviewedBy: raw.reviewed_by ?? null,
    attempts: Array.isArray(raw.attempts) ? raw.attempts.map(mapProofAttemptRow) : [],
    appName: raw.app_name ?? undefined,
    appIconUrl: raw.app_icon_url
      ? normalizeAppIconStorageValue(raw.app_icon_url) || raw.app_icon_url
      : undefined,
    testerName: raw.tester_name ?? undefined,
    testerAvatar: raw.tester_avatar ?? undefined,
    ownerName: raw.owner_name ?? undefined,
  };
}

export function mapTransactionRow(raw: any): StarTransaction {
  return {
    id: String(raw.id),
    userId: String(raw.user_id),
    counterpartyUserId: raw.counterparty_user_id ?? null,
    cardId: raw.card_id ?? null,
    taskId: raw.task_id ?? null,
    proofId: raw.proof_id ?? null,
    txType: raw.tx_type,
    starsDelta: Number(raw.stars_delta ?? 0),
    reservedDelta: Number(raw.reserved_delta ?? 0),
    balanceAfter: Number(raw.balance_after ?? 0),
    reservedAfter: Number(raw.reserved_after ?? 0),
    reason: String(raw.reason ?? ''),
    createdAt: String(raw.created_at ?? new Date().toISOString()),
    userName: raw.user_name ?? undefined,
    appName: raw.app_name ?? undefined,
  };
}

export function mapTransferRow(raw: any): StarTransfer {
  return {
    id: String(raw.id),
    fromUserId: String(raw.from_user_id),
    toUserId: String(raw.to_user_id),
    cardId: raw.card_id ?? null,
    taskId: raw.task_id ?? null,
    proofId: raw.proof_id ?? null,
    transferType: raw.transfer_type,
    starsAmount: Number(raw.stars_amount ?? 0),
    reason: String(raw.reason ?? ''),
    createdAt: String(raw.created_at ?? new Date().toISOString()),
    fromUserName: raw.from_user_name ?? undefined,
    toUserName: raw.to_user_name ?? undefined,
    appName: raw.app_name ?? undefined,
  };
}

export function mapViolationRow(raw: any): UserViolation {
  return {
    id: String(raw.id),
    userId: String(raw.user_id),
    beneficiaryOwnerId: raw.beneficiary_owner_id ?? null,
    cardId: raw.card_id ?? null,
    taskId: raw.task_id ?? null,
    violationDate: String(raw.violation_date ?? ''),
    violationType: raw.violation_type,
    penaltyStarsDeducted: Number(raw.penalty_stars_deducted ?? 0),
    penaltyStarsTransferred: Number(raw.penalty_stars_transferred ?? 0),
    reason: String(raw.reason ?? ''),
    createdAt: String(raw.created_at ?? new Date().toISOString()),
    appName: raw.app_name ?? undefined,
    beneficiaryOwnerName: raw.beneficiary_owner_name ?? undefined,
    userName: raw.user_name ?? undefined,
  };
}

function mapAuditLogRow(raw: any): AdminAuditLog {
  return {
    id: String(raw.id),
    actorId: String(raw.actor_id ?? ''),
    actorName: raw.actor_name ?? undefined,
    actionType: String(raw.action_type ?? ''),
    targetUserId: raw.target_user_id ?? null,
    targetCardId: raw.target_card_id ?? null,
    details: (raw.details && typeof raw.details === 'object' ? raw.details : {}) as Record<string, unknown>,
    createdAt: String(raw.created_at ?? new Date().toISOString()),
  };
}

export class SupabaseDataService {
  private cardListeners = new Set<(cards: TestCard[]) => void>();
  private userListeners = new Set<(users: UserAccount[]) => void>();
  private reviewListeners = new Set<(reviews: UserReview[]) => void>();
  private notificationListeners = new Map<string, Set<(notifs: NotificationItem[]) => void>>();

  private usersCache: UserAccount[] = [];
  private cardsCache: TestCard[] = [];
  private reviewsCache: UserReview[] = [];
  private notificationsCache: NotificationItem[] = [];
  private inFlightUserSyncs = new Map<string, Promise<UserAccount>>();

  public resetClientSessionState(): void {
    clearResolvedSessionIdentity();
    this.usersCache = [];
    this.notificationsCache = [];
    this.inFlightUserSyncs.clear();
    this.notifyUserListeners([]);
    this.notificationListeners.forEach((set) => set.forEach((cb) => cb([])));
  }

  private assertSupabaseConfigured(): void {
    if (!isSupabaseConfigured) {
      throw new Error(
        'إعدادات Supabase غير مكتملة. يرجى التحقق من VITE_SUPABASE_URL و VITE_SUPABASE_ANON_KEY.'
      );
    }
  }

  private assertAuthenticatedSession(action = 'تنفيذ هذا الإجراء'): void {
    this.assertSupabaseConfigured();
    if (!getCurrentAuthUid()) {
      throw new Error(`يجب تسجيل الدخول بحساب موثق قبل ${action}.`);
    }
  }

  private upsertCardCache(card: TestCard) {
    this.cardsCache = sortByCreatedAtDesc(deduplicateById([card, ...this.cardsCache]));
    this.notifyCardListeners();
  }

  private upsertUserCache(user: UserAccount) {
    this.usersCache = sortByCreatedAtDesc(deduplicateById([user, ...this.usersCache]));
    this.notifyUserListeners();
  }

  private notifyCardListeners(cards?: TestCard[]) {
    const list = cards || this.cardsCache;
    this.cardListeners.forEach((cb) => cb(list));
  }

  private notifyUserListeners(users?: UserAccount[]) {
    const list = users || this.usersCache;
    this.userListeners.forEach((cb) => cb(list));
  }

  private notifyReviewListeners(revs?: UserReview[]) {
    const list = revs || this.reviewsCache;
    this.reviewListeners.forEach((cb) => cb(list));
  }

  private notifyNotificationListeners(userId: string, notifs?: NotificationItem[]) {
    const set = this.notificationListeners.get(userId);
    if (!set) return;
    const list = notifs || this.notificationsCache.filter((n) => n.recipientId === userId);
    set.forEach((cb) => cb(list));
  }

  // ==========================================================================
  // Users & Strict Firebase UID Identity Synchronization
  // ==========================================================================

  public async syncSupabaseUser(
    account: UserAccount,
    hints?: {
      defaultAvatar?: string;
      overrideName?: string;
      overrideAvatar?: string;
      fbDisplayName?: string;
      fbPhotoUrl?: string;
      fbEmail?: string;
    }
  ): Promise<UserAccount> {
    return this.syncFirebaseUser(account, hints);
  }

  public async syncFirebaseUser(
    account: UserAccount,
    hints?: {
      defaultAvatar?: string;
      overrideName?: string;
      overrideAvatar?: string;
      fbDisplayName?: string;
      fbPhotoUrl?: string;
      fbEmail?: string;
    }
  ): Promise<UserAccount> {
    this.assertAuthenticatedSession('مزامنة بيانات الحساب');

    const existingPromise = this.inFlightUserSyncs.get(account.id);
    if (existingPromise) {
      return existingPromise;
    }

    const syncPromise = (async (): Promise<UserAccount> => {
      const retryDelaysMs = [0, 600, 1400];
      let lastError: unknown = null;

      for (let attempt = 0; attempt < retryDelaysMs.length; attempt++) {
        if (attempt > 0) {
          if (typeof navigator !== 'undefined' && navigator.onLine === false) {
            break;
          }
          await new Promise((resolve) => setTimeout(resolve, retryDelaysMs[attempt]));
        }

        try {
          return await this.performSyncFirebaseUser(account, hints);
        } catch (err) {
          lastError = err;
          if (
            isIdentityConflictError(err) ||
            !isTransientNetworkError(err) ||
            attempt === retryDelaysMs.length - 1
          ) {
            throw err;
          }
        }
      }

      if (isIdentityConflictError(lastError)) {
        throw lastError;
      }

      throw lastError instanceof Error
        ? lastError
        : new Error(formatSupabaseError(lastError, 'تعذر مزامنة بيانات الحساب مع السحابة.'));
    })();

    this.inFlightUserSyncs.set(account.id, syncPromise);
    try {
      return await syncPromise;
    } finally {
      this.inFlightUserSyncs.delete(account.id);
    }
  }

  private async performSyncFirebaseUser(
    account: UserAccount,
    hints?: {
      defaultAvatar?: string;
      overrideName?: string;
      overrideAvatar?: string;
      fbDisplayName?: string;
      fbPhotoUrl?: string;
      fbEmail?: string;
    }
  ): Promise<UserAccount> {
    const synced = await resolveAndSyncUserIdentity(
      {
        callSyncRpc: async (params) =>
          supabase.rpc('sync_verified_user_profile_atomic', {
            p_name: params.name,
            p_avatar_url: params.avatarUrl,
          }),
        verifyMappedIdentity: async (fbUid, resolvedUserId) => {
          const { data, error } = await supabase
            .from('user_identity_mappings')
            .select('firebase_uid, user_id')
            .eq('firebase_uid', fbUid)
            .eq('user_id', resolvedUserId)
            .maybeSingle();
          return Boolean(
            !error &&
              data &&
              String(data.firebase_uid || '').trim() === fbUid &&
              String(data.user_id || '').trim() === resolvedUserId
          );
        },
        verifyWalletInitialized: async (resolvedUserId) => {
          const { data, error } = await supabase
            .from('user_wallets')
            .select('user_id')
            .eq('user_id', resolvedUserId)
            .maybeSingle();
          if (error) {
            throw new AuthSyncDiagnosticError({
              stage: 'wallet_init',
              code: String(error.code || 'WALLET_VERIFY_FAILED'),
              userMessage: formatSupabaseError(
                error,
                'تعذر التحقق من إنشاء محفظة النجوم (user_wallets) في قاعدة البيانات.'
              ),
              technicalReason: sanitizeDiagnosticText(String(error.message || '')),
            });
          }
          return Boolean(data && String(data.user_id || '').trim() === resolvedUserId);
        },
      },
      account,
      hints
    );

    setResolvedSessionIdentity(account.id, synced.id);
    this.upsertUserCache(synced);
    return synced;
  }

  public async getUserProfile(userId: string): Promise<UserAccount | null> {
    if (!isSupabaseConfigured) {
      return this.usersCache.find((u) => u.id === userId) || null;
    }

    try {
      const { data, error } = await supabase
        .from('users')
        .select('*')
        .eq('id', userId)
        .maybeSingle();

      if (!error && data) {
        const mapped = mapUserRow(data);
        this.upsertUserCache(mapped);
        return mapped;
      }
    } catch {
      // Fallback to cache
    }

    return this.usersCache.find((u) => u.id === userId) || null;
  }

  public async fetchAllUsers(): Promise<UserAccount[]> {
    this.assertAuthenticatedSession('جلب قائمة المستخدمين');
    const { data, error } = await supabase
      .from('users')
      .select('*')
      .order('created_at', { ascending: false });

    if (error) {
      throw new Error(formatSupabaseError(error, 'فشل جلب قائمة الحسابات من قاعدة البيانات.'));
    }

    const mapped = sortByCreatedAtDesc(deduplicateById((data || []).map(mapUserRow)));
    this.usersCache = mapped;
    this.notifyUserListeners(mapped);
    return mapped;
  }

  public subscribeToCurrentUserProfile(
    userId: string,
    callback: (user: UserAccount) => void
  ): () => void {
    if (
      !isSupabaseConfigured ||
      !userId ||
      !isCurrentEffectiveUserId(userId) ||
      !isCurrentAuthEmailVerified()
    ) {
      return () => {};
    }

    let active = true;
    let isFetching = false;
    let pendingRefetch = false;
    const fetchSelfProfile = async (fromRealtime = false) => {
      if (!active) return;
      if (isFetching) {
        if (fromRealtime) pendingRefetch = true;
        return;
      }
      isFetching = true;
      try {
        const { data, error } = await supabase
          .from('users')
          .select('*')
          .eq('id', userId)
          .maybeSingle();
        if (!active || error || !data) return;
        if (String(data.id || '') !== userId) return;
        const mapped = mapUserRow(data);
        this.upsertUserCache(mapped);
        callback(mapped);
      } catch {
        // Non-fatal
      } finally {
        isFetching = false;
        if (active && pendingRefetch) {
          pendingRefetch = false;
          void fetchSelfProfile(false);
        }
      }
    };

    void fetchSelfProfile(false);
    const poller = createAdaptivePoller(() => void fetchSelfProfile(false), POLL_INTERVAL_MS);

    let channel: ReturnType<typeof supabase.channel> | null = null;
    void (async () => {
      const jwtReady = await this.ensureRealtimeJwtReady({
        requireAuth: true,
        expectedUid: getCurrentAuthUid() || userId,
      });
      if (!active || !jwtReady) return;

      const createdChannel = supabase
        .channel(`user-self-${userId}-${Math.random().toString(36).slice(2, 6)}`)
        .on(
          'postgres_changes',
          { event: 'UPDATE', schema: 'public', table: 'users', filter: `id=eq.${userId}` },
          () => {
            void fetchSelfProfile(true);
          }
        )
        .subscribe((status) => {
          if (!active) return;
          if (status === 'SUBSCRIBED') {
            poller.setIntervalMs(HEALTHY_BACKUP_POLL_MS);
          } else {
            poller.setIntervalMs(POLL_INTERVAL_MS);
          }
        });
      if (!active) {
        void supabase.removeChannel(createdChannel);
        return;
      }
      channel = createdChannel;
    })();

    return () => {
      active = false;
      pendingRefetch = false;
      poller.stop();
      if (channel) {
        void supabase.removeChannel(channel);
        channel = null;
      }
    };
  }

  private async ensureRealtimeJwtReady(options?: {
    requireAuth?: boolean;
    expectedUid?: string;
  }): Promise<boolean> {
    if (!isSupabaseConfigured) return false;
    const currentUid = getCurrentAuthUid();
    if (!currentUid) {
      return !options?.requireAuth;
    }
    const authSync = await syncSupabaseRealtimeAuth({
      expectedUid: options?.expectedUid || currentUid,
    });
    return authSync.authenticated;
  }

  public subscribeToUsers(callback: (users: UserAccount[]) => void, onError?: (err: Error) => void) {
    this.userListeners.add(callback);

    if (!isSupabaseConfigured || !getCurrentAuthUid() || !isCurrentAuthEmailVerified()) {
      callback(this.usersCache);
      return () => {
        this.userListeners.delete(callback);
      };
    }

    let active = true;
    let isFetching = false;
    let pendingRefetch = false;
    const fetchUsers = async (fromRealtime = false) => {
      if (!active) return;
      if (isFetching) {
        if (fromRealtime) pendingRefetch = true;
        return;
      }
      isFetching = true;
      try {
        this.assertAuthenticatedSession('جلب قائمة المستخدمين');
        const { data, error } = await supabase
          .from('users')
          .select('*')
          .order('created_at', { ascending: false });
        if (!active) return;
        if (error) {
          onError?.(new Error(formatSupabaseError(error, 'تعذر تحديث قائمة المستخدمين.')));
          return;
        }
        const mapped = sortByCreatedAtDesc(deduplicateById((data || []).map(mapUserRow)));
        this.usersCache = mapped;
        callback(mapped);
      } catch (err: any) {
        if (active) onError?.(err instanceof Error ? err : new Error('تعذر جلب المستخدمين.'));
      } finally {
        isFetching = false;
        if (active && pendingRefetch) {
          pendingRefetch = false;
          void fetchUsers(false);
        }
      }
    };

    void fetchUsers(false);
    const poller = createAdaptivePoller(() => void fetchUsers(false), POLL_INTERVAL_MS);

    let channel: ReturnType<typeof supabase.channel> | null = null;
    void (async () => {
      const jwtReady = await this.ensureRealtimeJwtReady({
        requireAuth: true,
        expectedUid: getCurrentAuthUid() || undefined,
      });
      if (!active || !jwtReady) return;

      const createdChannel = supabase
        .channel(`users-realtime-${Math.random().toString(36).slice(2, 7)}`)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'users' }, () => {
          void fetchUsers(true);
        })
        .subscribe((status) => {
          if (!active) return;
          if (status === 'SUBSCRIBED') {
            poller.setIntervalMs(HEALTHY_BACKUP_POLL_MS);
          } else {
            poller.setIntervalMs(POLL_INTERVAL_MS);
          }
        });
      if (!active) {
        void supabase.removeChannel(createdChannel);
        return;
      }
      channel = createdChannel;
    })();

    return () => {
      active = false;
      pendingRefetch = false;
      this.userListeners.delete(callback);
      poller.stop();
      if (channel) {
        void supabase.removeChannel(channel);
        channel = null;
      }
    };
  }

  private async invokeAdminSyncAction(
    payload: Record<string, unknown>,
    options?: { allowUnconfiguredFallback?: boolean }
  ): Promise<{ available: boolean; data?: any; fallbackReason?: string }> {
    if (!isSupabaseConfigured || !supabaseUrl) {
      return { available: false };
    }
    if (!getCurrentAuthUid()) {
      throw new Error('Authentication required');
    }

    const accessToken =
      (await getSupabaseAccessToken(false)) || (await getSupabaseAccessToken(true));
    if (!accessToken) {
      throw new Error('Authentication required');
    }

    const functionUrl = `${supabaseUrl.replace(/\/+$/, '')}/functions/v1/admin-sync-action`;
    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${accessToken}`,
    };
    if (supabaseAnonKey) {
      headers.apikey = supabaseAnonKey;
    }

    let res: Response;
    try {
      res = await fetch(functionUrl, {
        method: 'POST',
        headers,
        body: JSON.stringify(payload),
      });
    } catch (fetchErr: any) {
      const fetchMsg = String(fetchErr?.message || fetchErr || 'Failed to fetch');
      if (options?.allowUnconfiguredFallback) {
        console.warn('[TestHub] admin-sync-action unreachable, falling back to atomic RPC:', fetchMsg);
        return { available: false, fallbackReason: fetchMsg };
      }
      throw new Error(
        `تعذر الاتصال بوظيفة الخادم (admin-sync-action): ${fetchMsg}`
      );
    }

    if (res.status === 404) {
      return { available: false };
    }

    const rawText = await res.text().catch(() => '');
    let parsed: any = null;
    if (rawText) {
      try {
        parsed = JSON.parse(rawText);
      } catch {
        parsed = null;
      }
    }

    if (!res.ok) {
      const serverMessage = String(
        parsed?.error ||
          parsed?.message ||
          parsed?.details ||
          rawText ||
          `HTTP ${res.status}`
      ).trim();

      if (
        options?.allowUnconfiguredFallback &&
        res.status >= 500 &&
        /SUPABASE_SERVICE_ROLE_KEY|Server configuration error/i.test(serverMessage)
      ) {
        console.warn(
          '[TestHub] admin-sync-action missing server secret, falling back to atomic RPC:',
          serverMessage
        );
        return { available: false, fallbackReason: serverMessage };
      }

      throw new Error(serverMessage);
    }

    return { available: true, data: parsed ?? {} };
  }

  public async updateUserModeration(
    userId: string,
    partial: { isAdmin?: boolean; isBanned?: boolean; isRestricted?: boolean }
  ): Promise<void> {
    this.assertAuthenticatedSession('تعديل صلاحيات أو حالة الحساب');

    if (partial.isBanned !== undefined) {
      const edgeRes = await this.invokeAdminSyncAction(
        {
          action: 'update_user_moderation',
          target_user_id: userId,
          ...(partial.isAdmin !== undefined ? { is_admin: partial.isAdmin } : {}),
          ...(partial.isBanned !== undefined ? { is_banned: partial.isBanned } : {}),
          ...(partial.isRestricted !== undefined ? { is_restricted: partial.isRestricted } : {}),
        },
        { allowUnconfiguredFallback: true }
      );

      if (edgeRes.available) {
        if (edgeRes.data?.user) {
          this.upsertUserCache(mapUserRow(edgeRes.data.user));
        }
        return;
      }
    }

    const { data: rpcData, error: rpcErr } = await supabase.rpc(
      'admin_update_user_moderation_atomic',
      {
        p_target_user_id: userId,
        p_is_admin: partial.isAdmin !== undefined ? partial.isAdmin : null,
        p_is_banned: partial.isBanned !== undefined ? partial.isBanned : null,
        p_is_restricted: partial.isRestricted !== undefined ? partial.isRestricted : null,
      }
    );

    if (!rpcErr && rpcData) {
      const parsed = Array.isArray(rpcData) ? rpcData[0] : rpcData;
      if (parsed?.user) {
        this.upsertUserCache(mapUserRow(parsed.user));
      }
      return;
    }

    if (rpcErr && !isRpcMissingError(rpcErr)) {
      throw new Error(formatSupabaseError(rpcErr, 'فشل تحديث حالة الحساب.'));
    }

    const payload: Record<string, any> = { updated_at: new Date().toISOString() };
    if (partial.isAdmin !== undefined) payload.is_admin = partial.isAdmin;
    if (partial.isBanned !== undefined) payload.is_banned = partial.isBanned;
    if (partial.isRestricted !== undefined) payload.is_restricted = partial.isRestricted;

    const { data, error } = await supabase
      .from('users')
      .update(payload)
      .eq('id', userId)
      .select('*')
      .single();

    if (error) {
      throw new Error(formatSupabaseError(error, 'فشل تحديث حالة الحساب.'));
    }

    if (data) {
      this.upsertUserCache(mapUserRow(data));
    }
  }

  public async updateUserGovernance(
    userId: string,
    updates: {
      isVerifiedBadge?: boolean;
      userBadges?: string[];
      staffRole?: StaffRole;
      staffPermissions?: StaffPermissions;
    }
  ): Promise<UserAccount> {
    this.assertAuthenticatedSession('تحديث التوثيق والأوسمة وصلاحيات الإشراف');
    if (!userId) {
      throw new Error('معرّف المستخدم غير صالح.');
    }

    const cleanBadges =
      updates.userBadges !== undefined ? normalizeUserBadges(updates.userBadges) : undefined;
    const cleanRole =
      updates.staffRole !== undefined ? normalizeStaffRole(updates.staffRole) : undefined;
    const cleanPerms =
      updates.staffPermissions !== undefined
        ? normalizeStaffPermissions(updates.staffPermissions)
        : undefined;

    const rpcPayload: Record<string, unknown> = {
      p_target_user_id: userId,
      p_is_verified_badge:
        updates.isVerifiedBadge !== undefined ? Boolean(updates.isVerifiedBadge) : null,
      p_user_badges: cleanBadges !== undefined ? cleanBadges : null,
      p_staff_role: cleanRole !== undefined ? cleanRole : null,
      p_staff_permissions: cleanPerms !== undefined ? cleanPerms : null,
    };

    const { data, error } = await supabase.rpc('admin_update_user_governance', rpcPayload);

    if (error) {
      throw new Error(
        formatSupabaseError(error, 'فشل تحديث التوثيق والأوسمة وصلاحيات الإشراف.')
      );
    }

    const row = Array.isArray(data) ? data[0] : data;
    if (!row) {
      throw new Error('لم تُرجع قاعدة البيانات بيانات المستخدم المحدّثة.');
    }

    const mapped = mapUserRow(row);
    this.upsertUserCache(mapped);
    return mapped;
  }

  public async deleteUser(userId: string): Promise<void> {
    this.assertAuthenticatedSession('حذف الحساب');

    const edgeRes = await this.invokeAdminSyncAction(
      {
        action: 'delete_user',
        target_user_id: userId,
      },
      { allowUnconfiguredFallback: true }
    );

    if (edgeRes.available) {
      this.usersCache = this.usersCache.filter((u) => u.id !== userId);
      this.cardsCache = this.cardsCache.filter((c) => c.ownerId !== userId);
      this.notifyUserListeners();
      this.notifyCardListeners();
      return;
    }

    const { data: rpcData, error: rpcErr } = await supabase.rpc('admin_delete_user_atomic', {
      p_target_user_id: userId,
    });

    if (!rpcErr && rpcData) {
      const parsed = Array.isArray(rpcData) ? rpcData[0] : rpcData;
      const rawPublicAssets = parsed?.public_asset_urls ?? parsed?.public_asset_paths;
      const publicPaths: string[] = Array.isArray(rawPublicAssets)
        ? rawPublicAssets.filter((p: unknown): p is string => typeof p === 'string')
        : [];
      const proofPaths: string[] = Array.isArray(parsed?.proof_storage_paths)
        ? parsed.proof_storage_paths.filter((p: unknown): p is string => typeof p === 'string')
        : [];

      await Promise.all([
        ...publicPaths.map((p) => deleteImageFromStorage(p, 'public-assets').catch(() => {})),
        ...proofPaths.map((p) => deleteImageFromStorage(p, 'proofs').catch(() => {})),
      ]);

      this.usersCache = this.usersCache.filter((u) => u.id !== userId);
      this.cardsCache = this.cardsCache.filter((c) => c.ownerId !== userId);
      this.notifyUserListeners();
      this.notifyCardListeners();
      return;
    }

    if (rpcErr) {
      throw new Error(formatSupabaseError(rpcErr, 'فشل حذف الحساب من قاعدة البيانات.'));
    }

    throw new Error('لم تُرجع قاعدة البيانات تأكيد حذف الحساب.');
  }

  public async updateUserProfile(
    userId: string,
    name: string,
    avatarUrl: string,
    email?: string
  ): Promise<UserAccount> {
    this.assertAuthenticatedSession('تحديث الملف الشخصي');
    const validatedAvatar =
      assertSafePersistedImageUrl(avatarUrl, 'صورة الملف الشخصي') || DEFAULT_AVATAR_URL;

    const pendingSync = this.inFlightUserSyncs.get(userId);
    if (pendingSync) {
      try {
        await pendingSync;
      } catch {
        // Ignore
      }
    }

    const cached = this.usersCache.find((u) => u.id === userId);
    const verifiedAuthEmail = isCurrentEffectiveUserId(userId)
      ? (getCurrentAuthEmail() || '').trim().toLowerCase()
      : '';
    const resolvedEmail = verifiedAuthEmail || email || cached?.email || getCurrentAuthEmail() || '';
    const resolvedVerified = cached?.isEmailVerified ?? isCurrentAuthEmailVerified();

    const { data: existingRow, error: existingErr } = await supabase
      .from('users')
      .select('*')
      .eq('id', userId)
      .maybeSingle();

    if (existingErr) {
      throw new Error(formatSupabaseError(existingErr, 'تعذر قراءة بيانات الحساب قبل التحديث.'));
    }

    let synced: UserAccount;
    if (existingRow) {
      const updatePayload = buildSafeSelfProfileUpdatePayload({
        email: resolvedEmail || existingRow.email || '',
        name,
        avatarUrl: validatedAvatar,
        isEmailVerified: resolvedVerified,
      });

      const { data: updatedRow, error: updErr } = await supabase
        .from('users')
        .update(updatePayload)
        .eq('id', userId)
        .select('*')
        .single();

      if (updErr || !updatedRow) {
        if (isIdentityConflictError(updErr)) {
          throw new IdentityConflictError(resolvedEmail);
        }
        throw new Error(formatSupabaseError(updErr, 'فشل حفظ تعديلات الملف الشخصي في قاعدة البيانات.'));
      }

      synced = mapUserRow(updatedRow);
      if (Boolean(existingRow.is_admin ?? existingRow.isAdmin ?? false) && !synced.isAdmin) {
        synced.isAdmin = true;
      }
      this.upsertUserCache(synced);
    } else {
      synced = await this.syncFirebaseUser(
        {
          id: userId,
          email: resolvedEmail,
          name,
          avatarUrl: validatedAvatar,
          isEmailVerified: resolvedVerified,
          createdAt: cached?.createdAt ?? new Date().toISOString(),
        },
        {
          overrideName: name,
          overrideAvatar: validatedAvatar,
          fbEmail: resolvedEmail,
        }
      );
    }

    const { error: cardOwnerErr } = await supabase
      .from('cards')
      .update({ owner_name: name, owner_avatar: validatedAvatar })
      .eq('owner_id', userId);

    if (cardOwnerErr && !isColumnMismatchError(cardOwnerErr)) {
      console.warn('Could not update owner metadata on cards:', cardOwnerErr.message);
    } else if (!cardOwnerErr) {
      this.cardsCache = this.cardsCache.map((c) =>
        c.ownerId === userId ? { ...c, ownerName: name, ownerAvatar: validatedAvatar } : c
      );
      this.notifyCardListeners();
    }

    return synced;
  }

  // ==========================================================================
  // Cards CRUD & Individual Publishing
  // ==========================================================================

  public async fetchAllCards(options?: { preferAdminRpc?: boolean }): Promise<TestCard[]> {
    if (!isSupabaseConfigured) {
      return this.cardsCache;
    }

    let baseRows: any[] = [];
    let baseError: any = null;
    const { data, error } = await supabase
      .from('cards')
      .select('*')
      .order('created_at', { ascending: false });

    if (error) {
      baseError = error;
    } else if (Array.isArray(data)) {
      baseRows = data;
    }

    if (options?.preferAdminRpc && isCurrentAuthEmailVerified()) {
      try {
        const { data: adminRows, error: adminErr } = await supabase.rpc('admin_get_all_cards');
        if (!adminErr && Array.isArray(adminRows) && adminRows.length >= baseRows.length) {
          baseRows = adminRows;
          baseError = null;
        }
      } catch {
        // Non-fatal
      }
    }

    if (baseError && baseRows.length === 0) {
      throw new Error(formatSupabaseError(baseError, 'فشل جلب التطبيقات من قاعدة البيانات.'));
    }

    const mapped = sortByCreatedAtDesc(deduplicateById(baseRows.map(mapCardRow)));
    this.cardsCache = mapped;
    this.notifyCardListeners(mapped);
    return mapped;
  }

  public subscribeToCards(
    callback: (cards: TestCard[]) => void,
    onError?: (err: Error) => void,
    options?: { preferAdminRpc?: boolean }
  ) {
    this.cardListeners.add(callback);

    if (!isSupabaseConfigured) {
      callback(this.cardsCache);
      return () => {
        this.cardListeners.delete(callback);
      };
    }

    let active = true;
    let isFetching = false;
    let pendingRefetch = false;
    const fetchCards = async (fromRealtime = false) => {
      if (!active) return;
      if (isFetching) {
        if (fromRealtime) pendingRefetch = true;
        return;
      }
      isFetching = true;
      try {
        const mapped = await this.fetchAllCards({ preferAdminRpc: options?.preferAdminRpc });
        if (!active) return;
        callback(mapped);
      } catch (err: any) {
        if (active && !(err instanceof AuthSyncDiagnosticError)) {
          onError?.(err instanceof Error ? err : new Error('تعذر جلب التطبيقات.'));
        }
      } finally {
        isFetching = false;
        if (active && pendingRefetch) {
          pendingRefetch = false;
          void fetchCards(false);
        }
      }
    };

    void fetchCards(false);
    const poller = createAdaptivePoller(() => void fetchCards(false), POLL_INTERVAL_MS);

    let channel: ReturnType<typeof supabase.channel> | null = null;
    void (async () => {
      const jwtReady = await this.ensureRealtimeJwtReady({
        requireAuth: false,
        expectedUid: getCurrentAuthUid() || undefined,
      });
      if (!active || !jwtReady) return;

      const createdChannel = supabase
        .channel(`cards-realtime-${Math.random().toString(36).slice(2, 7)}`)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'cards' }, () => {
          void fetchCards(true);
        })
        .subscribe((status) => {
          if (!active) return;
          if (status === 'SUBSCRIBED') {
            poller.setIntervalMs(HEALTHY_BACKUP_POLL_MS);
          } else {
            poller.setIntervalMs(POLL_INTERVAL_MS);
          }
        });
      if (!active) {
        void supabase.removeChannel(createdChannel);
        return;
      }
      channel = createdChannel;
    })();

    return () => {
      active = false;
      pendingRefetch = false;
      this.cardListeners.delete(callback);
      poller.stop();
      if (channel) {
        void supabase.removeChannel(channel);
        channel = null;
      }
    };
  }

  public async publishIndividualCard(
    params: {
      cardId?: string;
      appIcon: string;
      appName: string;
      groupUrl: string;
      webOptInUrl: string;
      downloadUrl: string;
      onStageChange?: (stage: CreateCardStage) => void;
    }
  ): Promise<PublishIndividualCardResult> {
    return publishIndividualCardWithDeps(
      {
        assertAuthenticatedSession: (action) => this.assertAuthenticatedSession(action),
        isEmailVerified: () => isCurrentAuthEmailVerified(),
        callPublishRpc: async (args) =>
          supabase.rpc('publish_individual_card_atomic', args),
        onCardPublished: (card) => this.upsertCardCache(card),
      },
      params
    );
  }

  public async updateCard(cardId: string, partial: Partial<TestCard>): Promise<void> {
    this.assertAuthenticatedSession('تحديث بيانات التطبيق');

    const isStatusOnlyUpdate =
      partial.appName === undefined &&
      partial.appIcon === undefined &&
      partial.status === undefined &&
      (partial.isPinned !== undefined ||
        partial.isSuspended !== undefined ||
        partial.isPaused !== undefined);

    if (isStatusOnlyUpdate) {
      const { data: rpcData, error: rpcErr } = await supabase.rpc(
        'admin_update_card_status_atomic',
        {
          p_card_id: cardId,
          p_is_pinned: partial.isPinned !== undefined ? partial.isPinned : null,
          p_is_suspended: partial.isSuspended !== undefined ? partial.isSuspended : null,
          p_is_paused: partial.isPaused !== undefined ? partial.isPaused : null,
        }
      );

      if (!rpcErr && rpcData) {
        const row = Array.isArray(rpcData) ? rpcData[0] : rpcData;
        if (row) {
          this.upsertCardCache(mapCardRow(row));
        }
        return;
      }

      if (rpcErr && !isRpcMissingError(rpcErr)) {
        throw new Error(formatSupabaseError(rpcErr, 'فشل تحديث بيانات البطاقة في السحابة.'));
      }
    }

    const payload: Record<string, any> = {};
    if (partial.appName !== undefined) payload.app_name = partial.appName;
    if (partial.appIcon !== undefined) {
      assertSafePersistedImageUrl(partial.appIcon, 'أيقونة التطبيق');
      payload.app_icon_url = partial.appIcon;
    }
    if (partial.isPaused !== undefined) payload.is_paused = partial.isPaused;
    if (partial.isPinned !== undefined) payload.is_pinned = partial.isPinned;
    if (partial.isSuspended !== undefined) {
      payload.is_suspended = partial.isSuspended;
      payload.status = partial.isSuspended ? 'suspended' : 'available';
    }
    if (partial.status !== undefined) payload.status = partial.status;

    if (Object.keys(payload).length === 0) return;

    const { data, error } = await supabase
      .from('cards')
      .update(payload)
      .eq('id', cardId)
      .select('*')
      .maybeSingle();

    if (error) {
      throw new Error(formatSupabaseError(error, 'فشل تحديث بيانات البطاقة في السحابة.'));
    }

    if (data) {
      this.upsertCardCache(mapCardRow(data));
    }
  }

  public async deleteCardWithCascade(cardId: string): Promise<void> {
    this.assertAuthenticatedSession('حذف التطبيق');

    const edgeRes = await this.invokeAdminSyncAction(
      {
        action: 'delete_card',
        card_id: cardId,
      },
      { allowUnconfiguredFallback: true }
    );

    if (edgeRes.available) {
      this.cardsCache = this.cardsCache.filter((c) => c.id !== cardId);
      this.reviewsCache = this.reviewsCache.filter((rv) => rv.targetCardId !== cardId);
      this.notifyCardListeners();
      this.notifyReviewListeners();
      return;
    }

    const targetCard = this.cardsCache.find((c) => c.id === cardId);
    const fallbackIconUrl = targetCard?.appIcon || '';

    const { data, error } = await supabase.rpc('delete_card_with_cascade_atomic', {
      p_card_id: cardId,
    });

    if (error) {
      throw new Error(formatSupabaseError(error, 'فشل حذف التطبيق وبياناته المرتبطة.'));
    }

    const parsed = Array.isArray(data) ? data[0] : data;
    const previousIconUrl = String(parsed?.previous_icon_url || fallbackIconUrl || '').trim();
    const proofPaths: string[] = Array.isArray(parsed?.proof_storage_paths)
      ? parsed.proof_storage_paths.filter((p: unknown): p is string => typeof p === 'string')
      : [];

    if (
      previousIconUrl &&
      (previousIconUrl.includes('/storage/v1/object/') || isStorageRelativePath(previousIconUrl))
    ) {
      await deleteImageFromStorage(previousIconUrl, 'public-assets').catch(() => {});
    }

    if (proofPaths.length > 0) {
      await Promise.all(
        proofPaths.map((p) => deleteImageFromStorage(p, 'proofs').catch(() => {}))
      );
    }

    this.cardsCache = this.cardsCache.filter((c) => c.id !== cardId);
    this.reviewsCache = this.reviewsCache.filter((rv) => rv.targetCardId !== cardId);
    this.notifyCardListeners();
    this.notifyReviewListeners();
  }

  // ==========================================================================
  // Individual Star System, Wallet, Tasks, Proofs, Violations & Admin
  // ==========================================================================

  public async getStarSystemSettings(): Promise<StarSystemSettings> {
    if (!isSupabaseConfigured) return DEFAULT_STAR_SYSTEM_SETTINGS;
    try {
      const { data, error } = await supabase.rpc('get_star_system_settings');
      if (error || !data) {
        return DEFAULT_STAR_SYSTEM_SETTINGS;
      }
      const row = Array.isArray(data) ? data[0] : data;
      return mapStarSettingsRow(row);
    } catch {
      return DEFAULT_STAR_SYSTEM_SETTINGS;
    }
  }

  public async adminUpdateStarSystemSettings(
    settings: StarSystemSettings
  ): Promise<StarSystemSettings> {
    this.assertAuthenticatedSession('تحديث إعدادات نظام النجوم');
    const { data, error } = await supabase.rpc('admin_update_star_system_settings', {
      p_publish_reward_stars: Math.round(settings.publishRewardStars),
      p_download_proof_reward_stars: Math.round(settings.downloadProofRewardStars),
      p_daily_proof_reward_stars: Math.round(settings.dailyProofRewardStars),
      p_missed_day_penalty_stars: Math.round(settings.missedDayPenaltyStars),
      p_commitment_bonus_stars: Math.round(settings.commitmentBonusStars),
      p_commitment_points_per_clean_run: Math.round(settings.commitmentPointsPerCleanRun),
      p_grace_days_before_card_delete: Math.round(settings.graceDaysBeforeCardDelete),
      p_max_violations_before_freeze: Math.round(settings.maxViolationsBeforeFreeze),
      p_testing_duration_days: Math.round(settings.testingDurationDays),
      p_badge_rules: {
        committed_tester_points: Math.round(settings.badgeRules.committedTesterPoints),
        trusted_tester_points: Math.round(settings.badgeRules.trustedTesterPoints),
        testing_expert_points: Math.round(settings.badgeRules.testingExpertPoints),
        zero_violation_runs: Math.round(settings.badgeRules.zeroViolationRuns),
      },
    });
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'فشل حفظ إعدادات نظام النجوم.'));
    }
    const row = Array.isArray(data) ? data[0] : data;
    return mapStarSettingsRow(row);
  }

  public async getMyIndividualTestingState(): Promise<MyIndividualTestingState> {
    this.assertAuthenticatedSession('جلب حالة الاختبارات والمحفظة');
    const { data, error } = await supabase.rpc('get_my_individual_testing_state');
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر جلب بيانات المحفظة والاختبارات الفردية.'));
    }
    const raw: any = Array.isArray(data) ? data[0] : data;
    return {
      authenticated: Boolean(raw.authenticated),
      serverNow: String(raw.server_now ?? new Date().toISOString()),
      serverUtcDate: String(raw.server_utc_date ?? new Date().toISOString().slice(0, 10)),
      settings: mapStarSettingsRow(raw.settings),
      wallet: mapWalletRow(raw.wallet),
      tasks: Array.isArray(raw.tasks) ? raw.tasks.map(mapTaskRow) : [],
      myProofs: Array.isArray(raw.my_proofs) ? raw.my_proofs.map(mapProofRow) : [],
      incomingProofs: Array.isArray(raw.incoming_proofs)
        ? raw.incoming_proofs.map(mapProofRow)
        : [],
      transactions: Array.isArray(raw.transactions)
        ? raw.transactions.map(mapTransactionRow)
        : [],
      transfers: Array.isArray(raw.transfers) ? raw.transfers.map(mapTransferRow) : [],
      violations: Array.isArray(raw.violations) ? raw.violations.map(mapViolationRow) : [],
    };
  }

  public async startIndividualTestTask(cardId: string): Promise<StartIndividualTestResult> {
    this.assertAuthenticatedSession('بدء اختبار التطبيق');
    const { data, error } = await supabase.rpc('start_individual_test_task_atomic', {
      p_card_id: cardId,
    });
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر بدء مهمة الاختبار على هذا التطبيق.'));
    }
    const raw: any = Array.isArray(data) ? data[0] : data;
    return {
      started: Boolean(raw.started),
      alreadyExists: Boolean(raw.already_exists),
      insufficientBalance: Boolean(raw.insufficient_balance),
      requiredStars: raw.required_stars !== undefined ? Number(raw.required_stars) : undefined,
      availableStars: raw.available_stars !== undefined ? Number(raw.available_stars) : undefined,
      message: raw.message ?? undefined,
      task: raw.task ? mapTaskRow(raw.task) : undefined,
    };
  }

  public async recordIndividualTaskStep(
    taskId: string,
    step: 'google_group' | 'web_opt_in' | 'play_store_click'
  ): Promise<IndividualTestTask> {
    this.assertAuthenticatedSession('توثيق خطوة الاختبار');
    const { data, error } = await supabase.rpc('record_individual_task_step_atomic', {
      p_task_id: taskId,
      p_step: step,
    });
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر حفظ خطوة الاختبار في الخادم.'));
    }
    const row = Array.isArray(data) ? data[0] : data;
    return mapTaskRow(row);
  }

  public async submitIndividualProof(params: {
    taskId: string;
    proofKind: 'download' | 'daily';
    storagePath: string;
    fileHash: string;
    note?: string;
  }): Promise<IndividualProof> {
    this.assertAuthenticatedSession('رفع إثبات الاختبار');
    const { data, error } = await supabase.rpc('submit_individual_proof_atomic', {
      p_task_id: params.taskId,
      p_proof_kind: params.proofKind,
      p_storage_path: params.storagePath,
      p_file_hash: params.fileHash,
      p_note: params.note?.trim() || null,
    });
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر تسجيل الإثبات في قاعدة البيانات.'));
    }
    const row = Array.isArray(data) ? data[0] : data;
    return mapProofRow(row);
  }

  public async reviewIndividualProof(params: {
    proofId: string;
    decision: 'accepted' | 'rejected';
    rejectionReason?: string;
  }): Promise<{ proof: IndividualProof; rewardPaid: number; commitmentBonus: number }> {
    this.assertAuthenticatedSession('مراجعة إثبات الاختبار');
    const { data, error } = await supabase.rpc('review_individual_proof_atomic', {
      p_proof_id: params.proofId,
      p_decision: params.decision,
      p_rejection_reason: params.rejectionReason?.trim() || null,
    });
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر تنفيذ قرار مراجعة الإثبات.'));
    }
    const raw: any = Array.isArray(data) ? data[0] : data;
    return {
      proof: mapProofRow(raw.proof),
      rewardPaid: Number(raw.reward_paid ?? 0),
      commitmentBonus: Number(raw.commitment_bonus ?? 0),
    };
  }

  public async adminGetStarDashboardState(): Promise<AdminStarDashboardState> {
    this.assertAuthenticatedSession('جلب بيانات إدارة النجوم');
    const { data, error } = await supabase.rpc('admin_get_star_dashboard_state');
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر جلب بيانات لوحة تحكم النجوم.'));
    }
    const raw: any = Array.isArray(data) ? data[0] : data;
    return {
      settings: mapStarSettingsRow(raw.settings),
      wallets: Array.isArray(raw.wallets) ? raw.wallets.map(mapWalletRow) : [],
      pendingProofs: Array.isArray(raw.pending_proofs)
        ? raw.pending_proofs.map(mapProofRow)
        : [],
      activeTasks: Array.isArray(raw.active_tasks) ? raw.active_tasks.map(mapTaskRow) : [],
      transactions: Array.isArray(raw.transactions)
        ? raw.transactions.map(mapTransactionRow)
        : [],
      transfers: Array.isArray(raw.transfers) ? raw.transfers.map(mapTransferRow) : [],
      violations: Array.isArray(raw.violations) ? raw.violations.map(mapViolationRow) : [],
      deletedCards: Array.isArray(raw.deleted_cards) ? raw.deleted_cards.map(mapCardRow) : [],
      auditLogs: Array.isArray(raw.audit_logs) ? raw.audit_logs.map(mapAuditLogRow) : [],
    };
  }

  public async adminUnfreezeUser(targetUserId: string, note?: string): Promise<UserWallet> {
    this.assertAuthenticatedSession('فك تجميد الحساب');
    const { data, error } = await supabase.rpc('admin_unfreeze_user_atomic', {
      p_target_user_id: targetUserId,
      p_note: note?.trim() || null,
    });
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر فك تجميد الحساب.'));
    }
    const row = Array.isArray(data) ? data[0] : data;
    return mapWalletRow(row);
  }

  public async adminRestoreCard(cardId: string, note?: string): Promise<TestCard> {
    this.assertAuthenticatedSession('استعادة البطاقة المحذوفة');
    const { data, error } = await supabase.rpc('admin_restore_card_atomic', {
      p_card_id: cardId,
      p_note: note?.trim() || null,
    });
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر استعادة البطاقة المحذوفة.'));
    }
    const row = Array.isArray(data) ? data[0] : data;
    const mapped = mapCardRow(row);
    this.upsertCardCache(mapped);
    return mapped;
  }

  public async adminAdjustUserStars(
    targetUserId: string,
    delta: number,
    reason: string
  ): Promise<UserWallet> {
    this.assertAuthenticatedSession('تعديل رصيد النجوم');
    const { data, error } = await supabase.rpc('admin_adjust_user_stars_atomic', {
      p_target_user_id: targetUserId,
      p_delta: Math.round(delta),
      p_reason: reason.trim() || 'تعديل إداري لرصيد النجوم',
    });
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر تعديل رصيد النجوم.'));
    }
    const row = Array.isArray(data) ? data[0] : data;
    return mapWalletRow(row);
  }

  public async adminAuditIdentityAndStorageSummary(): Promise<IdentityAuditSummary> {
    this.assertAuthenticatedSession('فحص تكامل الهويات والتخزين السحابي');
    const { data, error } = await supabase.rpc('admin_audit_identity_and_storage_summary');
    if (error || !data) {
      throw new Error(
        formatSupabaseError(error, 'تعذر تشغيل تدقيق تكامل الهويات والتخزين السحابي.')
      );
    }
    const raw: any = Array.isArray(data) ? data[0] : data;
    return {
      audited_at: raw.audited_at ? String(raw.audited_at) : undefined,
      duplicate_emails: Array.isArray(raw.duplicate_emails) ? raw.duplicate_emails : [],
      admin_accounts: Array.isArray(raw.admin_accounts) ? raw.admin_accounts : [],
      identity_mappings_count: Number(raw.identity_mappings_count ?? 0),
      recovery_keys_summary: {
        total: Number(raw.recovery_keys_summary?.total ?? 0),
        active_unconsumed: Number(raw.recovery_keys_summary?.active_unconsumed ?? 0),
        consumed: Number(raw.recovery_keys_summary?.consumed ?? 0),
        expired_unconsumed: Number(raw.recovery_keys_summary?.expired_unconsumed ?? 0),
      },
      orphan_records: {
        cards_without_owner: Number(raw.orphan_records?.cards_without_owner ?? 0),
        wallets_without_user: Number(raw.orphan_records?.wallets_without_user ?? 0),
        tasks_without_card_or_users: Number(raw.orphan_records?.tasks_without_card_or_users ?? 0),
        proofs_without_task: Number(raw.orphan_records?.proofs_without_task ?? 0),
        notifications_without_user: Number(raw.orphan_records?.notifications_without_user ?? 0),
      },
      storage_buckets: Array.isArray(raw.storage_buckets) ? raw.storage_buckets : [],
      storage_objects_summary: Array.isArray(raw.storage_objects_summary)
        ? raw.storage_objects_summary
        : [],
      unreferenced_storage_summary: Array.isArray(raw.unreferenced_storage_summary)
        ? raw.unreferenced_storage_summary
        : [],
    };
  }

  public async adminInspectIdentityConflicts(): Promise<IdentityConflictInspection> {
    this.assertAuthenticatedSession('فحص تعارضات الهوية');
    const { data, error } = await supabase.rpc('admin_inspect_identity_conflicts');
    if (error || !data) {
      throw new Error(formatSupabaseError(error, 'تعذر فحص تعارضات الهوية في قاعدة البيانات.'));
    }
    const raw: any = Array.isArray(data) ? data[0] : data;
    return {
      total_users: Number(raw.total_users ?? 0),
      admin_users: Number(raw.admin_users ?? 0),
      empty_email_users: Number(raw.empty_email_users ?? 0),
      duplicate_email_groups: Array.isArray(raw.duplicate_email_groups)
        ? raw.duplicate_email_groups
        : [],
      orphan_cards: Number(raw.orphan_cards ?? 0),
      orphan_wallets: Number(raw.orphan_wallets ?? 0),
      has_idx_users_email_unique: Boolean(raw.has_idx_users_email_unique),
      backup_schema_ready: Boolean(raw.backup_schema_ready),
      backed_up_tables: Array.isArray(raw.backed_up_tables) ? raw.backed_up_tables : [],
      missing_public_tables_in_backup: Array.isArray(raw.missing_public_tables_in_backup)
        ? raw.missing_public_tables_in_backup
        : [],
    };
  }

  public subscribeToIndividualStarUpdates(userId: string, onRefresh: () => void): () => void {
    if (
      !isSupabaseConfigured ||
      !userId ||
      !isCurrentEffectiveUserId(userId) ||
      !isCurrentAuthEmailVerified()
    ) {
      return () => {};
    }

    let active = true;
    let debounceTimer: ReturnType<typeof setTimeout> | null = null;
    const trigger = () => {
      if (!active) return;
      if (debounceTimer) clearTimeout(debounceTimer);
      debounceTimer = setTimeout(() => {
        if (active) onRefresh();
      }, 250);
    };

    const poller = createAdaptivePoller(trigger, POLL_INTERVAL_MS);
    let channel: ReturnType<typeof supabase.channel> | null = null;
    void (async () => {
      const jwtReady = await this.ensureRealtimeJwtReady({
        requireAuth: true,
        expectedUid: getCurrentAuthUid() || userId,
      });
      if (!active || !jwtReady) return;

      const createdChannel = supabase
        .channel(`star-system-${userId}-${Math.random().toString(36).slice(2, 6)}`)
        .on(
          'postgres_changes',
          { event: '*', schema: 'public', table: 'user_wallets', filter: `user_id=eq.${userId}` },
          trigger
        )
        .on(
          'postgres_changes',
          { event: '*', schema: 'public', table: 'individual_test_tasks' },
          trigger
        )
        .on(
          'postgres_changes',
          { event: '*', schema: 'public', table: 'individual_proofs' },
          trigger
        )
        .on(
          'postgres_changes',
          { event: '*', schema: 'public', table: 'star_system_settings' },
          trigger
        )
        .on(
          'postgres_changes',
          { event: '*', schema: 'public', table: 'user_violations', filter: `user_id=eq.${userId}` },
          trigger
        )
        .subscribe((status) => {
          if (!active) return;
          if (status === 'SUBSCRIBED') {
            poller.setIntervalMs(HEALTHY_BACKUP_POLL_MS);
          } else {
            poller.setIntervalMs(POLL_INTERVAL_MS);
          }
        });
      if (!active) {
        void supabase.removeChannel(createdChannel);
        return;
      }
      channel = createdChannel;
    })();

    return () => {
      active = false;
      if (debounceTimer) clearTimeout(debounceTimer);
      poller.stop();
      if (channel) {
        void supabase.removeChannel(channel);
        channel = null;
      }
    };
  }

  // ==========================================================================
  // Reviews & Notifications
  // ==========================================================================

  public subscribeToReviews(callback: (reviews: UserReview[]) => void, onError?: (err: Error) => void) {
    this.reviewListeners.add(callback);

    if (!isSupabaseConfigured) {
      callback(this.reviewsCache);
      return () => {
        this.reviewListeners.delete(callback);
      };
    }

    let active = true;
    let isFetching = false;
    let pendingRefetch = false;
    const fetchReviews = async (fromRealtime = false) => {
      if (!active) return;
      if (isFetching) {
        if (fromRealtime) pendingRefetch = true;
        return;
      }
      isFetching = true;
      try {
        const { data, error } = await supabase
          .from('reviews')
          .select('*')
          .order('created_at', { ascending: false });
        if (!active) return;
        if (error) {
          onError?.(new Error(formatSupabaseError(error, 'تعذر تحديث سجل التقييمات.')));
          return;
        }
        const mapped = sortByCreatedAtDesc(deduplicateById((data || []).map(mapReviewRow)));
        this.reviewsCache = mapped;
        callback(mapped);
      } catch (err: any) {
        if (active && !(err instanceof AuthSyncDiagnosticError)) {
          onError?.(err instanceof Error ? err : new Error('تعذر جلب التقييمات.'));
        }
      } finally {
        isFetching = false;
        if (active && pendingRefetch) {
          pendingRefetch = false;
          void fetchReviews(false);
        }
      }
    };

    void fetchReviews(false);
    const poller = createAdaptivePoller(() => void fetchReviews(false), POLL_INTERVAL_MS);

    let channel: ReturnType<typeof supabase.channel> | null = null;
    void (async () => {
      const jwtReady = await this.ensureRealtimeJwtReady({
        requireAuth: false,
        expectedUid: getCurrentAuthUid() || undefined,
      });
      if (!active || !jwtReady) return;

      const createdChannel = supabase
        .channel(`reviews-realtime-${Math.random().toString(36).slice(2, 7)}`)
        .on('postgres_changes', { event: '*', schema: 'public', table: 'reviews' }, () => {
          void fetchReviews(true);
        })
        .subscribe((status) => {
          if (!active) return;
          if (status === 'SUBSCRIBED') {
            poller.setIntervalMs(HEALTHY_BACKUP_POLL_MS);
          } else {
            poller.setIntervalMs(POLL_INTERVAL_MS);
          }
        });
      if (!active) {
        void supabase.removeChannel(createdChannel);
        return;
      }
      channel = createdChannel;
    })();

    return () => {
      active = false;
      pendingRefetch = false;
      this.reviewListeners.delete(callback);
      poller.stop();
      if (channel) {
        void supabase.removeChannel(channel);
        channel = null;
      }
    };
  }

  public subscribeToNotifications(
    userId: string,
    callback: (notifs: NotificationItem[]) => void,
    onError?: (err: Error) => void
  ) {
    if (
      !isSupabaseConfigured ||
      !userId ||
      !isCurrentEffectiveUserId(userId) ||
      !isCurrentAuthEmailVerified()
    ) {
      callback([]);
      return () => {};
    }

    if (!this.notificationListeners.has(userId)) {
      this.notificationListeners.set(userId, new Set());
    }
    this.notificationListeners.get(userId)!.add(callback);

    let active = true;
    let isFetching = false;
    let pendingRefetch = false;
    let channel: ReturnType<typeof supabase.channel> | null = null;

    const fetchNotifs = async (fromRealtime = false) => {
      if (!active) return;
      if (isFetching) {
        if (fromRealtime) pendingRefetch = true;
        return;
      }
      isFetching = true;
      try {
        const { data, error } = await supabase
          .from('notifications')
          .select('*')
          .eq('user_id', userId)
          .order('created_at', { ascending: false });
        if (!active) return;
        if (error) {
          onError?.(new Error(formatSupabaseError(error, 'تعذر تحديث الإشعارات.')));
          return;
        }
        const sorted = sortByCreatedAtDesc(
          deduplicateById((data || []).map(mapNotificationRow)).filter(
            (n) => n.recipientId === userId
          )
        );
        this.notificationsCache = deduplicateById([
          ...sorted,
          ...this.notificationsCache.filter((n) => n.recipientId !== userId),
        ]);
        callback(sorted);
      } catch (err: any) {
        if (active) onError?.(err instanceof Error ? err : new Error('تعذر جلب الإشعارات.'));
      } finally {
        isFetching = false;
        if (active && pendingRefetch) {
          pendingRefetch = false;
          void fetchNotifs(false);
        }
      }
    };

    void fetchNotifs(false);
    const poller = createAdaptivePoller(() => void fetchNotifs(false), POLL_INTERVAL_MS);

    void (async () => {
      try {
        const jwtReady = await this.ensureRealtimeJwtReady({
          requireAuth: true,
          expectedUid: getCurrentAuthUid() || userId,
        });
        if (!active || !jwtReady) return;
        const createdChannel = supabase
          .channel(`notifs-realtime-${userId}-${Math.random().toString(36).slice(2, 6)}`)
          .on(
            'postgres_changes',
            {
              event: '*',
              schema: 'public',
              table: 'notifications',
              filter: `user_id=eq.${userId}`,
            },
            () => {
              void fetchNotifs(true);
            }
          )
          .subscribe((status) => {
            if (!active) return;
            if (status === 'SUBSCRIBED') {
              poller.setIntervalMs(HEALTHY_BACKUP_POLL_MS);
            } else {
              poller.setIntervalMs(POLL_INTERVAL_MS);
            }
          });
        if (!active) {
          void supabase.removeChannel(createdChannel);
          return;
        }
        channel = createdChannel;
      } catch {
        // Non-fatal
      }
    })();

    return () => {
      active = false;
      pendingRefetch = false;
      this.notificationListeners.get(userId)?.delete(callback);
      poller.stop();
      if (channel) {
        void supabase.removeChannel(channel);
        channel = null;
      }
    };
  }

  public async addNotification(
    notif: Omit<NotificationItem, 'id' | 'createdAt' | 'isRead'>
  ): Promise<NotificationItem> {
    this.assertAuthenticatedSession('إرسال الإشعار');

    const id = `notif_${Date.now()}_${Math.random().toString(36).substring(2, 6)}`;
    const createdAt = new Date().toISOString();
    const created: NotificationItem = {
      id,
      recipientId: notif.recipientId,
      title: notif.title,
      message: notif.message,
      type: notif.type,
      isRead: false,
      createdAt,
      playSound: notif.playSound,
    };

    const { error } = await supabase.from('notifications').insert({
      id,
      user_id: notif.recipientId,
      title: notif.title,
      body: notif.message,
      type: notif.type,
      is_read: false,
      created_at: createdAt,
    });

    if (error) {
      const code = String(error.code || '');
      const msg = String(error.message || '').toLowerCase();
      if (code === '42501' || code === 'PGRST301' || msg.includes('row-level security')) {
        return created;
      }
      throw new Error(formatSupabaseError(error, 'فشل إرسال الإشعار إلى الخادم.'));
    }

    if (isCurrentEffectiveUserId(notif.recipientId)) {
      this.notificationsCache = deduplicateById([created, ...this.notificationsCache]);
      this.notifyNotificationListeners(notif.recipientId);
      if (notif.playSound !== false) {
        playNotificationChime(notif.type === 'uninstall_warning' ? 'error' : notif.type);
      }
    }

    return created;
  }

  public async markNotificationsRead(userId: string): Promise<void> {
    this.assertAuthenticatedSession('تحديث حالة الإشعارات');

    const { error } = await supabase
      .from('notifications')
      .update({ is_read: true })
      .eq('user_id', userId)
      .eq('is_read', false);

    if (error) {
      throw new Error(formatSupabaseError(error, 'فشل تحديث حالة قراءة الإشعارات.'));
    }

    this.notificationsCache = this.notificationsCache.map((n) =>
      n.recipientId === userId ? { ...n, isRead: true } : n
    );
    this.notifyNotificationListeners(userId);
  }

  // ==========================================================================
  // Announcement Marquee Settings (app_ui_settings)
  // ==========================================================================

  public async getAnnouncementMarqueeSettings(): Promise<AnnouncementMarqueeSettings> {
    if (!isSupabaseConfigured) {
      return DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS;
    }
    try {
      const { data, error } = await supabase
        .from('app_ui_settings')
        .select('is_enabled, marquee_text, text_color, background_color, border_color, border_width, duration_seconds')
        .eq('id', 'announcement_marquee')
        .maybeSingle();

      if (error || !data) {
        return DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS;
      }

      return normalizeAnnouncementMarqueeSettings(data);
    } catch {
      return DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS;
    }
  }

  public async saveAnnouncementMarqueeSettings(
    settings: AnnouncementMarqueeSettings
  ): Promise<AnnouncementMarqueeSettings> {
    this.assertAuthenticatedSession('حفظ إعدادات شريط الإعلانات');
    const clean = normalizeAnnouncementMarqueeSettings(settings);
    if (!isSupabaseConfigured) {
      throw new Error('تعذر حفظ الإعدادات لأن الاتصال بقاعدة البيانات غير مهيأ حالياً.');
    }

    const { error } = await supabase
      .from('app_ui_settings')
      .upsert(
        {
          id: 'announcement_marquee',
          is_enabled: clean.isEnabled,
          marquee_text: clean.text,
          text_color: clean.textColor,
          background_color: clean.backgroundColor,
          border_color: clean.borderColor,
          border_width: clean.borderWidth,
          duration_seconds: clean.durationSeconds,
          updated_at: new Date().toISOString(),
          updated_by: getEffectiveSessionUserId() || getCurrentAuthUid() || null,
        },
        { onConflict: 'id' }
      );

    if (error) {
      throw new Error(formatSupabaseError(error, 'تعذر حفظ إعدادات شريط الإعلانات.'));
    }

    return clean;
  }

  public subscribeToAnnouncementMarqueeSettings(
    callback: (settings: AnnouncementMarqueeSettings) => void
  ): () => void {
    if (!isSupabaseConfigured) {
      return () => {};
    }

    let active = true;
    let channel: ReturnType<typeof supabase.channel> | null = null;
    void (async () => {
      const jwtReady = await this.ensureRealtimeJwtReady({
        requireAuth: false,
        expectedUid: getCurrentAuthUid() || undefined,
      });
      if (!active || !jwtReady) return;

      const createdChannel = supabase
        .channel('app-ui-announcement-marquee')
        .on(
          'postgres_changes',
          {
            event: '*',
            schema: 'public',
            table: 'app_ui_settings',
            filter: 'id=eq.announcement_marquee',
          },
          (payload) => {
            if (payload.eventType === 'DELETE') {
              callback(DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS);
              return;
            }
            if (payload.new && typeof payload.new === 'object') {
              callback(
                normalizeAnnouncementMarqueeSettings(payload.new as Record<string, unknown>)
              );
            }
          }
        )
        .subscribe();
      if (!active) {
        void supabase.removeChannel(createdChannel);
        return;
      }
      channel = createdChannel;
    })();

    return () => {
      active = false;
      if (channel) {
        void supabase.removeChannel(channel);
        channel = null;
      }
    };
  }
}

export const supabaseData = new SupabaseDataService();