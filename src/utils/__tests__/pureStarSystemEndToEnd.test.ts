import fs from 'node:fs';
import path from 'node:path';
import { describe, it, expect, vi } from 'vitest';
import {
  clearResolvedSessionIdentity,
  formatSupabaseError,
  getEffectiveSessionUserId,
  hasResolvedSessionIdentityFor,
  IdentityConflictError,
  setResolvedSessionIdentity,
} from '../../services/supabase';
import {
  mapCardRow,
  mapProofRow,
  mapTaskRow,
  mapViolationRow,
  mapWalletRow,
  publishIndividualCardWithDeps,
  resolveAndSyncUserIdentity,
  type SyncUserIdentityDeps,
} from '../../services/supabaseDataService';
import {
  clearSignedUrlCache,
  computeBlobSha256Hex,
  resolveStorageImageUrlDetailed,
} from '../../services/imageService';
import { clearAppImageCaches } from '../../components/common/AppImage';
import type { UserAccount } from '../../types';

const ROOT = process.cwd();

function readProjectFile(relPath: string): string {
  return fs.readFileSync(path.resolve(ROOT, relPath), 'utf8');
}

function makeAccount(overrides?: Partial<UserAccount>): UserAccount {
  return {
    id: 'supabase_uid_default',
    email: 'dev@example.com',
    name: 'Developer',
    avatarUrl: 'https://cdn.example.com/avatar.webp',
    isEmailVerified: true,
    isAdmin: false,
    isBanned: false,
    isRestricted: false,
    createdAt: '2026-12-08T00:00:00.000Z',
    ...overrides,
  };
}

describe('TestHub Pure Individual Star System — 16+ End-to-End Scenarios & Contracts', () => {
  it('1. Requires exact native Supabase UID matching and fails closed on profile ID mismatch', async () => {
    clearResolvedSessionIdentity();
    expect(hasResolvedSessionIdentityFor('auth_linked')).toBe(false);

    const linked = await resolveAndSyncUserIdentity(
      {
        callSyncRpc: async () => ({
          data: {
            id: 'auth_linked',
            email: 'linked@example.com',
            name: 'Linked Dev',
            is_email_verified: true,
            is_admin: false,
          },
          error: null,
        }),
        fetchUserById: vi.fn(),
        findUserByEmail: vi.fn(),
        updateUserById: vi.fn(),
        insertUser: vi.fn(),
      },
      makeAccount({ id: 'auth_linked', email: 'linked@example.com' }),
      { authEmail: 'linked@example.com' }
    );
    expect(linked.id).toBe('auth_linked');

    setResolvedSessionIdentity('auth_linked', 'auth_linked');
    expect(hasResolvedSessionIdentityFor('auth_linked')).toBe(true);
    expect(hasResolvedSessionIdentityFor('auth_other')).toBe(false);
    expect(getEffectiveSessionUserId('auth_linked')).toBe('auth_linked');
    expect(getEffectiveSessionUserId('auth_other')).toBe('auth_other');

    await expect(
      resolveAndSyncUserIdentity(
        {
          callSyncRpc: async () => ({
            data: {
              id: 'legacy_db_uid_1',
              email: 'linked@example.com',
              name: 'Linked Dev',
              is_email_verified: true,
            },
            error: null,
          }),
          fetchUserById: vi.fn(),
          findUserByEmail: vi.fn(),
          updateUserById: vi.fn(),
          insertUser: vi.fn(),
        },
        makeAccount({ id: 'auth_unlinked', email: 'linked@example.com' }),
        { authEmail: 'linked@example.com' }
      )
    ).rejects.toBeInstanceOf(IdentityConflictError);

    clearResolvedSessionIdentity();
    expect(hasResolvedSessionIdentityFor('auth_linked')).toBe(false);
  });

  it('2. Publishes individual card with +5 stars idempotently and removes legacy is_group_only & 14-quota defaults', async () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    let callCount = 0;
    const deps = {
      assertAuthenticatedSession: vi.fn(),
      isEmailVerified: () => true,
      callPublishRpc: async (args: Record<string, unknown>) => {
        callCount += 1;
        return {
          data: {
            card: {
              id: args.p_card_id,
              owner_id: 'dev_1',
              app_name: args.p_app_name,
              app_icon_url: args.p_app_icon_url,
              group_url: args.p_group_url,
              opt_in_url: args.p_web_opt_in_url,
              play_store_url: args.p_download_url,
              package_name: args.p_package_name,
              status: 'available',
            },
            wallet: { user_id: 'dev_1', available_stars: 5, reserved_stars: 0 },
            bonus_awarded: callCount === 1 ? 5 : 0,
          },
          error: null,
        };
      },
      onCardPublished: vi.fn(),
    };

    const params = {
      cardId: 'card_pure_01',
      appIcon: 'https://xyz.supabase.co/storage/v1/object/public/public-assets/dev_1/icon.webp',
      appName: 'Pure Star App',
      groupUrl: 'https://groups.google.com/g/pure-star-testers',
      webOptInUrl: 'https://play.google.com/apps/testing/com.pure.star',
      downloadUrl: 'https://play.google.com/store/apps/details?id=com.pure.star',
    };

    const first = await publishIndividualCardWithDeps(deps, params);
    const second = await publishIndividualCardWithDeps(deps, params);
    expect(first.bonusAwarded).toBe(5);
    expect(second.bonusAwarded).toBe(0);
    expect(first.card.requiredTestersCount).toBeUndefined();
    expect(first.card.groupUrl).toBe('https://groups.google.com/g/pure-star-testers');

    const publishSql = sql032
      .split('CREATE OR REPLACE FUNCTION public.publish_individual_card_atomic')[1]
      .split('CREATE OR REPLACE FUNCTION public.start_individual_test_task_atomic')[0];
    expect(publishSql).not.toContain('is_group_only');
    expect(publishSql).not.toContain('required_testers_count');
  });

  it('3. Rejects self-testing strictly in RPC contract and error formatting', () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    expect(sql032).toContain('IF v_card.owner_id = v_tester_id THEN');
    expect(sql032).toContain("RAISE EXCEPTION 'Self-testing forbidden");
    expect(formatSupabaseError({ message: 'Self-testing forbidden' }, 'fallback')).toContain(
      'تطبيقك الشخصي'
    );
  });

  it('4. Enforces escrow reservation, insufficient_balance blackout, paused guard, and automatic balance recovery', () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    const startFn = sql032
      .split('CREATE OR REPLACE FUNCTION public.start_individual_test_task_atomic')[1]
      .split('CREATE OR REPLACE FUNCTION public.record_individual_task_step_atomic')[0];

    expect(startFn).toContain("pg_advisory_xact_lock(hashtext('start_task_'");
    expect(startFn).toContain("COALESCE(v_card.is_paused, false) AND v_card.status <> 'insufficient_balance'");
    expect(startFn).toContain("WHEN status IN ('available', 'completed', 'insufficient_balance') THEN 'testing'");
    expect(startFn).toContain('is_paused = false');
    expect(startFn).toContain('insufficient_balance_since = NULL');
    expect(startFn).toContain('PERFORM public.refresh_owner_cards_balance_status(v_card.owner_id);');
    expect(startFn).toContain("'group_url', v_card.group_url");
    expect(startFn).toContain("'web_opt_in_url', v_card.opt_in_url");
    expect(startFn).toContain("'download_url', v_card.play_store_url");
    expect(startFn).toContain("'card', v_card_json");

    expect(mapCardRow({ id: 'c_insuff', status: 'insufficient_balance' }).status).toBe(
      'insufficient_balance'
    );
  });

  it('5. Enforces 4-step sequential guard preserving Google Play Testing Group step', () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    const stepFn = sql032
      .split('CREATE OR REPLACE FUNCTION public.record_individual_task_step_atomic')[1]
      .split('CREATE OR REPLACE FUNCTION public.submit_individual_proof_atomic')[0];

    expect(stepFn).toContain("IF p_step = 'google_group'");
    expect(stepFn).toContain("ELSIF p_step = 'web_opt_in'");
    expect(stepFn).toContain('IF NOT v_task.google_group_joined THEN');
    expect(stepFn).toContain("ELSIF p_step = 'play_store_click'");
    expect(stepFn).toContain('IF NOT v_task.google_group_joined OR NOT v_task.web_opt_in_completed THEN');
    expect(stepFn).toContain("v_task.status IN ('cancelled', 'deleted_card', 'completed', 'paused_insufficient_balance')");

    const mappedTask = mapTaskRow({
      id: 't_seq',
      card_id: 'c_seq',
      app_owner_id: 'o1',
      tester_id: 't1',
      google_group_joined: true,
      web_opt_in_completed: true,
      download_link_clicked: false,
      group_url: 'https://groups.google.com/g/app-testers',
    });
    expect(mappedTask.groupUrl).toBe('https://groups.google.com/g/app-testers');
    expect(mappedTask.googleGroupJoined).toBe(true);
    expect(mappedTask.downloadLinkClicked).toBe(false);
  });

  it('6. Computes deterministic SHA-256 checksums and rejects duplicate screenshot hashes in submit_individual_proof_atomic', async () => {
    const bytes = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]);
    const h1 = await computeBlobSha256Hex(new Blob([bytes]));
    const h2 = await computeBlobSha256Hex(new Blob([bytes]));
    const h3 = await computeBlobSha256Hex(new Blob([new Uint8Array([1, 2, 3, 4, 5, 6, 7, 9])]));
    expect(h1).toMatch(/^[a-f0-9]{64}$/);
    expect(h1).toBe(h2);
    expect(h1).not.toBe(h3);

    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    expect(sql032).toContain("IF v_hash !~ '^[a-f0-9]{64}$'");
    expect(sql032).toContain("AND file_hash = v_hash");
    expect(sql032).toContain("AND status <> 'rejected'");
    expect(sql032).toContain('Duplicate screenshot rejected');
  });

  it('7. Enforces UTC daily proof uniqueness and download proof prerequisite before daily proofs', () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    const submitFn = sql032
      .split('CREATE OR REPLACE FUNCTION public.submit_individual_proof_atomic')[1]
      .split('CREATE OR REPLACE FUNCTION public.review_individual_proof_atomic')[0];

    expect(submitFn).toContain("pg_advisory_xact_lock(hashtext('submit_proof_'");
    expect(submitFn).toContain("v_utc_date date := (v_now AT TIME ZONE 'UTC')::date;");
    expect(submitFn).toContain("IF v_task.download_proof_status <> 'accepted' OR v_task.testing_started_at IS NULL THEN");
    expect(submitFn).toContain("AND proof_utc_date = v_utc_date");
    expect(submitFn).toContain('Daily proof already submitted for today (UTC)');
  });

  it('8. Executes compensating storage cleanup on proof submit failure without allowing accepted/pending evidence tampering', () => {
    const modal = readProjectFile('src/components/modals/AppTestingWorkspaceModal.tsx');
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );

    expect(modal).toContain('let uploaded: StrictIndividualProofUploadResult | null = null;');
    expect(modal).toContain("await deleteImageFromStorage(uploaded.storagePath, 'proofs').catch(() => {});");

    const deletePolicy = sql032.slice(sql032.indexOf('DROP POLICY IF EXISTS testhub_proofs_private_delete'));
    expect(deletePolicy).toContain('AND NOT EXISTS (');
    expect(deletePolicy).toContain("ip.status IN ('pending', 'accepted')");
  });

  it('9. Enforces owner/admin review, blocks self-review unconditionally, and supports rejection retry attempts', () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    const reviewFn = sql032
      .split('CREATE OR REPLACE FUNCTION public.review_individual_proof_atomic')[1]
      .split('CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic')[0];

    expect(reviewFn).toContain('IF v_proof.tester_id = v_reviewer THEN');
    expect(reviewFn).toContain("RAISE EXCEPTION 'Forbidden: self-review of own proof is not allowed'");
    expect(reviewFn).toContain('Rejection reason required');
    expect(reviewFn).toContain('SELECT count(*)::integer');
    expect(reviewFn).toContain("status IN ('pending_steps', 'awaiting_download_proof', 'active', 'paused_insufficient_balance')");

    const retryProof = mapProofRow({
      id: 'p_retry',
      task_id: 't1',
      card_id: 'c1',
      app_owner_id: 'o1',
      tester_id: 'u1',
      proof_kind: 'download',
      proof_utc_date: '2026-12-08',
      day_number: 0,
      storage_path: 'u1/t1/retry.webp',
      file_hash: 'a'.repeat(64),
      status: 'rejected',
      attempt_number: 2,
      rejection_reason: 'الصورة غير واضحة',
    });
    expect(retryProof.attemptNumber).toBe(2);
    expect(retryProof.rejectionReason).toBe('الصورة غير واضحة');
  });

  it('10. Maps missed day penalties and enforces auto-freeze guard on uploads and task starts', () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    expect(sql032).toContain('public.is_user_unfrozen_and_active(public.firebase_uid())');
    expect(sql032).toContain('COALESCE(w.is_frozen, false) = false');

    const wallet = mapWalletRow({ user_id: 'u_f', is_frozen: true, violations_count: 3 });
    const vio = mapViolationRow({
      id: 'v1',
      user_id: 'u_f',
      violation_type: 'missed_day',
      penalty_stars_deducted: 2,
      penalty_stars_transferred: 2,
    });
    expect(wallet.isFrozen).toBe(true);
    expect(vio.penaltyStarsDeducted).toBe(2);
  });

  it('11. Supports grace-period violation card deletion and admin restore RPC contracts', () => {
    const sql030 = readProjectFile(
      'supabase/migrations/20261208000030_testhub_star_dashboard_and_rpcs_sync.sql'
    );
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    expect(sql030).toContain('CREATE OR REPLACE FUNCTION public.admin_restore_card_atomic(');
    expect(sql032).toContain(
      'ALTER FUNCTION public.admin_restore_card_atomic(text, text) SECURITY DEFINER SET search_path = public, pg_temp;'
    );
    expect(
      mapCardRow({
        id: 'c_del',
        status: 'deleted_violations',
        deleted_reason: 'انتهاء مهلة شحن الرصيد',
      }).deletedReason
    ).toBe('انتهاء مهلة شحن الرصيد');
  });

  it('12. Runs pure-star delete_card_with_cascade_atomic with escrow refund and zero legacy group references, protecting abd362103@gmail.com', () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    const delCardFn = sql032
      .split('CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic')[1]
      .split('CREATE OR REPLACE FUNCTION public.admin_delete_user_atomic')[0];
    const delUserFn = sql032
      .split('CREATE OR REPLACE FUNCTION public.admin_delete_user_atomic')[1]
      .split('-- Hardened search_path & strict EXECUTE grants')[0];

    expect(delCardFn).toContain('escrow_release');
    expect(delCardFn).toContain("'proof_storage_paths', to_jsonb(v_proof_paths)");
    expect(delCardFn).not.toContain('group_members');
    expect(delCardFn).not.toContain('test_groups');
    expect(delCardFn).not.toContain('exchange_requests');

    expect(delUserFn).toContain("lower(trim(COALESCE(v_target.email, ''))) = 'abd362103@gmail.com'");
    expect(delUserFn).not.toContain('group_members');
  });

  it('13. Audits RLS, REVOKE/GRANT privileges, column protection triggers, and storage policies across all 11 tables/buckets', () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    const requiredRlsTables = [
      'public.users',
      'public.cards',
      'public.user_wallets',
      'public.individual_test_tasks',
      'public.individual_proofs',
      'public.individual_proof_attempts',
      'public.star_transactions',
      'public.star_transfers',
      'public.user_violations',
      'public.notifications',
      'public.admin_audit_logs',
    ];
    for (const tbl of requiredRlsTables) {
      expect(sql032).toContain(`ALTER TABLE ${tbl} ENABLE ROW LEVEL SECURITY;`);
      expect(sql032).toContain(`REVOKE ALL ON TABLE ${tbl} FROM PUBLIC`);
    }

    expect(sql032).toContain('CREATE TRIGGER trg_users_prevent_privilege_escalation');
    expect(sql032).toContain('CREATE TRIGGER trg_cards_protect_star_fields');

    const rawSec4 = sql032.slice(sql032.indexOf('-- SECTION 4: Column Protection Triggers'));
    const sec4 = rawSec4.replace(/^\s*--.*$/gm, '');
    expect(sec4).not.toContain('is_group_only');
    expect(sec4).not.toContain('group_members');
    const storagePoliciesSection = rawSec4
      .slice(rawSec4.indexOf('-- 11) storage.objects'))
      .replace(/^\s*--.*$/gm, '');
    expect(storagePoliciesSection).not.toContain('individual_proof_attempts');
    expect(storagePoliciesSection).toContain("('proofs', 'proofs', false");
  });

  it('14. Guarantees strict session, identity, Realtime, and signed/AppImage cache isolation on user switch and logout', async () => {
    const ctx = readProjectFile('src/context/AppContext.tsx');
    expect(ctx).toContain('const isDifferentAuthUser = Boolean(');
    expect(ctx).toContain('clearResolvedSessionIdentity();');
    expect(ctx).toContain('clearSignedUrlCache();');
    expect(ctx).toContain('clearAppImageCaches();');

    clearSignedUrlCache();
    clearAppImageCaches();
    let activeUid = 'user_A';
    const deps = {
      isConfigured: true,
      getCurrentUid: () => activeUid,
      createSignedUrl: async (bucket: 'public-assets' | 'proofs', filePath: string) => ({
        data: { signedUrl: `https://xyz.supabase.co/storage/v1/object/sign/${bucket}/${filePath}?token=T_${activeUid}` },
        error: null,
      }),
    };
    const rA = await resolveStorageImageUrlDetailed('user_A/task_1/p.webp', 'proofs', undefined, deps);
    activeUid = 'user_B';
    const rB = await resolveStorageImageUrlDetailed('user_A/task_1/p.webp', 'proofs', undefined, deps);
    expect(rA.url).toContain('T_user_A');
    expect(rB.url).toContain('T_user_B');
    clearSignedUrlCache();
    clearAppImageCaches();
  });

  it('15. Confirms zero legacy group UI quotas in active frontend & Edge Functions', () => {
    const adminModal = readProjectFile('src/components/modals/AdminDashboardModal.tsx');
    const svc = readProjectFile('src/services/supabaseDataService.ts');
    const adminEdgeFn = readProjectFile('supabase/functions/admin-sync-action/index.ts');
    const linkEdgeFnPath = path.resolve(ROOT, 'supabase/functions/link-identity/index.ts');

    expect(adminModal).toContain('{card.joinedTestersCount} مختبر ({card.completedTestersCount} مكتمل)');
    expect(adminModal).not.toContain('requiredTestersCount');
    expect(svc).not.toContain('row.required_testers_count ?? 14');
    expect(adminEdgeFn).not.toContain('group_members');
    expect(adminEdgeFn).not.toContain('test_groups');
    expect(fs.existsSync(linkEdgeFnPath)).toBe(false);
  });

  it('16. Confirms Migration 032 avoids reckless DROP CASCADE, preserves RLS helpers, protects abd362103@gmail.com, and is not replayed by the Edge Function workflow', () => {
    const sql032 = readProjectFile(
      'supabase/migrations/20261208000032_testhub_identity_storage_rls_and_star_sweep.sql'
    );
    const workflow = readProjectFile('.github/workflows/deploy-admin-supabase.yml');

    const executableSql = sql032.replace(/^\s*--.*$/gm, '');
    expect(executableSql).not.toMatch(/\bCASCADE\b/i);
    expect(sql032).not.toContain('DROP FUNCTION IF EXISTS public.firebase_uid');
    expect(sql032).not.toContain('DROP FUNCTION IF EXISTS public.is_app_admin');
    expect(sql032).not.toContain('DROP FUNCTION IF EXISTS public.is_user_active_account');
    expect(sql032).not.toContain('DROP FUNCTION IF EXISTS public.has_staff_permission');
    expect(sql032).not.toContain('DROP FUNCTION IF EXISTS public.is_user_unfrozen_and_active');
    expect(sql032).toContain("WHERE lower(trim(email)) = 'abd362103@gmail.com'");
    expect(sql032).toContain("NOTIFY pgrst, 'reload schema';");

    expect(workflow).toContain('No Database Migrations');
    expect(workflow).not.toContain('20261208000032_testhub_identity_storage_rls_and_star_sweep.sql');
    expect(workflow).not.toContain('psql -f');
  });

  it('17. Verifies incremental card-first proof payments, fixed rewards, and rollback on insufficient funds', () => {
    const signupAndCardMigration = readProjectFile(
      'supabase/migrations/20261210190000_card_scoped_star_economy.sql'
    );
    const fixedValuesMigration = readProjectFile(
      'supabase/migrations/20261210193000_lock_star_reward_values.sql'
    );
    const incrementalMigration = readProjectFile(
      'supabase/migrations/20261210195000_incremental_proof_star_payments.sql'
    );
    const cleanupMigration = readProjectFile(
      'supabase/migrations/20261210201500_preserve_star_audit_and_normalize_rewards.sql'
    );

    expect(signupAndCardMigration).toContain("VALUES(NEW.id,'signup_bonus',5,0");
    expect(signupAndCardMigration).toContain("v_bonus integer := 5");
    expect(signupAndCardMigration).toContain("'card_publish_fund_'||v_card.id");

    expect(fixedValuesMigration).toContain('publish_reward_stars = 5');
    expect(fixedValuesMigration).toContain('download_proof_reward_stars = 1');
    expect(fixedValuesMigration).toContain('daily_proof_reward_stars = 1');

    expect(incrementalMigration).toContain('v_required_escrow := 1');
    expect(incrementalMigration).toContain('v_card_extra:=LEAST');
    expect(incrementalMigration).toContain('v_wallet_extra:=LEAST');
    expect(incrementalMigration).toContain('Insufficient owner stars to pay this proof');
    expect(incrementalMigration).toContain("'card_proof_reward_'||v_proof.id::text");
    expect(incrementalMigration).toContain("'proof_escrow_out_' || v_proof.id::text");

    const reviewStart = incrementalMigration.indexOf(
      'CREATE OR REPLACE FUNCTION public.review_individual_proof_atomic'
    );
    const reviewEnd = incrementalMigration.indexOf(
      'CREATE OR REPLACE FUNCTION public.refresh_owner_cards_balance_status',
      reviewStart
    );
    const review = incrementalMigration.slice(reviewStart, reviewEnd);
    expect(review.indexOf('RAISE EXCEPTION \'Insufficient owner stars')).toBeGreaterThan(0);
    expect(review).toContain("WHERE id = v_proof.id");
    expect(review).toContain('ON CONFLICT (idempotency_key) DO NOTHING');

    expect(cleanupMigration).not.toContain('DELETE FROM public.star_transactions WHERE card_id = v_card.id');
    expect(cleanupMigration).not.toContain('DELETE FROM public.star_transfers WHERE card_id = v_card.id');
  });
  
  it('18. Pays two stars for the accepted installation proof and enforces a strict 24-hour daily interval', () => {
    const migration = readProjectFile(
      'supabase/migrations/20261210210000_two_star_install_and_24h_daily_proof.sql'
    );
    expect(migration).toContain('v_dl_reward := 2');
    expect(migration).toContain('v_required_escrow := 2');
    expect(migration).toContain('ELSE 2 END');
    expect(migration).toContain("max(submitted_at) INTO v_last_accepted_at");
    expect(migration).toContain("interval ''24 hours''");
    expect(migration).toContain("status = ''pending''");
    expect(migration).toContain('v_task.days_completed + 1');
    expect(migration).toContain('download_proof_reward_stars = 2');
    expect(migration).toContain('commitment_bonus_stars = 5');
  });


  it('19. Keeps commitment rewards and missed-day settlement consistent with the 24-hour schedule', () => {
    const settlementMigration = readProjectFile(
      'supabase/migrations/20261210213000_align_missed_day_settlement_with_24h_cadence.sql'
    );
    const auditMigration = readProjectFile(
      'supabase/migrations/20261210211500_describe_two_part_install_reward.sql'
    );
    const modal = readProjectFile('src/components/modals/AppTestingWorkspaceModal.tsx');

    expect(settlementMigration).toContain("testing_started_at + interval ''24 hours''");
    expect(auditMigration).toContain('نجمة للتنزيل ونجمة للاختبار');
    expect(auditMigration).toContain('التثبيت والاختبار الأول (نجمتان)');
    expect(modal).toContain('canSubmitDailyProof');
    expect(modal).toContain('مرور 24 ساعة كاملة');
    expect(modal).toContain('نجمتين معاً');
  });

});
