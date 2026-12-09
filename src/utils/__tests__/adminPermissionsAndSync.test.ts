import fs from 'node:fs';
import path from 'node:path';
import { describe, it, expect } from 'vitest';
import { formatSupabaseError } from '../../services/supabase';

const ROOT = process.cwd();

function readProjectFile(relPath: string): string {
  return fs.readFileSync(path.resolve(ROOT, relPath), 'utf8');
}

describe('Admin Permissions, Cross-Service Sync & Audit Hardening', () => {
  it('Migration 028 defines atomic admin user deletion, cascade proof storage manifest, moderation/card audit RPCs, and storage admin policies', () => {
    const sql = readProjectFile(
      'supabase/migrations/20261207000028_testhub_admin_full_sync_and_audit.sql'
    );

    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic(p_card_id text)');
    expect(sql).toContain("'proof_storage_paths', to_jsonb(v_proof_paths)");
    expect(sql).toContain('testhub.internal_call');
    expect(sql).toContain('GRANT EXECUTE ON FUNCTION public.delete_card_with_cascade_atomic(text) TO authenticated, service_role;');

    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_delete_user_atomic(');
    expect(sql).toContain("lower(trim(COALESCE(v_target.email, ''))) = 'abd362103@gmail.com'");
    expect(sql).toContain("'firebase_uids'");
    expect(sql).toContain("'public_asset_urls'");
    expect(sql).toContain("'proof_storage_paths'");

    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_update_user_moderation_atomic(');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_update_card_status_atomic(');
    expect(sql).toContain('CREATE POLICY testhub_storage_admin_select_all ON storage.objects');
    expect(sql).toContain('CREATE POLICY testhub_proofs_private_select ON storage.objects');
    expect(sql).toContain('CREATE POLICY testhub_proofs_private_delete ON storage.objects');
    expect(sql).toContain("NOTIFY pgrst, 'reload schema';");
  });

  it('Migration 029 enforces canonical 1-arg delete RPCs, EXECUTE grants for authenticated & service_role, and admin storage SELECT/DELETE policies without missing-table references', () => {
    const sql = readProjectFile(
      'supabase/migrations/20261207000029_testhub_admin_delete_rls_storage_fix.sql'
    );

    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic(p_card_id text)');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_delete_user_atomic(p_target_user_id text)');
    expect(sql).toContain('GRANT EXECUTE ON FUNCTION public.admin_delete_user_atomic(text) TO authenticated, service_role;');
    expect(sql).toContain('GRANT EXECUTE ON FUNCTION public.delete_card_with_cascade_atomic(text) TO authenticated, service_role;');

    expect(sql).toContain("to_regclass('public.individual_proof_attempts') IS NOT NULL");
    expect(sql).toContain("to_regclass('public.group_members') IS NOT NULL");
    expect(sql).toContain('DELETE FROM public.group_members WHERE app_id = $1');
    expect(sql).toContain('DELETE FROM public.group_apps WHERE app_id = $1');
    expect(sql).toContain('DELETE FROM public.group_app_tasks WHERE app_id = $1');
    expect(sql).toContain('DELETE FROM public.group_daily_proofs WHERE app_id = $1');
    expect(sql).toContain('DELETE FROM public.group_private_messages WHERE app_id = $1');
    expect(sql).toContain('DELETE FROM public.exchange_requests WHERE card_id = $1 OR tester_card_id = $1');
    expect(sql).toContain("WHEN status = 'active' AND $1 < 15 THEN 'completed'");
    expect(sql).toContain('CREATE POLICY testhub_storage_admin_select_all ON storage.objects');
    expect(sql).toContain('CREATE POLICY testhub_storage_admin_delete_all ON storage.objects');
    expect(sql).toContain('CREATE POLICY testhub_proofs_private_select ON storage.objects');
    expect(sql).toContain('CREATE POLICY testhub_proofs_private_delete ON storage.objects');
    expect(sql).toContain('public.is_app_admin()');
    expect(sql).toContain("NOTIFY pgrst, 'reload schema';");

    const policySection = sql.slice(sql.indexOf('DROP POLICY IF EXISTS testhub_storage_admin_select_all'));
    expect(policySection).not.toContain('individual_proof_attempts');
  });

  it('Migration 030 provisions standalone individual star schema, all 15 RPCs (preserving 026/027 hardenings), grants, and is wired into deploy-admin-supabase.yml', () => {
    const sql = readProjectFile(
      'supabase/migrations/20261208000030_testhub_star_dashboard_and_rpcs_sync.sql'
    );
    const workflow = readProjectFile('.github/workflows/deploy-admin-supabase.yml');

    const expectedTables = [
      'star_system_settings',
      'user_wallets',
      'individual_test_tasks',
      'individual_proofs',
      'individual_proof_attempts',
      'star_transactions',
      'star_transfers',
      'user_violations',
      'admin_audit_logs',
    ];
    for (const tbl of expectedTables) {
      expect(sql).toContain(`CREATE TABLE IF NOT EXISTS public.${tbl}`);
    }
    expect(sql).toContain('ALTER TABLE public.admin_audit_logs');
    expect(sql).toContain('ADD COLUMN IF NOT EXISTS target_user_id text');
    expect(sql.indexOf('ALTER TABLE public.admin_audit_logs')).toBeLessThan(
      sql.indexOf('idx_admin_audit_logs_target_user')
    );

    const expectedRpcs = [
      'get_star_system_settings',
      'admin_update_star_system_settings',
      'settle_missed_testing_days_and_grace_atomic',
      'admin_get_star_dashboard_state',
      'admin_unfreeze_user_atomic',
      'admin_restore_card_atomic',
      'admin_adjust_user_stars_atomic',
      'review_individual_proof_atomic',
      'get_my_individual_testing_state',
      'start_individual_test_task_atomic',
      'record_individual_task_step_atomic',
      'submit_individual_proof_atomic',
      'publish_individual_card_atomic',
      'admin_get_all_cards',
      'admin_update_user_governance',
    ];
    for (const rpc of expectedRpcs) {
      expect(sql).toContain(`DROP FUNCTION IF EXISTS public.${rpc}(`);
      expect(sql).toContain(`CREATE OR REPLACE FUNCTION public.${rpc}(`);
      expect(sql).toContain(`GRANT EXECUTE ON FUNCTION public.${rpc}(`);
    }

    // Preserves p_permission param name on RLS-referenced has_staff_permission without DROP FUNCTION
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.has_staff_permission(p_permission text)');
    expect(sql).toContain('u.staff_permissions ->> p_permission');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.has_staff_permission');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.is_app_admin');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.is_user_active_account');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.is_user_unfrozen_and_active');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.firebase_uid');

    // Dynamic DO $$ block safely drops non-RLS functions before recreation while sparing RLS helpers
    expect(sql).toContain("SELECT p.oid::regprocedure::text");
    expect(sql).toContain("EXECUTE format('DROP FUNCTION IF EXISTS %s', v_sig);");
    const doDropStart = sql.indexOf("v_rpcs text[] := ARRAY[");
    const doDropEnd = sql.indexOf("END $$;", doDropStart);
    expect(doDropStart).toBeGreaterThan(-1);
    const doDropBlock = sql.slice(doDropStart, doDropEnd);
    expect(doDropBlock).toContain("'ensure_user_wallet'");
    expect(doDropBlock).toContain("'refresh_owner_cards_balance_status'");
    expect(doDropBlock).toContain("'evaluate_user_commitment_badges'");
    expect(doDropBlock).not.toContain("'firebase_uid'");
    expect(doDropBlock).not.toContain("'is_app_admin'");
    expect(doDropBlock).not.toContain("'is_user_active_account'");
    expect(doDropBlock).not.toContain("'has_staff_permission'");
    expect(doDropBlock).not.toContain("'is_user_unfrozen_and_active'");

    // Preserves 026 URL regex & 027 firebase_uid bridge
    expect(sql).toContain('^https://groups\\.google\\.com([/?#].*)?$');
    expect(sql).toContain('IDENTITY_EMAIL_CONFLICT');
    expect(sql).not.toContain('CREATE OR REPLACE FUNCTION public.firebase_uid()');
    expect(sql).not.toContain('DROP POLICY IF EXISTS testhub_proofs_private_select');
    expect(sql).toContain("NOTIFY pgrst, 'reload schema';");

    expect(workflow).toContain(
      'supabase/migrations/20261208000030_testhub_star_dashboard_and_rpcs_sync.sql'
    );
    expect(workflow).toContain(
      'psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -f supabase/migrations/20261208000030_testhub_star_dashboard_and_rpcs_sync.sql'
    );
  });

  it('Edge Function admin-sync-action enforces native Supabase Auth verification, safe Origin CORS, strict caller resolution without email fallback, recursive Storage cleanup, and Auth Admin sync', () => {
    const fn = readProjectFile('supabase/functions/admin-sync-action/index.ts');

    expect(fn).toContain('supabaseAdmin.auth.getUser(accessToken)');
    expect(fn).not.toContain('firebase-admin');
    expect(fn).not.toContain('createRemoteJWKSet');
    expect(fn).not.toContain('FIREBASE_SERVICE_ACCOUNT');
    expect(fn).toContain('Boolean(authUser.is_anonymous) || authUser.app_metadata?.provider === "anonymous"');

    // Permissive app CORS without wildcard "*"
    expect(fn).toContain('ALLOWED_ORIGINS');
    expect(fn).toContain('isTrustedAppOrigin(origin)');
    expect(fn).toContain('allowedOrigins.length === 0');
    expect(fn).not.toContain('"Access-Control-Allow-Origin": "*"');
    expect(fn).not.toContain("'Access-Control-Allow-Origin': '*'");

    // Strict resolveCallerUser & explicit diagnostic codes (no email-only lookup fallback)
    expect(fn).toContain('async function resolveCallerUser(');
    expect(fn).toContain('.from("user_identity_mappings")');
    expect(fn).toContain('CALLER_EMAIL_MISMATCH');
    expect(fn).toContain('CALLER_NOT_FOUND');
    expect(fn).toContain('CALLER_NOT_ADMIN');
    expect(fn).toContain('CALLER_BANNED');
    expect(fn).toContain('CALLER_UNVERIFIED');

    // Recursive storage folder cleanup & Supabase Auth user deletion (protecting primary admin)
    expect(fn).toContain('action === "delete_user"');
    expect(fn).toContain('listStorageFilesRecursively(');
    expect(fn).toMatch(/removeStorageFoldersForUids\(\s*"public-assets"/);
    expect(fn).toMatch(/removeStorageFoldersForUids\(\s*"proofs"/);
    expect(fn).toContain('targetEmail !== "abd362103@gmail.com"');
    expect(fn).toContain('supabaseAdmin.auth.admin.deleteUser(uid)');

    // Moderation & card delete
    expect(fn).toContain('action === "update_user_moderation"');
    expect(fn).toContain('supabaseAdmin.auth.admin.updateUserById(uid');
    expect(fn).toContain('ban_duration: nextIsBanned ? "876000h" : "none"');
    expect(fn).toContain('action === "delete_card"');
    expect(fn).toContain('"delete_card_with_cascade_atomic"');
  });

  it('supabaseDataService invokes admin-sync-action via direct fetch with refreshed Supabase Auth token, apikey, real error propagation, and safe atomic RPC fallback on 404/network/missing secret', () => {
    const svc = readProjectFile('src/services/supabaseDataService.ts');

    expect(svc).toContain('invokeAdminSyncAction(');
    expect(svc).toContain('/functions/v1/admin-sync-action');
    expect(svc).toContain('await getSupabaseAccessToken(true)');
    expect(svc).toContain('headers.apikey = supabaseAnonKey');
    expect(svc).toContain('if (res.status === 404)');
    expect(svc).toContain('allowUnconfiguredFallback');
    expect(svc).toContain('SUPABASE_SERVICE_ROLE_KEY');
    expect(svc).toContain('throw new Error(serverMessage)');

    expect(svc).toContain("action: 'delete_user'");
    expect(svc).toContain("action: 'update_user_moderation'");
    expect(svc).toContain("action: 'delete_card'");
    expect(svc).toContain("supabase.rpc('admin_delete_user_atomic'");
    expect(svc).toContain("'admin_update_user_moderation_atomic'");
    expect(svc).toContain("'admin_update_card_status_atomic'");
    expect(svc).toContain('proof_storage_paths');
    expect(svc).toContain("deleteImageFromStorage(p, 'proofs')");
    expect(svc).toContain("supabase.rpc('admin_audit_identity_and_storage_summary')");
    expect(svc).toContain("supabase.rpc('admin_inspect_identity_conflicts')");
  });

  it('formatSupabaseError preserves explicit admin-sync-action error codes instead of masking them as RLS errors', () => {
    expect(
      formatSupabaseError(
        { status: 403, message: 'CALLER_NOT_ADMIN: حذف المستخدمين متاح للأدمن الرئيسي فقط.' },
        'fallback'
      )
    ).toContain('CALLER_NOT_ADMIN');

    expect(
      formatSupabaseError(
        { status: 403, message: 'CALLER_NOT_FOUND: لم يتم العثور على الحساب.' },
        'fallback'
      )
    ).toContain('CALLER_NOT_FOUND');

    expect(
      formatSupabaseError(
        { status: 403, message: 'Origin not allowed' },
        'fallback'
      )
    ).toBe('Origin not allowed');
  });

  it('AdminDashboardModal requires two-step confirmation for permanent card deletion and admin promotion/demotion', () => {
    const modal = readProjectFile('src/components/modals/AdminDashboardModal.tsx');

    expect(modal).toContain('confirmDeleteUserId');
    expect(modal).toContain('confirmDeleteCardId');
    expect(modal).toContain('confirmAdminToggleUserId');
    expect(modal).toContain('تأكيد الحذف النهائي');
    expect(modal).toContain('تأكيد الترقية لأدمن');
    expect(modal).toContain('تأكيد إزالة الأدمن');
  });

  it('AdminStarsManagementTab renders activeTasks, transactions, auditLogs, and identity/storage integrity audit diagnostics inside deleted_and_logs', () => {
    const tab = readProjectFile('src/components/modals/admin/AdminStarsManagementTab.tsx');

    expect(tab).toContain("subTab === 'deleted_and_logs'");
    expect(tab).toContain('dashboard?.activeTasks');
    expect(tab).toContain('dashboard?.auditLogs');
    expect(tab).toContain('dashboard?.transactions');
    expect(tab).toContain('adminAuditIdentityAndStorageSummary');
    expect(tab).toContain('adminInspectIdentityConflicts');
    expect(tab).toContain('فحص تكامل الهويات والتخزين السحابي');
    expect(tab).toContain('has_idx_users_email_unique');
    expect(tab).toContain('backup_schema_ready');
  });

  it('AppContext exposes identity & storage audit functions and refreshes individual testing state after user deletion', () => {
    const ctx = readProjectFile('src/context/AppContext.tsx');

    expect(ctx).toContain('IdentityAuditSummary');
    expect(ctx).toContain('IdentityConflictInspection');
    expect(ctx).toContain('adminAuditIdentityAndStorageSummary');
    expect(ctx).toContain('adminInspectIdentityConflicts');
    expect(ctx).toContain('void refreshIndividualTestingState();');
  });

  it('formatSupabaseError appends real sanitized error message for 42501 / 403 / RLS / permission denied errors', () => {
    const rlsMsg = formatSupabaseError(
      { code: '42501', message: 'permission denied for function start_individual_test_task_atomic' },
      'fallback'
    );
    expect(rlsMsg).toBe(
      'تم رفض العملية وفق سياسات الأمان (RLS / Storage Policy): permission denied for function start_individual_test_task_atomic'
    );

    const noDetails = formatSupabaseError({ code: '42501', message: '' }, 'fallback');
    expect(noDetails).toBe('تم رفض العملية وفق سياسات الأمان (RLS / Storage Policy).');
  });

  it('Migration 031 purges legacy group tables/functions, secures all 14 Star/Admin RPCs, removes is_group_only from cards RLS, and updates deploy-admin-supabase.yml', () => {
    const sql = readProjectFile(
      'supabase/migrations/20261208000031_testhub_pure_star_security_and_cleanup.sql'
    );
    const workflow = readProjectFile('.github/workflows/deploy-admin-supabase.yml');

    // Legacy group & exchange cleanup
    expect(sql).toContain('DROP TRIGGER IF EXISTS trg_cards_enforce_fixed_15 ON public.cards;');
    expect(sql).toContain('DROP TRIGGER IF EXISTS trg_cards_guard_group_lifecycle ON public.cards;');
    expect(sql).toContain('DROP TABLE IF EXISTS');
    expect(sql).toContain('public.group_members');
    expect(sql).toContain('public.test_groups');
    expect(sql).toContain('public.exchange_requests');

    // Schema & SECURITY DEFINER identity helpers without DROP FUNCTION on RLS-referenced helpers
    expect(sql).toContain('GRANT USAGE ON SCHEMA public TO anon, authenticated;');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.firebase_uid()');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.is_app_admin()');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.is_user_active_account()');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.has_staff_permission(p_permission text)');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.is_user_unfrozen_and_active(');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.ensure_user_wallet(');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.firebase_uid');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.is_app_admin');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.is_user_active_account');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.has_staff_permission');
    expect(sql).not.toContain('DROP FUNCTION IF EXISTS public.is_user_unfrozen_and_active');

    // All 14 Star & Admin RPCs hardened with SECURITY DEFINER + search_path + GRANT EXECUTE TO authenticated
    const requiredRpcs = [
      'start_individual_test_task_atomic(text)',
      'get_my_individual_testing_state()',
      'record_individual_task_step_atomic(uuid, text)',
      'submit_individual_proof_atomic(uuid, text, text, text, text)',
      'review_individual_proof_atomic(uuid, text, text)',
      'settle_missed_testing_days_and_grace_atomic(text)',
      'admin_get_star_dashboard_state()',
      'admin_update_star_system_settings(integer, integer, integer, integer, integer, integer, integer, integer, integer, jsonb)',
      'admin_unfreeze_user_atomic(text, text)',
      'admin_restore_card_atomic(text, text)',
      'admin_adjust_user_stars_atomic(text, integer, text)',
      'publish_individual_card_atomic(text, text, text, text, text, text, text)',
      'delete_card_with_cascade_atomic(text)',
      'admin_delete_user_atomic(text)',
    ];
    for (const sig of requiredRpcs) {
      expect(sql).toContain(`ALTER FUNCTION public.${sig} SECURITY DEFINER SET search_path = public, pg_temp;`);
      expect(sql).toContain(`GRANT EXECUTE ON FUNCTION public.${sig} TO authenticated`);
    }

    // Hydrated links on task start
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.start_individual_test_task_atomic(p_card_id text)');
    expect(sql).toContain("'group_url', v_card.group_url");
    expect(sql).toContain("'web_opt_in_url', v_card.opt_in_url");
    expect(sql).toContain("'download_url', v_card.play_store_url");
    expect(sql).toContain("'card', v_card_json");

    // Clean pure-star RLS policies (no is_group_only, no group_*, no individual_proof_attempts in storage policies)
    const rlsSection = sql.slice(sql.indexOf('-- SECTION 4: Pure Individual Star RLS Policies'));
    expect(rlsSection).toContain('CREATE POLICY cards_select_public_or_owner ON public.cards');
    expect(rlsSection).not.toContain('is_group_only');
    expect(rlsSection).not.toContain('group_');
    expect(rlsSection).not.toContain('individual_proof_attempts');
    expect(rlsSection).toContain('CREATE POLICY user_wallets_select_own_or_admin ON public.user_wallets');
    expect(rlsSection).toContain('CREATE POLICY ind_tasks_select_participant_or_admin ON public.individual_test_tasks');
    expect(rlsSection).toContain('CREATE POLICY ind_proofs_select_participant_or_admin ON public.individual_proofs');
    expect(rlsSection).toContain('CREATE POLICY star_transactions_select_own_or_admin ON public.star_transactions');
    expect(rlsSection).toContain('CREATE POLICY star_transfers_select_participant_or_admin ON public.star_transfers');
    expect(rlsSection).toContain('CREATE POLICY user_violations_select_participant_or_admin ON public.user_violations');
    expect(rlsSection).toContain('CREATE POLICY testhub_proofs_private_select ON storage.objects');
    expect(rlsSection).toContain('CREATE POLICY testhub_proofs_private_insert ON storage.objects');
    expect(rlsSection).toContain('CREATE POLICY testhub_proofs_private_delete ON storage.objects');
    expect(sql).toContain("NOTIFY pgrst, 'reload schema';");

    expect(workflow).toContain(
      'supabase/migrations/20261208000031_testhub_pure_star_security_and_cleanup.sql'
    );
    expect(workflow).toContain(
      'psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -f supabase/migrations/20261208000031_testhub_pure_star_security_and_cleanup.sql'
    );
  });

  it('UI startTestingApp, recordTaskStep, TestCardGrid, and AppTestingWorkspaceModal prevent silent failures and keep testing links hydrated safely', () => {
    const ctx = readProjectFile('src/context/AppContext.tsx');
    const grid = readProjectFile('src/components/cards/TestCardGrid.tsx');
    const modal = readProjectFile('src/components/modals/AppTestingWorkspaceModal.tsx');
    const svc = readProjectFile('src/services/supabaseDataService.ts');

    // Auth prompt + error toast + immediate myTasks hydration in startTestingApp
    expect(ctx).toContain("addToast('تسجيل الدخول مطلوب', msg, 'info');");
    expect(ctx).toContain('res = await supabaseData.startIndividualTestTask(cardId);');
    expect(ctx).toContain("addToast('تعذر بدء الاختبار', msg, 'error');");
    expect(ctx).toContain('groupUrl: res.task.groupUrl || matchingCard?.groupUrl');
    expect(ctx).toContain('webOptInUrl: res.task.webOptInUrl || matchingCard?.webOptInUrl');
    expect(ctx).toContain('downloadUrl: res.task.downloadUrl || matchingCard?.downloadUrl');

    // recordTaskStep preserves hydrated URLs when backend returns raw individual_test_tasks row
    expect(ctx).toContain('groupUrl: updated.groupUrl || t.groupUrl || matchingCard?.groupUrl');
    expect(ctx).toContain('webOptInUrl: updated.webOptInUrl || t.webOptInUrl || matchingCard?.webOptInUrl');
    expect(ctx).toContain('downloadUrl: updated.downloadUrl || t.downloadUrl || matchingCard?.downloadUrl');

    // TestCardGrid handles rejected startTestingApp cleanly
    expect(grid).toContain("addToast('تعذر بدء الاختبار', msg, 'error');");

    // Workspace modal resolves card URL fallbacks and restricts href to http/https
    expect(modal).toContain('function toSafeExternalUrl(');
    expect(modal).toContain("parsed.protocol === 'https:' || parsed.protocol === 'http:'");
    expect(modal).toContain('const resolvedGroupUrl = toSafeExternalUrl(selectedTask?.groupUrl || selectedTaskCard?.groupUrl);');
    expect(modal).toContain('const resolvedWebOptInUrl = toSafeExternalUrl(');
    expect(modal).toContain('const resolvedDownloadUrl = toSafeExternalUrl(');
    expect(modal).not.toContain('window.open');

    // Service maps both opt_in_url and play_store_url aliases
    expect(svc).toContain('webOptInUrl: raw.web_opt_in_url || raw.opt_in_url || undefined');
    expect(svc).toContain('downloadUrl: raw.download_url || raw.play_store_url || undefined');
  });
});
