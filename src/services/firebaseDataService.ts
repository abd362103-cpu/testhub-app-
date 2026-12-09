import {
  auth,
  isFirebaseConfigured,
  googleProvider,
  createUserWithEmailAndPassword,
  signInWithEmailAndPassword,
  signInWithPopup,
  signOut,
  sendEmailVerification,
  sendPasswordResetEmail,
  updateProfile,
  reload,
  firebaseProjectId,
  type FirebaseUser,
} from './firebase';
import {
  AuthSyncDiagnosticError,
  DEFAULT_CLAIM_RETRY_DELAYS_MS,
  MissingAuthenticatedRoleClaimError,
  isSupabaseConfigured,
  verifyFirebaseTokenHasAuthenticatedRole,
} from './supabase';
import { supabaseData } from './supabaseDataService';
import { compressAndUploadImage, isValidPersistedImageUrl } from './imageService';
import { UserAccount } from '../types';

const FALLBACK_AVATAR =
  'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=120&auto=format&fit=crop&q=80';

let activeGoogleSignInPromise: Promise<AuthOperationResult> | null = null;

function getSafeHttpAvatar(avatarUrl?: string): string | undefined {
  if (!avatarUrl) return undefined;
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

function clampEmail(email?: string): string {
  const cleaned = (email || '').trim().slice(0, 254);
  if (/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(cleaned)) {
    return cleaned;
  }
  return 'developer@testhub.local';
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

function requireFirebaseAuth() {
  if (!isFirebaseConfigured || !auth) {
    throw new Error(
      'إعدادات Firebase Authentication غير مكتملة. يرجى ربط مشروع Firebase أولاً.'
    );
  }
  return auth;
}

export async function syncVerifiedUserToAccountsStore(
  fbUser: FirebaseUser,
  defaultAvatar: string = FALLBACK_AVATAR,
  overrideName?: string,
  overrideAvatar?: string,
  options?: { claimRetryDelaysMs?: readonly number[] }
): Promise<UserAccount> {
  if (!isSupabaseConfigured) {
    throw new Error(
      'إعدادات Supabase غير مكتملة. يرجى التحقق من VITE_SUPABASE_URL و VITE_SUPABASE_ANON_KEY.'
    );
  }

  // Enforce a verified Firebase ID Token carrying Custom Claim role="authenticated"
  // BEFORE any request is sent to Supabase public.users or sync_verified_user_profile_atomic.
  await verifyFirebaseTokenHasAuthenticatedRole(fbUser, {
    expectedProjectId: firebaseProjectId || 'testhub-50e79',
    retryDelaysMs: options?.claimRetryDelaysMs ?? [0],
    reloadUser: () => reload(fbUser).catch(() => {}),
  });

  const safeFbAvatar = getSafeHttpAvatar(fbUser.photoURL || undefined);
  const safeOverrideAvatar = getSafeHttpAvatar(overrideAvatar);
  const rawFbEmail = (fbUser.email || fbUser.providerData?.[0]?.email || '').trim().slice(0, 254);
  if (
    !rawFbEmail ||
    rawFbEmail.toLowerCase() === 'developer@testhub.local' ||
    !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(rawFbEmail)
  ) {
    throw new Error('لا يحتوي حساب Firebase على بريد إلكتروني صالح وموثق لإتمام المزامنة.');
  }

  const rawOverrideName = (overrideName || '').trim();
  const rawFbDisplayName = (fbUser.displayName || '').trim();

  const resolvedAvatar = clampAvatarUrl(safeOverrideAvatar || safeFbAvatar || defaultAvatar);
  const resolvedEmail = rawFbEmail.toLowerCase();
  const resolvedName = clampName(rawOverrideName || rawFbDisplayName || 'مطور TestHub');

  // Authoritative role/ban/restriction flags ALWAYS come from Supabase public.users via single read inside syncFirebaseUser
  return await supabaseData.syncFirebaseUser(
    {
      id: fbUser.uid,
      email: resolvedEmail,
      name: resolvedName,
      avatarUrl: resolvedAvatar,
      isEmailVerified: Boolean(fbUser.emailVerified),
      isAdmin: false,
      isBanned: false,
      isRestricted: false,
      createdAt: fbUser.metadata?.creationTime || new Date().toISOString(),
    },
    {
      defaultAvatar,
      overrideName: rawOverrideName ? clampName(rawOverrideName) : undefined,
      overrideAvatar: safeOverrideAvatar,
      fbDisplayName: rawFbDisplayName ? clampName(rawFbDisplayName) : undefined,
      fbPhotoUrl: safeFbAvatar,
      fbEmail: rawFbEmail ? clampEmail(rawFbEmail) : undefined,
    }
  );
}

export type AuthOperationResult =
  | { status: 'verified'; user: UserAccount }
  | { status: 'verification_required'; email: string };

export type ResendVerificationResult =
  | { status: 'sent'; email: string }
  | { status: 'already_verified'; user: UserAccount }
  | { status: 'requires_credentials' };

export const firebaseAuthService = {
  syncVerifiedUser: syncVerifiedUserToAccountsStore,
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
  }): Promise<AuthOperationResult> {
    ensureOnline();
    const fbAuth = requireFirebaseAuth();
    const userCredential = await createUserWithEmailAndPassword(fbAuth, params.email, params.password);

    let safeHttpPhoto = getSafeHttpAvatar(params.avatarUrl);

    try {
      if (params.avatarFile && isSupabaseConfigured) {
        try {
          await userCredential.user.getIdToken(true);
          const uploadRes = await compressAndUploadImage(
            params.avatarFile,
            userCredential.user.uid,
            undefined,
            'public_assets'
          );
          safeHttpPhoto = getSafeHttpAvatar(uploadRes.downloadUrl);
        } catch (uploadErr) {
          console.warn('Avatar upload during registration failed, continuing with default avatar:', uploadErr);
        }
      }

      try {
        await updateProfile(userCredential.user, {
          displayName: clampName(params.name),
          ...(safeHttpPhoto ? { photoURL: safeHttpPhoto } : {}),
        });
      } catch (profileErr) {
        console.warn('Profile update during registration failed:', profileErr);
      }

      await sendEmailVerification(userCredential.user);

      const registeredEmail = userCredential.user.email || params.email;
      return {
        status: 'verification_required',
        email: registeredEmail,
      };
    } finally {
      await signOut(fbAuth).catch(() => {});
    }
  },

  async loginWithEmail(params: {
    email: string;
    password: string;
    defaultAvatar?: string;
    claimRetryDelaysMs?: readonly number[];
  }): Promise<AuthOperationResult> {
    ensureOnline();
    const fbAuth = requireFirebaseAuth();
    const defaultAvatar = params.defaultAvatar || FALLBACK_AVATAR;
    const userCredential = await signInWithEmailAndPassword(fbAuth, params.email, params.password);

    await reload(userCredential.user);

    if (!userCredential.user.emailVerified) {
      const unverifiedEmail =
        userCredential.user.email || userCredential.user.providerData?.[0]?.email || params.email;
      await signOut(fbAuth);
      return {
        status: 'verification_required',
        email: unverifiedEmail,
      };
    }

    try {
      const synced = await syncVerifiedUserToAccountsStore(
        userCredential.user,
        defaultAvatar,
        undefined,
        undefined,
        { claimRetryDelaysMs: params.claimRetryDelaysMs ?? DEFAULT_CLAIM_RETRY_DELAYS_MS }
      );
      return {
        status: 'verified',
        user: synced,
      };
    } catch (err) {
      if (
        err instanceof MissingAuthenticatedRoleClaimError ||
        (err instanceof AuthSyncDiagnosticError && err.stage === 'jwt_claims')
      ) {
        await signOut(fbAuth).catch(() => {});
      }
      throw err;
    }
  },

  async loginWithGoogle(params?: {
    defaultAvatar?: string;
    claimRetryDelaysMs?: readonly number[];
  }): Promise<AuthOperationResult> {
    ensureOnline();
    const fbAuth = requireFirebaseAuth();
    if (activeGoogleSignInPromise) {
      return activeGoogleSignInPromise;
    }

    const defaultAvatar = params?.defaultAvatar || FALLBACK_AVATAR;
    activeGoogleSignInPromise = (async (): Promise<AuthOperationResult> => {
      try {
        const cred = await signInWithPopup(fbAuth, googleProvider);

        const userObj = cred.user;
        try {
          await reload(userObj);
        } catch {
          // Non-fatal reload warning
        }

        if (!userObj.emailVerified) {
          const isGoogleProvider = userObj.providerData?.some(
            (p) => p.providerId === 'google.com'
          );
          if (isGoogleProvider) {
            // Google accounts are inherently verified by Google; refresh token/user state to reflect claim propagation
            await userObj.getIdToken(true);
            await reload(userObj).catch(() => {});
          }
        }

        if (!userObj.emailVerified) {
          const isGoogleProvider = userObj.providerData?.some(
            (p) => p.providerId === 'google.com'
          );
          if (!isGoogleProvider) {
            try {
              await sendEmailVerification(userObj);
            } catch (err) {
              console.warn('Google account verification email notice:', err);
            }
            const unverifiedEmail = userObj.email || userObj.providerData?.[0]?.email || '';
            await signOut(fbAuth);
            return {
              status: 'verification_required',
              email: unverifiedEmail,
            };
          }
        }

        try {
          const synced = await syncVerifiedUserToAccountsStore(
            userObj,
            defaultAvatar,
            undefined,
            undefined,
            { claimRetryDelaysMs: params?.claimRetryDelaysMs ?? DEFAULT_CLAIM_RETRY_DELAYS_MS }
          );
          return {
            status: 'verified',
            user: synced,
          };
        } catch (syncErr) {
          if (
            syncErr instanceof MissingAuthenticatedRoleClaimError ||
            (syncErr instanceof AuthSyncDiagnosticError && syncErr.stage === 'jwt_claims')
          ) {
            await signOut(fbAuth).catch(() => {});
          }
          throw syncErr;
        }
      } catch (err: any) {
        const msg = String(err?.message || '');
        if (
          msg.includes('Pending promise was never set') ||
          msg.includes('INTERNAL ASSERTION FAILED')
        ) {
          throw new Error(
            'تم مقاطعة نافذة تسجيل الدخول عبر Google. يرجى التأكد من السماح بالنوافذ المنبثقة والمحاولة مرة واحدة.'
          );
        }
        throw err;
      } finally {
        activeGoogleSignInPromise = null;
      }
    })();

    return activeGoogleSignInPromise;
  },

  async resendVerificationEmail(params: {
    email?: string;
    password?: string;
    defaultAvatar?: string;
    claimRetryDelaysMs?: readonly number[];
  }): Promise<ResendVerificationResult> {
    ensureOnline();
    const fbAuth = requireFirebaseAuth();
    const defaultAvatar = params.defaultAvatar || FALLBACK_AVATAR;
    let targetUser: FirebaseUser | null = fbAuth.currentUser;

    if (!targetUser) {
      if (!params.email || !params.password) {
        return { status: 'requires_credentials' };
      }
      const cred = await signInWithEmailAndPassword(fbAuth, params.email, params.password);
      targetUser = cred.user;
    }

    await reload(targetUser);

    if (targetUser.emailVerified) {
      try {
        const synced = await syncVerifiedUserToAccountsStore(
          targetUser,
          defaultAvatar,
          undefined,
          undefined,
          { claimRetryDelaysMs: params.claimRetryDelaysMs ?? DEFAULT_CLAIM_RETRY_DELAYS_MS }
        );
        return { status: 'already_verified', user: synced };
      } catch (syncErr) {
        if (
          syncErr instanceof MissingAuthenticatedRoleClaimError ||
          (syncErr instanceof AuthSyncDiagnosticError && syncErr.stage === 'jwt_claims')
        ) {
          await signOut(fbAuth).catch(() => {});
        }
        throw syncErr;
      }
    }

    await sendEmailVerification(targetUser);
    const targetEmail = targetUser.email || params.email || '';
    await signOut(fbAuth);
    return { status: 'sent', email: targetEmail };
  },

  async sendPasswordReset(email: string): Promise<void> {
    ensureOnline();
    const fbAuth = requireFirebaseAuth();
    await sendPasswordResetEmail(fbAuth, email);
  },

  async logout(): Promise<void> {
    if (!auth) return;
    await signOut(auth);
  },
};