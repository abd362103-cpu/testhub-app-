import type { User as SupabaseAuthUser } from '@supabase/supabase-js';
import {
  AuthSyncDiagnosticError,
  isSupabaseConfigured,
  isSupabaseUserEmailVerified,
  setActiveSupabaseAuthSession,
  supabase,
} from './supabase';
import { supabaseData } from './supabaseDataService';
import { compressAndUploadImage, isValidPersistedImageUrl } from './imageService';
import type { UserAccount } from '../types';

const FALLBACK_AVATAR =
  'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=120&auto=format&fit=crop&q=80';

function getSafeHttpAvatar(avatarUrl?: string): string | undefined {
  if (!avatarUrl || typeof avatarUrl !== 'string') return undefined;
  const trimmed = avatarUrl.trim();
  if (!isValidPersistedImageUrl(trimmed)) return undefined;
  if ((trimmed.startsWith('https://') || trimmed.startsWith('http://')) && trimmed.length <= 2048) {
    return trimmed;
  }
  return undefined;
}

function clampName(name?: string): string {
  const cleaned = (name || '').trim();
  if (!cleaned) return 'مطور TestHub';
  return cleaned.slice(0, 100);
}

function clampAvatarUrl(avatarUrl?: string): string {
  const safe = getSafeHttpAvatar(avatarUrl);
  return (safe || FALLBACK_AVATAR).slice(0, 2048);
}

function ensureOnline() {
  if (typeof navigator !== 'undefined' && navigator.onLine === false) {
    throw new Error('لا يوجد اتصال بالإنترنت. يرجى التحقق من الشبكة والمحاولة مجدداً.');
  }
}

function requireSupabaseConfigured() {
  if (!isSupabaseConfigured) {
    throw new Error(
      'إعدادات Supabase غير مكتملة. يرجى التحقق من VITE_SUPABASE_URL و VITE_SUPABASE_ANON_KEY.'
    );
  }
}

function getRedirectOrigin(): string | undefined {
  if (typeof window === 'undefined' || !window.location?.origin) {
    return undefined;
  }
  return window.location.origin;
}

export function extractSupabaseUserMetadata(authUser: SupabaseAuthUser): {
  name?: string;
  avatarUrl?: string;
  email: string;
} {
  const meta = (authUser.user_metadata || {}) as Record<string, unknown>;
  const rawName =
    typeof meta.full_name === 'string' && meta.full_name.trim()
      ? meta.full_name.trim()
      : typeof meta.name === 'string' && meta.name.trim()
        ? meta.name.trim()
        : undefined;

  const rawAvatarCandidate =
    typeof meta.avatar_url === 'string' && meta.avatar_url.trim()
      ? meta.avatar_url.trim()
      : typeof meta.picture === 'string' && meta.picture.trim()
        ? meta.picture.trim()
        : undefined;

  return {
    name: rawName ? clampName(rawName) : undefined,
    avatarUrl: getSafeHttpAvatar(rawAvatarCandidate),
    email: (authUser.email || '').trim().toLowerCase(),
  };
}

export async function syncVerifiedSupabaseUserToAccountsStore(
  authUser: SupabaseAuthUser,
  defaultAvatar: string = FALLBACK_AVATAR,
  overrideName?: string,
  overrideAvatar?: string
): Promise<UserAccount> {
  requireSupabaseConfigured();

  if (!authUser?.id) {
    throw new AuthSyncDiagnosticError({
      stage: 'supabase_auth',
      code: 'MISSING_AUTH_UID',
      userMessage: 'معرّف المستخدم مفقود ولا يمكن مزامنة الحساب بدونه.',
    });
  }

  if (authUser.is_anonymous || authUser.app_metadata?.provider === 'anonymous') {
    throw new AuthSyncDiagnosticError({
      stage: 'supabase_auth',
      code: 'ANONYMOUS_USER_FORBIDDEN',
      userMessage: 'الحسابات المجهولة غير مسموحة؛ يرجى تسجيل الدخول بحساب حقيقي ومؤكد.',
    });
  }

  if (!isSupabaseUserEmailVerified(authUser)) {
    throw new AuthSyncDiagnosticError({
      stage: 'supabase_auth',
      code: 'EMAIL_VERIFICATION_REQUIRED',
      userMessage: 'يجب تأكيد البريد الإلكتروني أولاً قبل مزامنة الحساب.',
    });
  }

  const meta = extractSupabaseUserMetadata(authUser);
  const rawEmail = meta.email.slice(0, 254);
  if (
    !rawEmail ||
    rawEmail === 'developer@testhub.local' ||
    !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(rawEmail)
  ) {
    throw new AuthSyncDiagnosticError({
      stage: 'supabase_auth',
      code: 'INVALID_USER_EMAIL',
      userMessage: 'لا يحتوي الحساب على بريد إلكتروني صالح وموثق لإتمام المزامنة.',
    });
  }

  const safeOverrideAvatar = getSafeHttpAvatar(overrideAvatar);
  const resolvedAvatar = clampAvatarUrl(safeOverrideAvatar || meta.avatarUrl || defaultAvatar);
  const rawOverrideName = (overrideName || '').trim();
  const resolvedName = clampName(rawOverrideName || meta.name || 'مطور TestHub');

  return await supabaseData.syncSupabaseUser(
    {
      id: authUser.id,
      email: rawEmail,
      name: resolvedName,
      avatarUrl: resolvedAvatar,
      isEmailVerified: true,
      isAdmin: false,
      isBanned: false,
      isRestricted: false,
      createdAt: authUser.created_at || new Date().toISOString(),
    },
    {
      defaultAvatar,
      overrideName: rawOverrideName ? clampName(rawOverrideName) : undefined,
      overrideAvatar: safeOverrideAvatar,
      authDisplayName: meta.name,
      authPhotoUrl: meta.avatarUrl,
      authEmail: rawEmail,
    }
  );
}

export type SupabaseAuthOperationResult =
  | { status: 'verified'; user: UserAccount }
  | { status: 'verification_required'; email: string };

export type SupabaseResendVerificationResult =
  | { status: 'sent'; email: string }
  | { status: 'already_verified'; user: UserAccount }
  | { status: 'requires_email' };

export const supabaseAuthService = {
  syncVerifiedUser: syncVerifiedSupabaseUserToAccountsStore,
  getUserAccount: (userId: string) => supabaseData.getUserProfile(userId),
  updateUserProfile: (userId: string, name: string, avatarUrl: string, email?: string) =>
    supabaseData.updateUserProfile(userId, name, avatarUrl, email),
  fetchAllUsers: () => supabaseData.fetchAllUsers(),
  subscribeToUsers: (callback: (users: UserAccount[]) => void, onError?: (err: Error) => void) =>
    supabaseData.subscribeToUsers(callback, onError),
  updateUserModeration: (
    userId: string,
    updates: { isAdmin?: boolean; isBanned?: boolean; isRestricted?: boolean }
  ) => supabaseData.updateUserModeration(userId, updates),
  deleteUser: (userId: string) => supabaseData.deleteUser(userId),

  async registerWithEmail(params: {
    email: string;
    password: string;
    name: string;
    avatarUrl?: string;
    avatarFile?: File | null;
  }): Promise<SupabaseAuthOperationResult> {
    ensureOnline();
    requireSupabaseConfigured();

    const normalizedEmail = params.email.trim().toLowerCase();
    const cleanName = clampName(params.name);
    let safeHttpPhoto = getSafeHttpAvatar(params.avatarUrl);
    const origin = getRedirectOrigin();

    const { data, error } = await supabase.auth.signUp({
      email: normalizedEmail,
      password: params.password,
      options: {
        data: {
          full_name: cleanName,
          name: cleanName,
          ...(safeHttpPhoto ? { avatar_url: safeHttpPhoto } : {}),
        },
        ...(origin ? { emailRedirectTo: origin } : {}),
      },
    });

    if (error) {
      throw error;
    }

    // When Confirm Email is enabled, Supabase may return an empty identities array instead of throwing for an existing user.
    if (data?.user && Array.isArray(data.user.identities) && data.user.identities.length === 0) {
      const dupErr = new Error('User already registered');
      (dupErr as Error & { code?: string }).code = 'user_already_exists';
      throw dupErr;
    }

    // If email confirmation is already satisfied and session is active
    if (data?.session?.user && isSupabaseUserEmailVerified(data.session.user)) {
      setActiveSupabaseAuthSession(data.session);
      if (params.avatarFile) {
        try {
          const uploadRes = await compressAndUploadImage(
            params.avatarFile,
            data.session.user.id,
            undefined,
            'public_assets'
          );
          safeHttpPhoto = getSafeHttpAvatar(uploadRes.downloadUrl);
          if (safeHttpPhoto) {
            await supabase.auth.updateUser({
              data: { full_name: cleanName, name: cleanName, avatar_url: safeHttpPhoto },
            });
          }
        } catch (uploadErr) {
          console.warn(
            'Avatar upload during registration failed, continuing with default avatar:',
            uploadErr
          );
        }
      }
      const synced = await syncVerifiedSupabaseUserToAccountsStore(
        data.session.user,
        FALLBACK_AVATAR,
        cleanName,
        safeHttpPhoto
      );
      return { status: 'verified', user: synced };
    }

    // Enforce verification gate: clear any unverified local session until user clicks confirmation link.
    await supabase.auth.signOut({ scope: 'local' }).catch(() => {});
    setActiveSupabaseAuthSession(null);

    return {
      status: 'verification_required',
      email: data?.user?.email || normalizedEmail,
    };
  },

  async loginWithEmail(params: {
    email: string;
    password: string;
    defaultAvatar?: string;
  }): Promise<SupabaseAuthOperationResult> {
    ensureOnline();
    requireSupabaseConfigured();

    const normalizedEmail = params.email.trim().toLowerCase();
    const defaultAvatar = params.defaultAvatar || FALLBACK_AVATAR;

    const { data, error } = await supabase.auth.signInWithPassword({
      email: normalizedEmail,
      password: params.password,
    });

    if (error) {
      const msg = String(error.message || '').toLowerCase();
      const code = String((error as { code?: unknown }).code || '').toLowerCase();
      if (msg.includes('email not confirmed') || code === 'email_not_confirmed') {
        return {
          status: 'verification_required',
          email: normalizedEmail,
        };
      }
      throw error;
    }

    const session = data?.session ?? null;
    const authUser = data?.user ?? session?.user ?? null;

    if (!authUser || !session || !isSupabaseUserEmailVerified(authUser)) {
      const unverifiedEmail = authUser?.email || normalizedEmail;
      await supabase.auth.signOut({ scope: 'local' }).catch(() => {});
      setActiveSupabaseAuthSession(null);
      return {
        status: 'verification_required',
        email: unverifiedEmail,
      };
    }

    setActiveSupabaseAuthSession(session);

    // The AppContext clears the session if the authoritative profile RPC reports an identity conflict.
    const synced = await syncVerifiedSupabaseUserToAccountsStore(authUser, defaultAvatar);
    return {
      status: 'verified',
      user: synced,
    };
  },

  async resendVerificationEmail(params: {
    email?: string;
    defaultAvatar?: string;
  }): Promise<SupabaseResendVerificationResult> {
    ensureOnline();
    requireSupabaseConfigured();

    const cleanEmail = (params.email || '').trim().toLowerCase();
    const defaultAvatar = params.defaultAvatar || FALLBACK_AVATAR;

    const { data: sessionData } = await supabase.auth.getSession().catch(() => ({
      data: { session: null },
    }));
    const activeSession = sessionData?.session ?? null;
    if (
      activeSession?.user &&
      isSupabaseUserEmailVerified(activeSession.user) &&
      (!cleanEmail || (activeSession.user.email || '').trim().toLowerCase() === cleanEmail)
    ) {
      setActiveSupabaseAuthSession(activeSession);
      const synced = await syncVerifiedSupabaseUserToAccountsStore(
        activeSession.user,
        defaultAvatar
      );
      return { status: 'already_verified', user: synced };
    }

    if (!cleanEmail) {
      return { status: 'requires_email' };
    }

    const origin = getRedirectOrigin();
    const { error } = await supabase.auth.resend({
      type: 'signup',
      email: cleanEmail,
      options: origin ? { emailRedirectTo: origin } : undefined,
    });
    if (error) {
      throw error;
    }

    return { status: 'sent', email: cleanEmail };
  },

  async checkConfirmedSessionAndSync(params?: {
    defaultAvatar?: string;
  }): Promise<SupabaseAuthOperationResult | null> {
    ensureOnline();
    requireSupabaseConfigured();
    const defaultAvatar = params?.defaultAvatar || FALLBACK_AVATAR;

    const refreshed = await supabase.auth.refreshSession().catch(() => null);
    let session = refreshed?.data?.session ?? null;
    if (!session) {
      const current = await supabase.auth.getSession().catch(() => null);
      session = current?.data?.session ?? null;
    }

    if (!session?.user || !isSupabaseUserEmailVerified(session.user)) {
      return null;
    }

    setActiveSupabaseAuthSession(session);
    const synced = await syncVerifiedSupabaseUserToAccountsStore(session.user, defaultAvatar);
    return { status: 'verified', user: synced };
  },

  async loginWithGoogle(): Promise<{ status: 'redirecting'; url: string | null }> {
    ensureOnline();
    requireSupabaseConfigured();

    // Always return OAuth users to the hosted application. The Studio preview can
    // expose localhost:3000 as window.location.origin, which is not reachable by users.
    const redirectTo = 'https://testhub.ai.studio/';
    const { data, error } = await supabase.auth.signInWithOAuth({
      provider: 'google',
      options: {
        redirectTo,
        queryParams: {
          access_type: 'offline',
          prompt: 'consent',
        },
      },
    });

    if (error) {
      throw error;
    }

    return {
      status: 'redirecting',
      url: data?.url || null,
    };
  },

  async sendPasswordReset(email: string): Promise<void> {
    ensureOnline();
    requireSupabaseConfigured();

    const cleanEmail = email.trim().toLowerCase();
    const origin = getRedirectOrigin();
    const { error } = await supabase.auth.resetPasswordForEmail(cleanEmail, {
      ...(origin ? { redirectTo: `${origin}/?auth_flow=recovery` } : {}),
    });

    if (error) {
      throw error;
    }
  },

  async updatePassword(newPassword: string): Promise<void> {
    ensureOnline();
    requireSupabaseConfigured();

    if (!newPassword || newPassword.length < 6) {
      throw new Error('يجب أن تتكون كلمة المرور الجديدة من 6 أحرف على الأقل.');
    }

    const { error } = await supabase.auth.updateUser({
      password: newPassword,
    });
    if (error) {
      throw error;
    }
  },

  async logout(): Promise<void> {
    try {
      await supabase.auth.signOut({ scope: 'global' });
    } catch {
      await supabase.auth.signOut({ scope: 'local' }).catch(() => {});
    } finally {
      setActiveSupabaseAuthSession(null);
    }
  },
};
