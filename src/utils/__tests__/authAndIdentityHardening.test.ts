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
  AuthSyncDiagnosticError,
  CreateCardDiagnosticException,
  IdentityConflictError,
  MissingAuthenticatedRoleClaimError,
  classifyCreateCardError,
  clearResolvedSessionIdentity,
  formatSupabaseError,
  getEffectiveSessionUserId,
  inspectFirebaseIdTokenClaims,
  isIdentityConflictError,
  setResolvedSessionIdentity,
  verifyFirebaseTokenHasAuthenticatedRole,
} from '../../services/supabase';
import { buildMergedAuthenticatedClaims } from '../../../functions/src/claims';
import { backfillAuthenticatedRoleClaims } from '../../../scripts/backfill-firebase-role-claim';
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

  it('fails closed when RPC returns a row whose id does not match caller Firebase UID unless verified in user_identity_mappings', async () => {
    const baseDeps: SyncUserIdentityDeps = {
      callSyncRpc: async () => ({
        data: {
          id: 'different_uid_in_db',
          email: 'user@example.com',
          name: 'Original Owner',
          is_email_verified: true,
          is_admin: true,
        },
        error: null,
      }),
      fetchUserById: vi.fn(),
      findUserByEmail: vi.fn(),
      updateUserById: vi.fn(),
      insertUser: vi.fn(),
    };

    // Without verifyMappedIdentity -> fail closed
    await expect(
      resolveAndSyncUserIdentity(
        baseDeps,
        makeBaseAccount({ id: 'caller_fb_uid', email: 'user@example.com' }),
        { fbEmail: 'user@example.com' }
      )
    ).rejects.toBeInstanceOf(IdentityConflictError);

    // With verifyMappedIdentity returning false -> fail closed
    await expect(
      resolveAndSyncUserIdentity(
        {
          ...baseDeps,
          verifyMappedIdentity: async () => false,
        },
        makeBaseAccount({ id: 'caller_fb_uid', email: 'user@example.com' }),
        { fbEmail: 'user@example.com' }
      )
    ).rejects.toBeInstanceOf(IdentityConflictError);

    // With verifyMappedIdentity returning true AND email mismatch -> fail closed
    await expect(
      resolveAndSyncUserIdentity(
        {
          ...baseDeps,
          verifyMappedIdentity: async () => true,
        },
        makeBaseAccount({ id: 'caller_fb_uid', email: 'other@example.com' }),
        { fbEmail: 'other@example.com' }
      )
    ).rejects.toBeInstanceOf(IdentityConflictError);

    // With verifyMappedIdentity returning true AND matching verified email -> resolves mapped legacy admin
    const mappedSynced = await resolveAndSyncUserIdentity(
      {
        ...baseDeps,
        verifyMappedIdentity: async (fbUid, resolvedId) =>
          fbUid === 'caller_fb_uid' && resolvedId === 'different_uid_in_db',
      },
      makeBaseAccount({ id: 'caller_fb_uid', email: 'user@example.com', isAdmin: false }),
      { fbEmail: 'user@example.com' }
    );
    expect(mappedSynced.id).toBe('different_uid_in_db');
    expect(mappedSynced.isAdmin).toBe(true);

    clearResolvedSessionIdentity();
    setResolvedSessionIdentity('caller_fb_uid', 'different_uid_in_db');
    expect(getEffectiveSessionUserId('caller_fb_uid')).toBe('different_uid_in_db');
    expect(getEffectiveSessionUserId('unrelated_fb_uid')).toBe('unrelated_fb_uid');
    clearResolvedSessionIdentity();
    expect(getEffectiveSessionUserId('caller_fb_uid')).toBe('caller_fb_uid');
  });

  it('fails closed without direct public.users INSERT/UPDATE fallback when sync_verified_user_profile_atomic RPC errors', async () => {
    const fetchSpy = vi.fn();
    const findSpy = vi.fn();
    const updateSpy = vi.fn();
    const insertSpy = vi.fn();

    const makeRpcFailDeps = (error: any): SyncUserIdentityDeps => ({
      callSyncRpc: async () => ({ data: null, error }),
      fetchUserById: fetchSpy,
      findUserByEmail: findSpy,
      updateUserById: updateSpy,
      insertUser: insertSpy,
    });

    // Missing RPC / stale schema cache -> must NOT fall back to direct client table writes
    await expect(
      resolveAndSyncUserIdentity(
        makeRpcFailDeps({ code: 'PGRST202', message: 'Could not find the function sync_verified_user_profile_atomic' }),
        makeBaseAccount({ id: 'uid_no_fallback_1', email: 'nofallback@example.com' }),
        { fbEmail: 'nofallback@example.com' }
      )
    ).rejects.toMatchObject({
      name: 'AuthSyncDiagnosticError',
      stage: 'rpc_sync_user',
      code: 'PGRST202',
    } satisfies Partial<AuthSyncDiagnosticError>);

    // AUTH_ROLE_NOT_AUTHENTICATED -> fail closed with diagnostic stage & code
    await expect(
      resolveAndSyncUserIdentity(
        makeRpcFailDeps({ code: '42501', message: 'AUTH_ROLE_NOT_AUTHENTICATED: missing role claim' }),
        makeBaseAccount({ id: 'uid_no_fallback_2', email: 'anonrole@example.com' }),
        { fbEmail: 'anonrole@example.com' }
      )
    ).rejects.toMatchObject({
      name: 'AuthSyncDiagnosticError',
      stage: 'rpc_sync_user',
      code: '42501',
    } satisfies Partial<AuthSyncDiagnosticError>);

    // PGRST301 / Third-Party Auth rejection -> points to supabase_third_party_auth stage
    await expect(
      resolveAndSyncUserIdentity(
        makeRpcFailDeps({ code: 'PGRST301', message: 'JWSError: No suitable key' }),
        makeBaseAccount({ id: 'uid_no_fallback_3', email: 'tpa@example.com' }),
        { fbEmail: 'tpa@example.com' }
      )
    ).rejects.toMatchObject({
      name: 'AuthSyncDiagnosticError',
      stage: 'supabase_third_party_auth',
      code: 'PGRST301',
    } satisfies Partial<AuthSyncDiagnosticError>);

    expect(fetchSpy).not.toHaveBeenCalled();
    expect(findSpy).not.toHaveBeenCalled();
    expect(updateSpy).not.toHaveBeenCalled();
    expect(insertSpy).not.toHaveBeenCalled();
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

  it('verifies migrations 023 and 024 enforce atomic hashed recovery, service_role-only execution, extensions search_path, and zero destructive SQL', () => {
    const m023Path = path.resolve(
      process.cwd(),
      'supabase/migrations/20261206000023_testhub_secure_atomic_recovery.sql'
    );
    const m024Path = path.resolve(
      process.cwd(),
      'supabase/migrations/20261206000024_testhub_identity_and_recovery_hardening.sql'
    );
    const sql023 = fs.readFileSync(m023Path, 'utf8');
    const sql024 = fs.readFileSync(m024Path, 'utf8');

    expect(sql023).toContain('CREATE TABLE IF NOT EXISTS public.admin_recovery_keys');
    expect(sql023).toContain("encode(digest(v_clean_key, 'sha256'), 'hex')");
    expect(sql023).toContain('pg_advisory_xact_lock');

    expect(sql024).toContain('CREATE OR REPLACE FUNCTION public.firebase_uid()');
    expect(sql024).toContain("auth.jwt() ->> 'user_id'");
    expect(sql024).toContain('FROM public.user_identity_mappings');
    expect(sql024).toContain('REVOKE INSERT, UPDATE, DELETE ON TABLE public.user_identity_mappings FROM authenticated');
    expect(sql024).toContain('SET search_path = public, extensions, pg_temp');
    expect(sql024).toContain("hashtext('testhub_recovery_key_' || v_key_hash)");
    expect(sql024).toContain('REVOKE ALL ON FUNCTION public.secure_link_admin_identity(text, text) FROM PUBLIC, anon, authenticated');
    expect(sql024).toContain('GRANT EXECUTE ON FUNCTION public.secure_link_admin_identity(text, text) TO service_role');
    expect(sql024).toContain('CREATE OR REPLACE FUNCTION public.admin_audit_identity_and_storage_summary()');
    expect(sql024).not.toMatch(/DELETE\s+FROM\s+public\./i);
    expect(sql024).not.toMatch(/TRUNCATE\s+TABLE/i);
    expect(sql024).not.toMatch(/UPDATE\s+public\.users\s+SET\s+id\b/i);
  });

  it('verifies migration 025 and unified rebuild runner cleanly retire legacy groups while protecting abd362103@gmail.com', () => {
    const m025Path = path.resolve(
      process.cwd(),
      'supabase/migrations/20261206000025_testhub_clean_individual_rebuild.sql'
    );
    const sql025 = fs.readFileSync(m025Path, 'utf8');

    // Drops all legacy group/exchange/shared-session tables & backup schemas
    for (const legacyTable of [
      'group_private_messages',
      'group_daily_proof_attempts',
      'group_daily_proofs',
      'group_app_tasks',
      'group_apps',
      'group_members',
      'app_fingerprints',
      'test_groups',
      'daily_proofs',
      'shared_sessions',
      'exchange_requests',
    ]) {
      expect(sql025).toContain(legacyTable);
    }
    expect(sql025).toContain('DROP SCHEMA IF EXISTS backup_legacy_20261204 CASCADE;');
    expect(sql025).toContain('DROP SCHEMA IF EXISTS backup_identity_hardening_20261205 CASCADE;');
    expect(sql025).toContain("WHERE id IN ('group_card_frame', 'group_name_badge')");

    // Redefines delete_card_with_cascade_atomic cleanly without legacy group_members SQL
    const delSection =
      sql025
        .split('CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic')[1]
        ?.split('CREATE OR REPLACE FUNCTION public.reconcile_firebase_uid_by_verified_email')[0] || '';
    expect(delSection).toContain('public.individual_test_tasks');
    expect(delSection).not.toContain('group_members');
    expect(delSection).not.toContain('exchange_requests');

    // Never mutates schema_migrations or storage.objects rows directly via SQL
    const executableSql025 = sql025.replace(/^\s*--.*$/gm, '');
    expect(executableSql025).not.toContain('schema_migrations');
    expect(executableSql025).not.toMatch(/DELETE\s+FROM\s+storage\.objects/i);

    // Service-role-only guarded clean rebuild RPC strictly preserves sole admin abd362103@gmail.com and admin star_transactions
    expect(sql025).toContain('CREATE OR REPLACE FUNCTION public.admin_purge_legacy_trial_data_for_clean_rebuild(');
    expect(sql025).toContain("v_target_email <> 'abd362103@gmail.com'");
    expect(sql025).toContain('ADMIN_IDENTITY_CONFLICT_ABORT');
    expect(sql025).toMatch(
      /DELETE FROM public\.star_transactions\s+WHERE user_id IS DISTINCT FROM v_admin_row\.id;/i
    );
    expect(sql025).not.toMatch(/DELETE FROM public\.star_transactions;/i);
    expect(sql025).toContain(
      'REVOKE ALL ON FUNCTION public.admin_purge_legacy_trial_data_for_clean_rebuild(text) FROM PUBLIC, anon, authenticated;'
    );
    expect(sql025).toContain(
      'GRANT EXECUTE ON FUNCTION public.admin_purge_legacy_trial_data_for_clean_rebuild(text) TO service_role;'
    );

    const runnerPath = path.resolve(
      process.cwd(),
      'supabase/manual_maintenance/execute_clean_rebuild.ts'
    );
    const runnerTs = fs.readFileSync(runnerPath, 'utf8');
    expect(runnerTs).toContain("const KEEP_ADMIN_EMAIL = 'abd362103@gmail.com';");
    expect(runnerTs).toContain('ADMIN_IDENTITY_CONFLICT_ABORT');
    expect(runnerTs).toContain('FIREBASE_ADMIN_CONFLICT_ABORT');
    expect(runnerTs).toContain('FIREBASE_BATCH_DELETE_PARTIAL_ERROR');
    expect(runnerTs).toContain('FIREBASE_POST_DELETE_VERIFICATION_ABORT');
    expect(runnerTs).toContain('createAndVerifyPrePurgeBackup');
    expect(runnerTs).toContain('--backup-only');
    expect(runnerTs).toContain('--firebase-and-storage-only');
    expect(runnerTs).toContain('--db-purge-only');
    expect(runnerTs).toContain('STORAGE_POST_DELETE_VERIFICATION_ABORT');
    expect(runnerTs).toContain('STORAGE_LEGACY_BUCKET_DELETE_ABORT');
    expect(runnerTs).toContain('includeEmptyPlaceholders');
    expect(runnerTs).toContain('supabase.storage.from(bucket).remove');
    expect(runnerTs).toContain("supabase.rpc(\n      'admin_purge_legacy_trial_data_for_clean_rebuild'");

    const imageServiceTs = fs.readFileSync(
      path.resolve(process.cwd(), 'src/services/imageService.ts'),
      'utf8'
    );
    expect(imageServiceTs).not.toContain('uploadStrictPrivateGroupImage');
    expect(imageServiceTs).not.toContain('uploadGroupFrameTemplateImage');
    expect(imageServiceTs).not.toContain('group-proofs');
    expect(imageServiceTs).not.toContain('chat-uploads');
  });

  it('verifies migration 027 enables safe verified-JWT auto-bridging while blocking conflicts and never mutating public.users.id', () => {
    const m027Path = path.resolve(
      process.cwd(),
      'supabase/migrations/20261207000027_testhub_verified_uid_auto_bridge.sql'
    );
    const sql027 = fs.readFileSync(m027Path, 'utf8');

    expect(sql027).toContain('CREATE OR REPLACE FUNCTION public.sync_verified_user_profile_atomic(');
    expect(sql027).toContain('CREATE OR REPLACE FUNCTION public.reconcile_firebase_uid_by_verified_email()');
    expect(sql027).toContain("NULLIF(v_jwt ->> 'sub', '')");
    expect(sql027).toContain("NULLIF(v_jwt ->> 'user_id', '')");
    expect(sql027).toContain('public.firebase_uid()');
    expect(sql027).toContain('EMAIL_VERIFICATION_REQUIRED');
    expect(sql027).toContain('IF v_email_match_count > 1 THEN');
    expect(sql027).toContain('FROM public.user_identity_mappings m');
    expect(sql027).toContain("'verified_jwt_auto_bridge'");
    expect(sql027).toContain('IDENTITY_EMAIL_CONFLICT');
    expect(sql027).toContain(
      'REVOKE ALL ON FUNCTION public.sync_verified_user_profile_atomic(text, text) FROM PUBLIC, anon;'
    );
    expect(sql027).toContain(
      'GRANT EXECUTE ON FUNCTION public.sync_verified_user_profile_atomic(text, text) TO authenticated;'
    );
    expect(sql027).toContain(
      'REVOKE ALL ON FUNCTION public.reconcile_firebase_uid_by_verified_email() FROM PUBLIC, anon;'
    );
    expect(sql027).toContain(
      'GRANT EXECUTE ON FUNCTION public.reconcile_firebase_uid_by_verified_email() TO authenticated;'
    );
    expect(sql027).toContain("NOTIFY pgrst, 'reload schema';");

    const executableSql027 = sql027.replace(/^\s*--.*$/gm, '');
    expect(executableSql027).not.toMatch(/DELETE\s+FROM\s+public\./i);
    expect(executableSql027).not.toMatch(/TRUNCATE\s+TABLE/i);
    expect(executableSql027).not.toMatch(/UPDATE\s+public\.users\s+SET\s+id\b/i);
    expect(executableSql027).not.toContain('schema_migrations');

    const fbServiceTs = fs.readFileSync(
      path.resolve(process.cwd(), 'src/services/firebaseDataService.ts'),
      'utf8'
    );
    expect(fbServiceTs).not.toContain('if (isIdentityConflictError(err))');

    const appContextTs = fs.readFileSync(
      path.resolve(process.cwd(), 'src/context/AppContext.tsx'),
      'utf8'
    );
    const recoveryModalTriggers = appContextTs.match(/setAuthStep\('identity_recovery'\)/g) || [];
    expect(recoveryModalTriggers.length).toBeGreaterThanOrEqual(4);
  });

  it('verifies Firebase JWT claim inspection, role=authenticated guard, and project/UID checks', async () => {
    const b64Url = (obj: Record<string, unknown>) => {
      const bytes = new TextEncoder().encode(JSON.stringify(obj));
      let bin = '';
      for (const b of bytes) bin += String.fromCharCode(b);
      return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    };
    const mkJwt = (payload: Record<string, unknown>) =>
      `${b64Url({ alg: 'RS256', typ: 'JWT' })}.${b64Url(payload)}.sig`;

    const decoded = inspectFirebaseIdTokenClaims(
      mkJwt({
        sub: 'fb_uid_utf8',
        aud: 'testhub-50e79',
        role: 'authenticated',
        email: 'DEV@Example.COM',
        email_verified: true,
        name: 'مطور تِست هب',
      })
    );
    expect(decoded).toMatchObject({
      headerAlg: 'RS256',
      sub: 'fb_uid_utf8',
      aud: 'testhub-50e79',
      role: 'authenticated',
      email: 'dev@example.com',
      emailVerified: true,
    });

    // Rejects missing role claim after bounded retry
    await expect(
      verifyFirebaseTokenHasAuthenticatedRole(
        {
          uid: 'uid_missing_role',
          getIdToken: vi.fn().mockResolvedValue(
            mkJwt({ sub: 'uid_missing_role', aud: 'testhub-50e79', email_verified: true })
          ),
        },
        { expectedProjectId: 'testhub-50e79', retryDelaysMs: [0, 1] }
      )
    ).rejects.toBeInstanceOf(MissingAuthenticatedRoleClaimError);

    // Succeeds when role: authenticated is present
    const verified = await verifyFirebaseTokenHasAuthenticatedRole(
      {
        uid: 'uid_ok',
        getIdToken: vi.fn().mockResolvedValue(
          mkJwt({
            sub: 'uid_ok',
            aud: 'testhub-50e79',
            role: 'authenticated',
            email_verified: true,
          })
        ),
      },
      { expectedProjectId: 'testhub-50e79', retryDelaysMs: [0] }
    );
    expect(verified.claims.role).toBe('authenticated');
  });

  it('verifies Firebase Custom Claims merger, blocking triggers, and paginated admin backfill without privilege escalation', async () => {
    // 1. Claims helper preserves existing claims and never grants admin flags
    const mergedNew = buildMergedAuthenticatedClaims({ tier: 'pro', locale: 'ar' });
    expect(mergedNew).toEqual({
      claims: { tier: 'pro', locale: 'ar', role: 'authenticated' },
      changed: true,
    });
    expect(mergedNew.claims).not.toHaveProperty('admin');
    expect(mergedNew.claims).not.toHaveProperty('is_admin');

    const alreadySet = buildMergedAuthenticatedClaims({ role: 'authenticated', badge: 'tester' });
    expect(alreadySet).toEqual({
      claims: { role: 'authenticated', badge: 'tester' },
      changed: false,
    });

    // 2. Paginated backfill across multiple pages, skipping already-migrated users and preserving claims
    const updates: Array<{ uid: string; claims: Record<string, unknown> }> = [];
    const mockAuthClient = {
      listUsers: vi
        .fn()
        .mockResolvedValueOnce({
          users: [
            { uid: 'u1', email: 'u1@example.com', customClaims: { role: 'authenticated', plan: 'vip' } },
            { uid: 'u2', email: 'u2@example.com', customClaims: { plan: 'free' } },
          ],
          pageToken: 'page_2',
        })
        .mockResolvedValueOnce({
          users: [
            { uid: 'u3', email: 'u3@example.com', customClaims: undefined },
          ],
          pageToken: undefined,
        }),
      setCustomUserClaims: vi.fn(async (uid: string, claims: Record<string, unknown>) => {
        updates.push({ uid, claims });
      }),
    };

    const summary = await backfillAuthenticatedRoleClaims(mockAuthClient, {
      batchSize: 2,
      dryRun: false,
    });

    expect(summary).toEqual({
      dryRun: false,
      totalScanned: 3,
      updatedCount: 2,
      skippedAlreadySetCount: 1,
      failedCount: 0,
      failures: [],
    });
    expect(updates).toEqual([
      { uid: 'u2', claims: { plan: 'free', role: 'authenticated' } },
      { uid: 'u3', claims: { role: 'authenticated' } },
    ]);

    // 3. Dry run scans without mutating
    const drySetSpy = vi.fn();
    const drySummary = await backfillAuthenticatedRoleClaims(
      {
        listUsers: vi.fn().mockResolvedValueOnce({
          users: [{ uid: 'u_dry', customClaims: {} }],
        }),
        setCustomUserClaims: drySetSpy,
      },
      { dryRun: true }
    );
    expect(drySummary.dryRun).toBe(true);
    expect(drySummary.updatedCount).toBe(1);
    expect(drySetSpy).not.toHaveBeenCalled();

    // 4. Functions & Firebase project configuration match testhub-50e79
    const firebaserc = JSON.parse(
      fs.readFileSync(path.resolve(process.cwd(), '.firebaserc'), 'utf8')
    );
    expect(firebaserc.projects?.default).toBe('testhub-50e79');

    const functionsIndexTs = fs.readFileSync(
      path.resolve(process.cwd(), 'functions/src/index.ts'),
      'utf8'
    );
    expect(functionsIndexTs).toContain('beforeUserCreated');
    expect(functionsIndexTs).toContain('beforeUserSignedIn');
    expect(functionsIndexTs).toContain('injectRoleOnUserCreate');
    expect(functionsIndexTs).toContain('injectRoleOnUserSignIn');
    expect(functionsIndexTs).toContain('onAuthUserCreatedSetAuthenticatedRole');
  });

  it('verifies migration 033 auto-creates user_wallets, enforces authenticated role, and preserves RLS & diagnostics', () => {
    const m033Path = path.resolve(
      process.cwd(),
      'supabase/migrations/20261209000033_testhub_google_auth_wallet_and_role_sync.sql'
    );
    const sql033 = fs.readFileSync(m033Path, 'utf8');

    expect(sql033).toContain('CREATE OR REPLACE FUNCTION public.trg_users_ensure_wallet()');
    expect(sql033).toContain('CREATE TRIGGER trg_users_auto_create_wallet');
    expect(sql033).toContain('AFTER INSERT ON public.users');
    expect(sql033).toContain('PERFORM public.ensure_user_wallet(v_uid);');
    expect(sql033).toContain('AUTH_ROLE_NOT_AUTHENTICATED');
    expect(sql033).toContain('INVALID_JWT_ROLE_CLAIM');
    expect(sql033).toContain('CREATE OR REPLACE FUNCTION public.get_auth_context_diagnostics()');
    expect(sql033).toContain('REVOKE ALL ON TABLE public.users FROM PUBLIC, anon;');
    expect(sql033).toContain('REVOKE ALL ON TABLE public.user_wallets FROM PUBLIC, anon;');
    expect(sql033).toContain("NOTIFY pgrst, 'reload schema';");

    const executableSql033 = sql033.replace(/^\s*--.*$/gm, '');
    expect(executableSql033).not.toMatch(/GRANT\s+.*\s+ON\s+(?:TABLE\s+)?public\.users\s+TO\s+anon/i);
    expect(executableSql033).not.toMatch(/DELETE\s+FROM\s+public\./i);
    expect(executableSql033).not.toMatch(/TRUNCATE\s+TABLE/i);
    expect(executableSql033).not.toMatch(/DROP\s+FUNCTION/i);

    const workflowYml = fs.readFileSync(
      path.resolve(process.cwd(), '.github/workflows/deploy-admin-supabase.yml'),
      'utf8'
    );
    expect(workflowYml).toContain('20261209000033_testhub_google_auth_wallet_and_role_sync.sql');

    // Static check: no secret service account credentials or JWT console logging in src/
    const fbDataServiceTs = fs.readFileSync(
      path.resolve(process.cwd(), 'src/services/firebaseDataService.ts'),
      'utf8'
    );
    expect(fbDataServiceTs).not.toContain('PRIVATE KEY');
    expect(fbDataServiceTs).not.toMatch(/console\.log\([^)]*token/i);
  });

  it('verifies user_wallets initialization after RPC sync and blocks silently missing wallets', async () => {
    const syncRpcResponse = {
      data: {
        id: 'uid_wallet_check_1',
        email: 'wallet@example.com',
        name: 'Wallet Tester',
        avatar_url: 'https://cdn.example.com/a.webp',
        is_email_verified: true,
        is_admin: false,
      },
      error: null,
    };

    await expect(
      resolveAndSyncUserIdentity(
        {
          callSyncRpc: async () => syncRpcResponse,
          verifyWalletInitialized: async () => false,
        },
        makeBaseAccount({ id: 'uid_wallet_check_1', email: 'wallet@example.com' }),
        { fbEmail: 'wallet@example.com' }
      )
    ).rejects.toMatchObject({
      name: 'AuthSyncDiagnosticError',
      stage: 'wallet_init',
      code: 'WALLET_NOT_INITIALIZED',
    } satisfies Partial<AuthSyncDiagnosticError>);

    const okUser = await resolveAndSyncUserIdentity(
      {
        callSyncRpc: async () => syncRpcResponse,
        verifyWalletInitialized: async (uid) => uid === 'uid_wallet_check_1',
      },
      makeBaseAccount({ id: 'uid_wallet_check_1', email: 'wallet@example.com' }),
      { fbEmail: 'wallet@example.com' }
    );
    expect(okUser.id).toBe('uid_wallet_check_1');
  });
});

