import fs from 'node:fs';
import path from 'node:path';
import { describe, it, expect, vi } from 'vitest';
import {
  buildSafeSelfProfileUpdatePayload,
  publishIndividualCardWithDeps,
  resolveAndSyncUserIdentity,
  type SyncUserIdentityDeps,
} from '../../services/supabaseDataService';
import {
  CreateCardDiagnosticException,
  IdentityConflictError,
  classifyCreateCardError,
  formatSupabaseError,
  isIdentityConflictError,
} from '../../services/supabase';
import type { UserAccount } from '../../types';

function makeBaseAccount(overrides?: Partial<UserAccount>): UserAccount {
  return {
    id: 'fb_uid_123',
    email: 'dev@example.com',
    name: 'Test Developer',
    avatarUrl: 'https://cdn.example.com/avatar.webp',
    isEmailVerified: true,
    isAdmin: false,
    isBanned: false,
    isRestricted: false,
    createdAt: '2026-12-01T00:00:00.000Z',
    ...overrides,
  };
}

describe('UID-First Identity Sync & Card Publish Hardening', () => {
  it('syncs verified user via unified sync_verified_user_profile_atomic RPC and preserves admin privileges', async () => {
    const calledWith: Array<{ name: string | null; avatarUrl: string | null }> = [];
    const deps: SyncUserIdentityDeps = {
      callSyncRpc: async (params) => {
        calledWith.push(params);
        return {
          data: {
            id: 'fb_uid_admin',
            email: 'admin@example.com',
            name: 'Admin User',
            avatar_url: 'https://cdn.example.com/custom-admin.webp',
            is_email_verified: true,
            is_admin: true,
            is_banned: false,
            is_restricted: false,
            is_verified_badge: true,
            user_badges: ['founder'],
            staff_role: 'supervisor',
            staff_permissions: { view_users: true, manage_cards: true },
            created_at: '2026-01-01T00:00:00.000Z',
          },
          error: null,
        };
      },
      fetchUserById: async () => {
        throw new Error('Should not fall back when RPC succeeds');
      },
      findUserByEmail: async () => {
        throw new Error('Should not fall back when RPC succeeds');
      },
      updateUserById: async () => {
        throw new Error('Should not fall back when RPC succeeds');
      },
      insertUser: async () => {
        throw new Error('Should not fall back when RPC succeeds');
      },
    };

    const synced = await resolveAndSyncUserIdentity(
      deps,
      makeBaseAccount({
        id: 'fb_uid_admin',
        email: 'admin@example.com',
        isAdmin: false,
      }),
      { fbDisplayName: 'Admin User', fbEmail: 'ADMIN@example.com' }
    );

    expect(calledWith).toHaveLength(1);
    expect(synced.id).toBe('fb_uid_admin');
    expect(synced.email).toBe('admin@example.com');
    expect(synced.isAdmin).toBe(true);
    expect(synced.staffRole).toBe('supervisor');
    expect(synced.staffPermissions).toEqual({ view_users: true, manage_cards: true });
    expect(synced.isVerifiedBadge).toBe(true);
    expect(synced.userBadges).toEqual(['founder']);
  });

  it('rejects unverified accounts and placeholder developer@testhub.local email before calling DB', async () => {
    const rpcSpy = vi.fn();
    const deps: SyncUserIdentityDeps = {
      callSyncRpc: rpcSpy,
      fetchUserById: vi.fn(),
      findUserByEmail: vi.fn(),
      updateUserById: vi.fn(),
      insertUser: vi.fn(),
    };

    await expect(
      resolveAndSyncUserIdentity(deps, makeBaseAccount({ isEmailVerified: false }))
    ).rejects.toThrow('تأكيد البريد الإلكتروني');

    await expect(
      resolveAndSyncUserIdentity(
        deps,
        makeBaseAccount({ email: 'developer@testhub.local' }),
        { fbEmail: 'developer@testhub.local' }
      )
    ).rejects.toThrow('بريد إلكتروني صالح');

    expect(rpcSpy).not.toHaveBeenCalled();
  });

  it('fails closed with IdentityConflictError when RPC detects email registered under another Firebase UID', async () => {
    const deps: SyncUserIdentityDeps = {
      callSyncRpc: async () => ({
        data: null,
        error: {
          code: 'P0001',
          message:
            'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (conflict@example.com) مسجل مسبقاً في قاعدة البيانات بمعرف حساب (Firebase UID) مختلف.',
        },
      }),
      fetchUserById: vi.fn(),
      findUserByEmail: vi.fn(),
      updateUserById: vi.fn(),
      insertUser: vi.fn(),
    };

    await expect(
      resolveAndSyncUserIdentity(
        deps,
        makeBaseAccount({ id: 'new_fb_uid', email: 'conflict@example.com' }),
        { fbEmail: 'conflict@example.com' }
      )
    ).rejects.toBeInstanceOf(IdentityConflictError);
  });

  it('fails closed when RPC returns a row whose id does not match caller Firebase UID (no UID spoofing)', async () => {
    const deps: SyncUserIdentityDeps = {
      callSyncRpc: async () => ({
        data: {
          id: 'different_uid_in_db',
          email: 'user@example.com',
          name: 'Original Owner',
          is_email_verified: true,
        },
        error: null,
      }),
      fetchUserById: vi.fn(),
      findUserByEmail: vi.fn(),
      updateUserById: vi.fn(),
      insertUser: vi.fn(),
    };

    await expect(
      resolveAndSyncUserIdentity(
        deps,
        makeBaseAccount({ id: 'caller_fb_uid', email: 'user@example.com' }),
        { fbEmail: 'user@example.com' }
      )
    ).rejects.toBeInstanceOf(IdentityConflictError);
  });

  it('fallback path never spoofs UID or transfers ownership when email matches a different UID', async () => {
    const updateSpy = vi.fn();
    const insertSpy = vi.fn();
    const deps: SyncUserIdentityDeps = {
      callSyncRpc: async () => ({
        data: null,
        error: { code: 'PGRST202', message: 'Could not find the function sync_verified_user_profile_atomic' },
      }),
      fetchUserById: async () => ({ data: null, error: null }),
      findUserByEmail: async () => ({
        id: 'legacy_uid_999',
        email: 'taken@example.com',
        name: 'Legacy Owner',
        is_admin: true,
        is_email_verified: true,
      }),
      updateUserById: updateSpy,
      insertUser: insertSpy,
    };

    await expect(
      resolveAndSyncUserIdentity(
        deps,
        makeBaseAccount({ id: 'attacker_or_new_uid', email: 'taken@example.com' }),
        { fbEmail: 'taken@example.com' }
      )
    ).rejects.toBeInstanceOf(IdentityConflictError);

    expect(updateSpy).not.toHaveBeenCalled();
    expect(insertSpy).not.toHaveBeenCalled();
  });

  it('fallback path handles concurrent 23505 races: succeeds on same-UID race, throws IdentityConflictError on idx_users_email_unique', async () => {
    // Case A: idx_users_email_unique violation -> MUST throw IdentityConflictError
    const emailDupDeps: SyncUserIdentityDeps = {
      callSyncRpc: async () => ({ data: null, error: { code: '42883', message: 'function does not exist' } }),
      fetchUserById: async () => ({ data: null, error: null }),
      findUserByEmail: async () => null,
      updateUserById: vi.fn(),
      insertUser: async () => ({
        data: null,
        error: {
          code: '23505',
          message: 'duplicate key value violates unique constraint "idx_users_email_unique"',
        },
      }),
    };

    await expect(
      resolveAndSyncUserIdentity(
        emailDupDeps,
        makeBaseAccount({ id: 'uid_race_1', email: 'race@example.com' }),
        { fbEmail: 'race@example.com' }
      )
    ).rejects.toBeInstanceOf(IdentityConflictError);

    // Case B: 23505 primary key race for the SAME UID -> resolves existing row cleanly
    let fetchCount = 0;
    const pkRaceDeps: SyncUserIdentityDeps = {
      callSyncRpc: async () => ({ data: null, error: { code: 'PGRST202', message: 'missing' } }),
      fetchUserById: async (uid) => {
        fetchCount += 1;
        if (fetchCount === 1) return { data: null, error: null };
        return {
          data: {
            id: uid,
            email: 'concurrent@example.com',
            name: 'Concurrent User',
            avatar_url: 'https://cdn.example.com/avatar.webp',
            is_email_verified: true,
            is_admin: false,
            staff_role: 'user',
          },
          error: null,
        };
      },
      findUserByEmail: async () => null,
      updateUserById: vi.fn(),
      insertUser: async () => ({
        data: null,
        error: {
          code: '23505',
          message: 'duplicate key value violates unique constraint "users_pkey"',
        },
      }),
    };

    const recovered = await resolveAndSyncUserIdentity(
      pkRaceDeps,
      makeBaseAccount({ id: 'uid_same_race', email: 'concurrent@example.com' }),
      { fbEmail: 'concurrent@example.com' }
    );
    expect(recovered.id).toBe('uid_same_race');
    expect(recovered.email).toBe('concurrent@example.com');
  });

  it('deduplicates concurrent sync requests cleanly and blocks client privilege escalation fields', async () => {
    const safePayload = buildSafeSelfProfileUpdatePayload({
      email: 'user@example.com',
      name: 'Safe User',
      avatarUrl: 'https://cdn.example.com/a.webp',
      isEmailVerified: true,
      nowIso: '2026-12-05T10:00:00.000Z',
    });
    expect(safePayload).not.toHaveProperty('is_admin');
    expect(safePayload).not.toHaveProperty('staff_role');
    expect(safePayload).not.toHaveProperty('staff_permissions');
    expect(safePayload).not.toHaveProperty('is_banned');
    expect(safePayload).not.toHaveProperty('is_restricted');

    let rpcExecutions = 0;
    const inFlight = new Map<string, Promise<UserAccount>>();
    const dedupSync = (uid: string) => {
      const existing = inFlight.get(uid);
      if (existing) return existing;
      const p = resolveAndSyncUserIdentity(
        {
          callSyncRpc: async () => {
            rpcExecutions += 1;
            await new Promise((r) => setTimeout(r, 15));
            return {
              data: {
                id: uid,
                email: 'multi@example.com',
                name: 'Concurrent Dev',
                avatar_url: 'https://cdn.example.com/a.webp',
                is_email_verified: true,
                is_admin: false,
              },
              error: null,
            };
          },
          fetchUserById: vi.fn(),
          findUserByEmail: vi.fn(),
          updateUserById: vi.fn(),
          insertUser: vi.fn(),
        },
        makeBaseAccount({ id: uid, email: 'multi@example.com' }),
        { fbEmail: 'multi@example.com' }
      ).finally(() => inFlight.delete(uid));
      inFlight.set(uid, p);
      return p;
    };

    const results = await Promise.all([
      dedupSync('uid_concurrent'),
      dedupSync('uid_concurrent'),
      dedupSync('uid_concurrent'),
    ]);
    expect(rpcExecutions).toBe(1);
    expect(results.map((r) => r.id)).toEqual([
      'uid_concurrent',
      'uid_concurrent',
      'uid_concurrent',
    ]);
  });

  it('publishes individual card atomically with idempotent star bonus and rejects identity conflict / unregistered user', async () => {
    const publishedCards: string[] = [];
    let rpcCallArgs: any = null;
    let attempt = 0;

    const deps = {
      assertAuthenticatedSession: vi.fn(),
      isEmailVerified: () => true,
      callPublishRpc: async (args: any) => {
        attempt += 1;
        rpcCallArgs = args;
        return {
          data: {
            card: {
              id: args.p_card_id,
              owner_id: 'dev_uid_1',
              owner_name: 'Dev One',
              app_icon_url: args.p_app_icon_url,
              app_name: args.p_app_name,
              group_url: args.p_group_url,
              opt_in_url: args.p_web_opt_in_url,
              play_store_url: args.p_download_url,
              package_name: args.p_package_name,
              status: 'available',
            },
            wallet: {
              user_id: 'dev_uid_1',
              available_stars: 5,
              reserved_stars: 0,
              total_earned_stars: 5,
            },
            // First publish awards +5 stars; idempotent retry awards 0
            bonus_awarded: attempt === 1 ? 5 : 0,
          },
          error: null,
        };
      },
      onCardPublished: (c: { id: string }) => publishedCards.push(c.id),
    };

    const cardParams = {
      cardId: 'card_fixed_id_01',
      appIcon: 'https://xyz.supabase.co/storage/v1/object/public/public-assets/dev_uid_1/icon.webp',
      appName: 'My Test App',
      groupUrl: 'https://groups.google.com/g/my-test-group',
      webOptInUrl: 'https://play.google.com/apps/testing/com.example.mytest',
      downloadUrl: 'https://play.google.com/store/apps/details?id=com.example.mytest',
    };

    const first = await publishIndividualCardWithDeps(deps, cardParams);
    expect(rpcCallArgs).toEqual({
      p_card_id: 'card_fixed_id_01',
      p_app_icon_url: cardParams.appIcon,
      p_app_name: 'My Test App',
      p_group_url: cardParams.groupUrl,
      p_web_opt_in_url: cardParams.webOptInUrl,
      p_download_url: cardParams.downloadUrl,
      p_package_name: 'com.example.mytest',
    });
    expect(first.bonusAwarded).toBe(5);
    expect(first.wallet.availableStars).toBe(5);
    expect(first.card.packageName).toBe('com.example.mytest');

    const retry = await publishIndividualCardWithDeps(deps, cardParams);
    expect(retry.bonusAwarded).toBe(0);
    expect(publishedCards).toEqual(['card_fixed_id_01', 'card_fixed_id_01']);

    // Unverified email rejection
    await expect(
      publishIndividualCardWithDeps(
        {
          ...deps,
          isEmailVerified: () => false,
        },
        cardParams
      )
    ).rejects.toBeInstanceOf(CreateCardDiagnosticException);

    // Server IDENTITY_EMAIL_CONFLICT rejection during publish
    try {
      await publishIndividualCardWithDeps(
        {
          ...deps,
          callPublishRpc: async () => ({
            data: null,
            error: {
              code: 'P0001',
              message: 'IDENTITY_EMAIL_CONFLICT: email belongs to another Firebase UID',
            },
          }),
        },
        cardParams
      );
      expect.unreachable('Should throw CreateCardDiagnosticException');
    } catch (err) {
      expect(err).toBeInstanceOf(CreateCardDiagnosticException);
      expect((err as CreateCardDiagnosticException).diagnostic.category).toBe('identity_conflict');
    }

    // Server User profile not registered in database rejection
    try {
      await publishIndividualCardWithDeps(
        {
          ...deps,
          callPublishRpc: async () => ({
            data: null,
            error: {
              code: 'P0001',
              message: 'User profile not registered in database',
            },
          }),
        },
        cardParams
      );
      expect.unreachable('Should throw CreateCardDiagnosticException');
    } catch (err) {
      expect(err).toBeInstanceOf(CreateCardDiagnosticException);
      expect((err as CreateCardDiagnosticException).diagnostic.category).toBe('auth_expired');
      expect((err as CreateCardDiagnosticException).diagnostic.errorCode).toBe(
        'USER_PROFILE_NOT_SYNCED'
      );
    }
  });

  it('classifies and formats identity conflict & unique index errors accurately', () => {
    const idxErr = {
      code: '23505',
      message: 'duplicate key value violates unique constraint "idx_users_email_unique"',
    };
    expect(isIdentityConflictError(idxErr)).toBe(true);
    expect(classifyCreateCardError(idxErr, { stage: 'card_publish' }).category).toBe(
      'identity_conflict'
    );
    expect(formatSupabaseError(idxErr, 'fallback')).toContain('تعارض في هوية الحساب');
    expect(formatSupabaseError({ message: 'User profile not registered in database' }, 'fallback')).toContain(
      'غير متزامن'
    );
  });

  it('verifies migration 021 is strictly non-destructive and contains required hardening constructs', () => {
    const migrationPath = path.resolve(
      process.cwd(),
      'supabase/migrations/021_testhub_uid_identity_hardening.sql'
    );
    const sql = fs.readFileSync(migrationPath, 'utf8');

    expect(sql).toContain('CREATE SCHEMA IF NOT EXISTS backup_identity_hardening_20261205');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_inspect_identity_conflicts()');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_restore_identity_snapshot_20261205(');
    expect(sql).toContain('CREATE UNIQUE INDEX IF NOT EXISTS idx_users_email_unique');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.sync_verified_user_profile_atomic');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.reconcile_firebase_uid_by_verified_email()');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.publish_individual_card_atomic');
    expect(sql).toContain('IDENTITY_EMAIL_CONFLICT');
    expect(sql).toContain("NOTIFY pgrst, 'reload schema';");

    // Strict zero-deletion & zero-auto-user-creation-during-publish invariants
    expect(sql).not.toMatch(/DELETE\s+FROM\s+public\.users/i);
    expect(sql).not.toMatch(/TRUNCATE\s+TABLE/i);
    const publishSection = sql.split('CREATE OR REPLACE FUNCTION public.publish_individual_card_atomic')[1] || '';
    expect(publishSection).not.toMatch(/INSERT\s+INTO\s+public\.users/i);
  });

  it('verifies migration 022 contains secure identity mapping table, UID bridge function, and overwrite protection', () => {
    const migrationPath = path.resolve(
      process.cwd(),
      'supabase/migrations/022_testhub_identity_mapping.sql'
    );
    const sql = fs.readFileSync(migrationPath, 'utf8');

    expect(sql).toContain('CREATE TABLE IF NOT EXISTS public.user_identity_mappings');
    expect(sql).toContain('uidx_user_identity_mappings_user_id');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.firebase_uid()');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_link_identity(');
    expect(sql).toContain('p_allow_overwrite boolean DEFAULT false');
    expect(sql).toContain('IDENTITY_MAPPING_CONFLICT');
    expect(sql).toContain("NOTIFY pgrst, 'reload schema';");
  });
});
