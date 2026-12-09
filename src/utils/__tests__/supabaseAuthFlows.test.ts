import fs from 'node:fs';
import path from 'node:path';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { UserAccount } from '../../types';

const supabaseAuthMocks = vi.hoisted(() => {
  vi.stubEnv('VITE_SUPABASE_URL', 'https://pwrwsqhoqlukglkbpzjx.supabase.co');
  vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'test-supabase-anon-key-mock');
  return {
    signUp: vi.fn(),
    signInWithPassword: vi.fn(),
    signInWithOAuth: vi.fn(),
    signOut: vi.fn().mockResolvedValue({ error: null }),
    resend: vi.fn().mockResolvedValue({ data: {}, error: null }),
    getSession: vi.fn().mockResolvedValue({ data: { session: null }, error: null }),
    refreshSession: vi.fn().mockResolvedValue({ data: { session: null }, error: null }),
    resetPasswordForEmail: vi.fn().mockResolvedValue({ data: {}, error: null }),
    updateUser: vi.fn().mockResolvedValue({ data: { user: null }, error: null }),
  };
});

const supabaseDataMocks = vi.hoisted(() => ({
  syncFirebaseUser: vi.fn(),
  getUserProfile: vi.fn(),
  updateUserProfile: vi.fn(),
  fetchAllUsers: vi.fn(),
  subscribeToUsers: vi.fn(),
  updateUserModeration: vi.fn(),
  deleteUser: vi.fn(),
}));

vi.mock('../../services/supabaseDataService', () => ({
  supabaseData: supabaseDataMocks,
}));

vi.mock('../../services/imageService', () => ({
  compressAndUploadImage: vi.fn(),
  isValidPersistedImageUrl: (url?: string) => Boolean(url && url.startsWith('https://')),
}));

import {
  AuthSyncDiagnosticError,
  IdentityConflictError,
  getCurrentAuthEmail,
  getCurrentAuthUid,
  getSupabaseAccessToken,
  isCurrentAuthEmailVerified,
  setActiveSupabaseAuthSession,
  supabase,
  syncSupabaseRealtimeAuth,
} from '../../services/supabase';
import {
  supabaseAuthService,
  syncVerifiedSupabaseUserToAccountsStore,
} from '../../services/supabaseAuthService';

const ROOT = process.cwd();

function readProjectFile(relPath: string): string {
  return fs.readFileSync(path.resolve(ROOT, relPath), 'utf8');
}

function toBase64Url(obj: Record<string, unknown>): string {
  const bytes = new TextEncoder().encode(JSON.stringify(obj));
  let binary = '';
  for (const b of bytes) {
    binary += String.fromCharCode(b);
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function makeJwt(claims: {
  sub: string;
  role?: string;
  email?: string;
  exp?: number;
}): string {
  const header = toBase64Url({ alg: 'HS256', typ: 'JWT' });
  const payload = toBase64Url({
    aud: 'authenticated',
    iss: 'https://pwrwsqhoqlukglkbpzjx.supabase.co/auth/v1',
    exp: Math.floor(Date.now() / 1000) + 3600,
    ...claims,
  });
  return `${header}.${payload}.mock-sig`;
}

function makeAccount(id: string, email: string, name = 'Test Developer'): UserAccount {
  return {
    id,
    email,
    name,
    avatarUrl: 'https://example.com/avatar.png',
    isEmailVerified: true,
    isAdmin: false,
    isBanned: false,
    isRestricted: false,
    createdAt: '2026-12-09T00:00:00Z',
  };
}

describe('Native Supabase Auth Flows & Phase 1 Transition Verification', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    setActiveSupabaseAuthSession(null);

    vi.spyOn(supabase.auth, 'signUp').mockImplementation(supabaseAuthMocks.signUp as any);
    vi.spyOn(supabase.auth, 'signInWithPassword').mockImplementation(
      supabaseAuthMocks.signInWithPassword as any
    );
    vi.spyOn(supabase.auth, 'signInWithOAuth').mockImplementation(
      supabaseAuthMocks.signInWithOAuth as any
    );
    vi.spyOn(supabase.auth, 'signOut').mockImplementation(supabaseAuthMocks.signOut as any);
    vi.spyOn(supabase.auth, 'resend').mockImplementation(supabaseAuthMocks.resend as any);
    vi.spyOn(supabase.auth, 'getSession').mockImplementation(supabaseAuthMocks.getSession as any);
    vi.spyOn(supabase.auth, 'refreshSession').mockImplementation(
      supabaseAuthMocks.refreshSession as any
    );
    vi.spyOn(supabase.auth, 'resetPasswordForEmail').mockImplementation(
      supabaseAuthMocks.resetPasswordForEmail as any
    );
    vi.spyOn(supabase.auth, 'updateUser').mockImplementation(supabaseAuthMocks.updateUser as any);
  });

  it('enforces Confirm Email gate on email registration and rejects duplicate identities', async () => {
    supabaseAuthMocks.signUp.mockResolvedValueOnce({
      data: {
        user: {
          id: '11111111-1111-4111-8111-111111111111',
          email: 'newdev@example.com',
          email_confirmed_at: null,
          identities: [{ id: 'id_1' }],
        },
        session: null,
      },
      error: null,
    });

    const res = await supabaseAuthService.registerWithEmail({
      email: 'NewDev@Example.com',
      password: 'Password123!',
      name: 'New Dev',
    });

    expect(res).toEqual({ status: 'verification_required', email: 'newdev@example.com' });
    expect(supabaseAuthMocks.signOut).toHaveBeenCalledWith({ scope: 'local' });
    expect(supabaseDataMocks.syncFirebaseUser).not.toHaveBeenCalled();
    expect(getCurrentAuthUid()).toBeNull();

    // Duplicate email with empty identities array (Confirm Email anti-enumeration behavior)
    supabaseAuthMocks.signUp.mockResolvedValueOnce({
      data: {
        user: {
          id: '22222222-2222-4222-8222-222222222222',
          email: 'existing@example.com',
          identities: [],
        },
        session: null,
      },
      error: null,
    });

    await expect(
      supabaseAuthService.registerWithEmail({
        email: 'existing@example.com',
        password: 'Password123!',
        name: 'Dup User',
      })
    ).rejects.toMatchObject({ code: 'user_already_exists' });
  });

  it('supports passwordless resendVerificationEmail and auto-syncs already confirmed sessions', async () => {
    const missingEmailRes = await supabaseAuthService.resendVerificationEmail({});
    expect(missingEmailRes).toEqual({ status: 'requires_email' });
    expect(supabaseAuthMocks.resend).not.toHaveBeenCalled();

    const sentRes = await supabaseAuthService.resendVerificationEmail({
      email: 'WaitVerify@Example.com',
    });
    expect(sentRes).toEqual({ status: 'sent', email: 'waitverify@example.com' });
    expect(supabaseAuthMocks.resend).toHaveBeenCalledWith(
      expect.objectContaining({
        type: 'signup',
        email: 'waitverify@example.com',
      })
    );

    const verifiedUser = {
      id: '33333333-3333-4333-8333-333333333333',
      email: 'confirmed@example.com',
      email_confirmed_at: '2026-12-09T10:00:00Z',
      is_anonymous: false,
      app_metadata: { provider: 'email' },
      user_metadata: { full_name: 'Confirmed Dev' },
    };
    const account = makeAccount(verifiedUser.id, 'confirmed@example.com', 'Confirmed Dev');
    supabaseAuthMocks.getSession.mockResolvedValueOnce({
      data: { session: { access_token: makeJwt({ sub: verifiedUser.id, role: 'authenticated' }), user: verifiedUser } },
      error: null,
    });
    supabaseDataMocks.syncFirebaseUser.mockResolvedValueOnce(account);

    const alreadyRes = await supabaseAuthService.resendVerificationEmail({
      email: 'confirmed@example.com',
    });
    expect(alreadyRes).toEqual({ status: 'already_verified', user: account });
    expect(supabaseDataMocks.syncFirebaseUser).toHaveBeenCalledTimes(1);
  });

  it('blocks unconfirmed email login, syncs confirmed login, and preserves session on IdentityConflictError', async () => {
    supabaseAuthMocks.signInWithPassword.mockResolvedValueOnce({
      data: { user: null, session: null },
      error: { message: 'Email not confirmed', code: 'email_not_confirmed' },
    });

    const unconfirmedRes = await supabaseAuthService.loginWithEmail({
      email: 'pending@example.com',
      password: 'Password123!',
    });
    expect(unconfirmedRes).toEqual({
      status: 'verification_required',
      email: 'pending@example.com',
    });
    expect(supabaseDataMocks.syncFirebaseUser).not.toHaveBeenCalled();

    // Confirmed login triggering IdentityConflictError MUST keep session alive for link-identity
    const conflictUid = '44444444-4444-4444-8444-444444444444';
    const conflictSession = {
      access_token: makeJwt({ sub: conflictUid, role: 'authenticated', email: 'abd362103@gmail.com' }),
      user: {
        id: conflictUid,
        email: 'abd362103@gmail.com',
        email_confirmed_at: '2026-12-09T10:00:00Z',
        is_anonymous: false,
        app_metadata: { provider: 'email' },
        user_metadata: { full_name: 'Admin' },
      },
    };
    supabaseAuthMocks.signInWithPassword.mockResolvedValueOnce({
      data: { user: conflictSession.user, session: conflictSession },
      error: null,
    });
    supabaseDataMocks.syncFirebaseUser.mockRejectedValueOnce(
      new IdentityConflictError('IDENTITY_EMAIL_CONFLICT', 'Email belongs to existing UID')
    );

    await expect(
      supabaseAuthService.loginWithEmail({
        email: 'abd362103@gmail.com',
        password: 'Password123!',
      })
    ).rejects.toBeInstanceOf(IdentityConflictError);
    expect(supabaseAuthMocks.signOut).not.toHaveBeenCalled();
    expect(getCurrentAuthUid()).toBe(conflictUid);
    expect(isCurrentAuthEmailVerified()).toBe(true);
  });

  it('initiates Google OAuth PKCE redirect and syncs Google metadata safely while blocking anonymous/placeholder accounts', async () => {
    supabaseAuthMocks.signInWithOAuth.mockResolvedValueOnce({
      data: { provider: 'google', url: 'https://accounts.google.com/o/oauth2/v2/auth' },
      error: null,
    });

    const oauthRes = await supabaseAuthService.loginWithGoogle();
    expect(oauthRes).toEqual({
      status: 'redirecting',
      url: 'https://accounts.google.com/o/oauth2/v2/auth',
    });
    expect(supabaseAuthMocks.signInWithOAuth).toHaveBeenCalledWith(
      expect.objectContaining({ provider: 'google' })
    );

    // Anonymous guard
    await expect(
      syncVerifiedSupabaseUserToAccountsStore({
        id: '55555555-5555-4555-8555-555555555555',
        email: 'anon@example.com',
        email_confirmed_at: '2026-12-09T10:00:00Z',
        is_anonymous: true,
        app_metadata: { provider: 'anonymous' },
        user_metadata: {},
        aud: 'authenticated',
        created_at: '2026-12-09T00:00:00Z',
      } as any)
    ).rejects.toBeInstanceOf(AuthSyncDiagnosticError);

    // Legacy placeholder email guard
    await expect(
      syncVerifiedSupabaseUserToAccountsStore({
        id: '66666666-6666-4666-8666-666666666666',
        email: 'developer@testhub.local',
        email_confirmed_at: '2026-12-09T10:00:00Z',
        is_anonymous: false,
        app_metadata: { provider: 'google' },
        user_metadata: { full_name: 'Placeholder' },
        aud: 'authenticated',
        created_at: '2026-12-09T00:00:00Z',
      } as any)
    ).rejects.toBeInstanceOf(AuthSyncDiagnosticError);

    // Valid Google OAuth user metadata extraction
    const googleUid = '77777777-7777-4777-8777-777777777777';
    const googleAcc = makeAccount(googleUid, 'googleuser@example.com', 'Google Dev');
    supabaseDataMocks.syncFirebaseUser.mockResolvedValueOnce(googleAcc);

    const synced = await syncVerifiedSupabaseUserToAccountsStore({
      id: googleUid,
      email: 'GoogleUser@Example.com',
      email_confirmed_at: '2026-12-09T10:00:00Z',
      is_anonymous: false,
      app_metadata: { provider: 'google' },
      user_metadata: {
        name: 'Google Dev',
        picture: 'https://lh3.googleusercontent.com/a/photo.jpg',
      },
      aud: 'authenticated',
      created_at: '2026-12-09T00:00:00Z',
    } as any);

    expect(synced).toEqual(googleAcc);
    expect(supabaseDataMocks.syncFirebaseUser).toHaveBeenCalledWith(
      expect.objectContaining({
        id: googleUid,
        email: 'googleuser@example.com',
        name: 'Google Dev',
        avatarUrl: 'https://lh3.googleusercontent.com/a/photo.jpg',
        isEmailVerified: true,
      }),
      expect.objectContaining({
        fbDisplayName: 'Google Dev',
        fbPhotoUrl: 'https://lh3.googleusercontent.com/a/photo.jpg',
        fbEmail: 'googleuser@example.com',
      })
    );
  });

  it('supports password recovery reset email, password update validation, and global logout', async () => {
    await supabaseAuthService.sendPasswordReset('ResetMe@Example.com');
    expect(supabaseAuthMocks.resetPasswordForEmail).toHaveBeenCalledWith(
      'resetme@example.com',
      expect.any(Object)
    );

    await expect(supabaseAuthService.updatePassword('123')).rejects.toThrow(/6 أحرف/);
    expect(supabaseAuthMocks.updateUser).not.toHaveBeenCalled();

    await supabaseAuthService.updatePassword('NewStrongPass123!');
    expect(supabaseAuthMocks.updateUser).toHaveBeenCalledWith({
      password: 'NewStrongPass123!',
    });

    setActiveSupabaseAuthSession({
      access_token: 'tok',
      user: {
        id: '88888888-8888-4888-8888-888888888888',
        email: 'logout@example.com',
        email_confirmed_at: '2026-12-09T10:00:00Z',
        is_anonymous: false,
      } as any,
    } as any);
    expect(getCurrentAuthUid()).toBe('88888888-8888-4888-8888-888888888888');
    expect(getCurrentAuthEmail()).toBe('logout@example.com');

    await supabaseAuthService.logout();
    expect(supabaseAuthMocks.signOut).toHaveBeenCalledWith({ scope: 'global' });
    expect(getCurrentAuthUid()).toBeNull();
    expect(getCurrentAuthEmail()).toBeNull();
  });

  it('guards getSupabaseAccessToken and syncSupabaseRealtimeAuth against unverified, anonymous, role!=authenticated, or mismatched sessions', async () => {
    const setAuthSpy = vi.spyOn(supabase.realtime, 'setAuth').mockResolvedValue(undefined as any);
    const rtUid = '99999999-9999-4999-8999-999999999999';

    // 1. Unverified session returns null access token & refuses realtime auth
    supabaseAuthMocks.getSession.mockResolvedValue({
      data: {
        session: {
          access_token: makeJwt({ sub: rtUid, role: 'authenticated' }),
          user: {
            id: rtUid,
            email: 'unverified@example.com',
            email_confirmed_at: null,
            is_anonymous: false,
          },
        },
      },
      error: null,
    });

    expect(await getSupabaseAccessToken(false)).toBeNull();
    const unverifiedRt = await syncSupabaseRealtimeAuth({ expectedUid: rtUid });
    expect(unverifiedRt.authenticated).toBe(false);
    expect(setAuthSpy).not.toHaveBeenCalled();

    // 2. Role=anon JWT rejected without setting realtime token
    const anonRoleJwt = makeJwt({ sub: rtUid, role: 'anon' });
    supabaseAuthMocks.getSession.mockResolvedValue({
      data: {
        session: {
          access_token: anonRoleJwt,
          user: {
            id: rtUid,
            email: 'rt@example.com',
            email_confirmed_at: '2026-12-09T10:00:00Z',
            is_anonymous: false,
          },
        },
      },
      error: null,
    });

    const badRoleRt = await syncSupabaseRealtimeAuth({ expectedUid: rtUid });
    expect(badRoleRt).toEqual({
      authenticated: false,
      uid: rtUid,
      reason: 'missing_authenticated_role_claim',
    });
    expect(setAuthSpy).not.toHaveBeenCalledWith(anonRoleJwt);

    // 3. Valid authenticated Supabase JWT sets realtime auth and clears cleanly on logout
    const validJwt = makeJwt({ sub: rtUid, role: 'authenticated', email: 'rt@example.com' });
    supabaseAuthMocks.refreshSession.mockResolvedValue({
      data: {
        session: {
          access_token: validJwt,
          expires_at: Math.floor(Date.now() / 1000) + 3600,
          user: {
            id: rtUid,
            email: 'rt@example.com',
            email_confirmed_at: '2026-12-09T10:00:00Z',
            is_anonymous: false,
          },
        },
      },
      error: null,
    });

    expect(await getSupabaseAccessToken(true)).toBe(validJwt);
    const okRt = await syncSupabaseRealtimeAuth({ expectedUid: rtUid, forceRefresh: true });
    expect(okRt).toEqual({ authenticated: true, uid: rtUid });
    expect(setAuthSpy).toHaveBeenCalledWith(validJwt);

    const clearedRt = await syncSupabaseRealtimeAuth({ clear: true });
    expect(clearedRt).toEqual({ authenticated: false, uid: null, reason: 'cleared' });
    expect(setAuthSpy).toHaveBeenCalledWith(null);

    setAuthSpy.mockRestore();
  });

  it('Migration 034 preserves firebase_uid(), enforces authoritative auth.users verification, removes email auto-bridging, protects primary admin/anon tables, and is registered in CI workflow', () => {
    const sql = readProjectFile(
      'supabase/migrations/20261210000034_testhub_supabase_native_auth_transition.sql'
    );
    const workflow = readProjectFile('.github/workflows/deploy-admin-supabase.yml');

    // Preserves public.firebase_uid() cleanly without DROP FUNCTION
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.firebase_uid()');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.firebase_uid');

    // Adds authoritative auth.users check
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.is_auth_email_verified()');
    expect(sql).toContain('FROM auth.users au');
    expect(sql).toContain('au.email_confirmed_at IS NOT NULL');

    // Removes email-only auto-bridging completely and fails closed with IDENTITY_EMAIL_CONFLICT
    const sqlNoComments = sql.replace(/^\s*--.*$/gm, '');
    expect(sqlNoComments).not.toContain('verified_jwt_auto_bridge');
    expect(sql).toContain('IDENTITY_EMAIL_CONFLICT');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.sync_verified_user_profile_atomic(');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.reconcile_firebase_uid_by_verified_email()');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.publish_individual_card_atomic(');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.get_auth_context_diagnostics()');
    expect(sql).toContain("'auth_provider_mode', 'supabase_native'");

    // Keeps anon revoked on sensitive tables
    expect(sql).toContain('REVOKE ALL ON TABLE public.users FROM PUBLIC, anon;');
    expect(sql).toContain('REVOKE ALL ON TABLE public.user_wallets FROM PUBLIC, anon;');
    expect(sql).toContain("NOTIFY pgrst, 'reload schema';");

    expect(workflow).toContain(
      'supabase/migrations/20261210000034_testhub_supabase_native_auth_transition.sql'
    );
  });
});
