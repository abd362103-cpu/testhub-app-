import { describe, it, expect, vi, beforeEach } from 'vitest';
import type { UserAccount } from '../../types';

const mockFbAuthState = vi.hoisted(() => ({ currentUser: null as any }));

const firebaseSdkMocks = vi.hoisted(() => ({
  createUserWithEmailAndPassword: vi.fn(),
  signInWithEmailAndPassword: vi.fn(),
  signInWithPopup: vi.fn(),
  signOut: vi.fn().mockResolvedValue(undefined),
  sendEmailVerification: vi.fn().mockResolvedValue(undefined),
  sendPasswordResetEmail: vi.fn().mockResolvedValue(undefined),
  updateProfile: vi.fn().mockResolvedValue(undefined),
  reload: vi.fn().mockResolvedValue(undefined),
}));

const supabaseDataMocks = vi.hoisted(() => ({
  syncFirebaseUser: vi.fn(),
  getUserProfile: vi.fn(),
  updateUserProfile: vi.fn(),
  fetchAllUsers: vi.fn(),
  subscribeToUsers: vi.fn(),
  updateUserModeration: vi.fn(),
  deleteUser: vi.fn(),
}));

vi.mock('../../services/firebase', () => ({
  auth: mockFbAuthState,
  isFirebaseConfigured: true,
  firebaseProjectId: 'testhub-50e79',
  googleProvider: { providerId: 'google.com' },
  ...firebaseSdkMocks,
}));

vi.mock('../../services/supabase', async (importOriginal) => {
  const actual = await importOriginal<typeof import('../../services/supabase')>();
  return {
    ...actual,
    isSupabaseConfigured: true,
  };
});

vi.mock('../../services/supabaseDataService', () => ({
  supabaseData: supabaseDataMocks,
}));

vi.mock('../../services/imageService', () => ({
  compressAndUploadImage: vi.fn(),
  isValidPersistedImageUrl: (url?: string) => Boolean(url && url.startsWith('https://')),
}));

import { firebaseAuthService } from '../../services/firebaseDataService';
import {
  AuthSyncDiagnosticError,
  IdentityConflictError,
  MissingAuthenticatedRoleClaimError,
} from '../../services/supabase';

function toBase64Url(obj: Record<string, unknown>): string {
  const bytes = new TextEncoder().encode(JSON.stringify(obj));
  let binary = '';
  for (const b of bytes) {
    binary += String.fromCharCode(b);
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function makeMockJwt(claims: {
  sub: string;
  aud?: string;
  email?: string;
  email_verified?: boolean;
  role?: string;
  exp?: number;
}): string {
  const header = toBase64Url({ alg: 'RS256', typ: 'JWT' });
  const payload = toBase64Url({
    aud: 'testhub-50e79',
    iss: 'https://securetoken.google.com/testhub-50e79',
    exp: Math.floor(Date.now() / 1000) + 3600,
    ...claims,
  });
  return `${header}.${payload}.mock_signature`;
}

function makeSyncedAccount(overrides?: Partial<UserAccount>): UserAccount {
  return {
    id: 'uid_verified_1',
    email: 'user@example.com',
    name: 'Verified User',
    avatarUrl: 'https://cdn.example.com/avatar.webp',
    isEmailVerified: true,
    isAdmin: false,
    isBanned: false,
    isRestricted: false,
    createdAt: '2026-12-05T00:00:00.000Z',
    ...overrides,
  };
}

describe('Firebase Auth End-to-End Flows & Conflict Sign-Out Guards', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockFbAuthState.currentUser = null;
  });

  it('registers a new account, sends verification email, and signs out until verified', async () => {
    const createdUser = {
      uid: 'uid_new_1',
      email: 'newdev@example.com',
      emailVerified: false,
      getIdToken: vi.fn().mockResolvedValue(
        makeMockJwt({
          sub: 'uid_new_1',
          email: 'newdev@example.com',
          email_verified: false,
          role: 'authenticated',
        })
      ),
      providerData: [],
      metadata: { creationTime: '2026-12-05T00:00:00.000Z' },
    };
    firebaseSdkMocks.createUserWithEmailAndPassword.mockResolvedValueOnce({ user: createdUser });

    const res = await firebaseAuthService.registerWithEmail({
      email: 'newdev@example.com',
      password: 'StrongPassword123!',
      name: 'New Dev',
    });

    expect(res).toEqual({ status: 'verification_required', email: 'newdev@example.com' });
    expect(firebaseSdkMocks.updateProfile).toHaveBeenCalledWith(createdUser, {
      displayName: 'New Dev',
    });
    expect(firebaseSdkMocks.sendEmailVerification).toHaveBeenCalledWith(createdUser);
    expect(firebaseSdkMocks.signOut).toHaveBeenCalledTimes(1);
    expect(supabaseDataMocks.syncFirebaseUser).not.toHaveBeenCalled();
  });

  it('logs in via email: blocks unverified accounts and syncs verified accounts via UID-first sync', async () => {
    const unverifiedUser = {
      uid: 'uid_unverified',
      email: 'pending@example.com',
      emailVerified: false,
      getIdToken: vi.fn().mockResolvedValue('jwt_unverified'),
      providerData: [],
      metadata: {},
    };
    firebaseSdkMocks.signInWithEmailAndPassword.mockResolvedValueOnce({ user: unverifiedUser });

    const unverifiedRes = await firebaseAuthService.loginWithEmail({
      email: 'pending@example.com',
      password: 'Password123!',
      claimRetryDelaysMs: [0],
    });
    expect(unverifiedRes).toEqual({
      status: 'verification_required',
      email: 'pending@example.com',
    });
    expect(firebaseSdkMocks.signOut).toHaveBeenCalledTimes(1);

    const verifiedUser = {
      uid: 'uid_verified_1',
      email: 'user@example.com',
      displayName: 'Verified User',
      photoURL: 'https://cdn.example.com/avatar.webp',
      emailVerified: true,
      getIdToken: vi.fn().mockResolvedValue(
        makeMockJwt({
          sub: 'uid_verified_1',
          email: 'user@example.com',
          email_verified: true,
          role: 'authenticated',
        })
      ),
      providerData: [],
      metadata: { creationTime: '2026-12-05T00:00:00.000Z' },
    };
    firebaseSdkMocks.signInWithEmailAndPassword.mockResolvedValueOnce({ user: verifiedUser });
    const syncedAccount = makeSyncedAccount();
    supabaseDataMocks.syncFirebaseUser.mockResolvedValueOnce(syncedAccount);

    const loginRes = await firebaseAuthService.loginWithEmail({
      email: 'user@example.com',
      password: 'Password123!',
      claimRetryDelaysMs: [0],
    });

    expect(loginRes).toEqual({ status: 'verified', user: syncedAccount });
    expect(supabaseDataMocks.syncFirebaseUser).toHaveBeenCalledTimes(1);
  });

  it('preserves Firebase session if loginWithEmail hits IdentityConflictError so identity_recovery can link the account', async () => {
    const conflictingUser = {
      uid: 'uid_new_conflict',
      email: 'taken@example.com',
      displayName: 'Conflicting User',
      emailVerified: true,
      getIdToken: vi.fn().mockResolvedValue(
        makeMockJwt({
          sub: 'uid_new_conflict',
          email: 'taken@example.com',
          email_verified: true,
          role: 'authenticated',
        })
      ),
      providerData: [],
      metadata: {},
    };
    firebaseSdkMocks.signInWithEmailAndPassword.mockResolvedValueOnce({ user: conflictingUser });
    supabaseDataMocks.syncFirebaseUser.mockRejectedValueOnce(
      new IdentityConflictError('taken@example.com')
    );

    await expect(
      firebaseAuthService.loginWithEmail({
        email: 'taken@example.com',
        password: 'Password123!',
        claimRetryDelaysMs: [0],
      })
    ).rejects.toBeInstanceOf(IdentityConflictError);

    expect(firebaseSdkMocks.signOut).not.toHaveBeenCalled();
  });

  it('handles Google login verification, success sync, and preserves Firebase session on IdentityConflictError', async () => {
    const googleUserOk = {
      uid: 'uid_google_1',
      email: 'google@example.com',
      displayName: 'Google Dev',
      photoURL: 'https://lh3.googleusercontent.com/a/photo',
      emailVerified: true,
      getIdToken: vi.fn().mockResolvedValue(
        makeMockJwt({
          sub: 'uid_google_1',
          email: 'google@example.com',
          email_verified: true,
          role: 'authenticated',
        })
      ),
      providerData: [{ providerId: 'google.com', email: 'google@example.com' }],
      metadata: {},
    };
    firebaseSdkMocks.signInWithPopup.mockResolvedValueOnce({ user: googleUserOk });
    const expectedGoogleAccount = makeSyncedAccount({
      id: 'uid_google_1',
      email: 'google@example.com',
      name: 'Google Dev',
    });
    supabaseDataMocks.syncFirebaseUser.mockResolvedValueOnce(expectedGoogleAccount);

    const okRes = await firebaseAuthService.loginWithGoogle({ claimRetryDelaysMs: [0] });
    expect(okRes).toEqual({ status: 'verified', user: expectedGoogleAccount });

    // Conflict during Google login
    const googleConflictUser = {
      uid: 'uid_google_conflict',
      email: 'existing@example.com',
      displayName: 'Another Google',
      emailVerified: true,
      getIdToken: vi.fn().mockResolvedValue(
        makeMockJwt({
          sub: 'uid_google_conflict',
          email: 'existing@example.com',
          email_verified: true,
          role: 'authenticated',
        })
      ),
      providerData: [{ providerId: 'google.com', email: 'existing@example.com' }],
      metadata: {},
    };
    firebaseSdkMocks.signInWithPopup.mockResolvedValueOnce({ user: googleConflictUser });
    supabaseDataMocks.syncFirebaseUser.mockRejectedValueOnce(
      new IdentityConflictError('existing@example.com')
    );

    await expect(
      firebaseAuthService.loginWithGoogle({ claimRetryDelaysMs: [0] })
    ).rejects.toBeInstanceOf(IdentityConflictError);
    expect(firebaseSdkMocks.signOut).not.toHaveBeenCalled();
  });

  it('retries forced Firebase token refresh on Google login until role: authenticated propagates', async () => {
    const tokenWithoutRole = makeMockJwt({
      sub: 'uid_google_retry',
      email: 'retry@example.com',
      email_verified: true,
    });
    const tokenWithRole = makeMockJwt({
      sub: 'uid_google_retry',
      email: 'retry@example.com',
      email_verified: true,
      role: 'authenticated',
    });

    const googleRetryUser = {
      uid: 'uid_google_retry',
      email: 'retry@example.com',
      displayName: 'Retry Dev',
      emailVerified: true,
      getIdToken: vi
        .fn()
        .mockResolvedValueOnce(tokenWithoutRole)
        .mockResolvedValueOnce(tokenWithRole),
      providerData: [{ providerId: 'google.com', email: 'retry@example.com' }],
      metadata: {},
    };
    firebaseSdkMocks.signInWithPopup.mockResolvedValueOnce({ user: googleRetryUser });
    const syncedAccount = makeSyncedAccount({
      id: 'uid_google_retry',
      email: 'retry@example.com',
      name: 'Retry Dev',
    });
    supabaseDataMocks.syncFirebaseUser.mockResolvedValueOnce(syncedAccount);

    const res = await firebaseAuthService.loginWithGoogle({
      claimRetryDelaysMs: [0, 5],
    });
    expect(res).toEqual({ status: 'verified', user: syncedAccount });
    expect(googleRetryUser.getIdToken).toHaveBeenCalledTimes(2);
    expect(googleRetryUser.getIdToken).toHaveBeenNthCalledWith(1, true);
    expect(googleRetryUser.getIdToken).toHaveBeenNthCalledWith(2, true);
    expect(firebaseSdkMocks.signOut).not.toHaveBeenCalled();
  });

  it('blocks Supabase user sync and signs out when Google Firebase ID token lacks role: authenticated', async () => {
    const anonClaimJwt = makeMockJwt({
      sub: 'uid_google_no_role',
      email: 'norole@example.com',
      email_verified: true,
      role: 'anon',
    });

    const googleNoRoleUser = {
      uid: 'uid_google_no_role',
      email: 'norole@example.com',
      displayName: 'Missing Claim User',
      emailVerified: true,
      getIdToken: vi.fn().mockResolvedValue(anonClaimJwt),
      providerData: [{ providerId: 'google.com', email: 'norole@example.com' }],
      metadata: {},
    };
    firebaseSdkMocks.signInWithPopup.mockResolvedValueOnce({ user: googleNoRoleUser });

    await expect(
      firebaseAuthService.loginWithGoogle({ claimRetryDelaysMs: [0, 1] })
    ).rejects.toBeInstanceOf(MissingAuthenticatedRoleClaimError);

    expect(supabaseDataMocks.syncFirebaseUser).not.toHaveBeenCalled();
    expect(firebaseSdkMocks.signOut).toHaveBeenCalledTimes(1);
  });

  it('rejects ID token with mismatched Firebase project audience before touching Supabase', async () => {
    const wrongProjectJwt = makeMockJwt({
      sub: 'uid_wrong_proj',
      aud: 'some-other-firebase-project',
      email: 'wrong@example.com',
      email_verified: true,
      role: 'authenticated',
    });

    const wrongProjUser = {
      uid: 'uid_wrong_proj',
      email: 'wrong@example.com',
      displayName: 'Wrong Project',
      emailVerified: true,
      getIdToken: vi.fn().mockResolvedValue(wrongProjectJwt),
      providerData: [{ providerId: 'google.com', email: 'wrong@example.com' }],
      metadata: {},
    };
    firebaseSdkMocks.signInWithPopup.mockResolvedValueOnce({ user: wrongProjUser });

    await expect(
      firebaseAuthService.loginWithGoogle({ claimRetryDelaysMs: [0] })
    ).rejects.toMatchObject({
      name: 'AuthSyncDiagnosticError',
      stage: 'jwt_claims',
      code: 'TOKEN_PROJECT_MISMATCH',
    } satisfies Partial<AuthSyncDiagnosticError>);

    expect(supabaseDataMocks.syncFirebaseUser).not.toHaveBeenCalled();
    expect(firebaseSdkMocks.signOut).toHaveBeenCalledTimes(1);
  });

  it('handles resendVerificationEmail and password reset cleanly', async () => {
    // Missing creds when no current user
    const needCreds = await firebaseAuthService.resendVerificationEmail({});
    expect(needCreds).toEqual({ status: 'requires_credentials' });

    // Resend when still unverified
    const stillUnverified = {
      uid: 'uid_pending_2',
      email: 'pending2@example.com',
      emailVerified: false,
      getIdToken: vi.fn(),
      providerData: [],
      metadata: {},
    };
    firebaseSdkMocks.signInWithEmailAndPassword.mockResolvedValueOnce({ user: stillUnverified });
    const sentRes = await firebaseAuthService.resendVerificationEmail({
      email: 'pending2@example.com',
      password: 'Password123!',
    });
    expect(sentRes).toEqual({ status: 'sent', email: 'pending2@example.com' });
    expect(firebaseSdkMocks.sendEmailVerification).toHaveBeenCalledWith(stillUnverified);
    expect(firebaseSdkMocks.signOut).toHaveBeenCalledTimes(1);

    // Already verified during resend check -> preserves Firebase session if conflict occurs
    const nowVerified = {
      uid: 'uid_conflict_verify',
      email: 'taken@example.com',
      emailVerified: true,
      getIdToken: vi.fn().mockResolvedValue(
        makeMockJwt({
          sub: 'uid_conflict_verify',
          email: 'taken@example.com',
          email_verified: true,
          role: 'authenticated',
        })
      ),
      providerData: [],
      metadata: {},
    };
    firebaseSdkMocks.signInWithEmailAndPassword.mockResolvedValueOnce({ user: nowVerified });
    supabaseDataMocks.syncFirebaseUser.mockRejectedValueOnce(
      new IdentityConflictError('taken@example.com')
    );
    await expect(
      firebaseAuthService.resendVerificationEmail({
        email: 'taken@example.com',
        password: 'Password123!',
        claimRetryDelaysMs: [0],
      })
    ).rejects.toBeInstanceOf(IdentityConflictError);
    expect(firebaseSdkMocks.signOut).toHaveBeenCalledTimes(1);

    // Password reset
    await firebaseAuthService.sendPasswordReset('reset@example.com');
    expect(firebaseSdkMocks.sendPasswordResetEmail).toHaveBeenCalledWith(
      mockFbAuthState,
      'reset@example.com'
    );
  });
});
