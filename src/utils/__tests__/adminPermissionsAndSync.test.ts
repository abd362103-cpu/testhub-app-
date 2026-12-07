import fs from 'node:fs';
import path from 'node:path';
import { describe, it, expect } from 'vitest';

const ROOT = process.cwd();

function readProjectFile(relPath: string): string {
  return fs.readFileSync(path.resolve(ROOT, relPath), 'utf8');
}

describe('Admin Permissions, Cross-Service Sync & Audit Hardening', () => {
  it('Migration 028 defines atomic admin user deletion, cascade proof storage manifest, moderation/card audit RPCs, and storage admin policies', () => {
    const sql = readProjectFile(
      'supabase/migrations/20261207000028_testhub_admin_full_sync_and_audit.sql'
    );

    // 1. Updated delete_card_with_cascade_atomic returning proof_storage_paths & internal/service call support
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic(p_card_id text)');
    expect(sql).toContain('FROM public.individual_proof_attempts ipa');
    expect(sql).toContain("'proof_storage_paths', to_jsonb(v_proof_paths)");
    expect(sql).toContain("testhub.internal_call");
    expect(sql).toContain('GRANT EXECUTE ON FUNCTION public.delete_card_with_cascade_atomic(text) TO authenticated, service_role;');

    // 2. Atomic user deletion RPC invoking delete_card_with_cascade_atomic
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_delete_user_atomic(');
    expect(sql).toContain('PERFORM public.delete_card_with_cascade_atomic(v_card.id);');
    expect(sql).toContain("lower(trim(COALESCE(v_target.email, ''))) = 'abd362103@gmail.com'");
    expect(sql).toContain("'firebase_uids'");
    expect(sql).toContain("'public_asset_urls'");
    expect(sql).toContain("'proof_storage_paths'");
    expect(sql).toContain("INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)");
    expect(sql).toContain("'admin_delete_user'");

    // 3. Atomic user moderation & card status RPCs with audit logging
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_update_user_moderation_atomic(');
    expect(sql).toContain('CREATE OR REPLACE FUNCTION public.admin_update_card_status_atomic(');
    expect(sql).toContain("'admin_update_user_moderation'");
    expect(sql).toContain("'admin_update_card_status'");

    // 4. Storage policies for public-assets and proofs allow admin read/delete
    expect(sql).toContain('CREATE POLICY testhub_storage_admin_select_all ON storage.objects');
    expect(sql).toContain('CREATE POLICY testhub_storage_public_read ON storage.objects');
    expect(sql).toContain('CREATE POLICY testhub_storage_owner_delete ON storage.objects');
    expect(sql).toContain('CREATE POLICY testhub_proofs_private_select ON storage.objects');
    expect(sql).toContain('CREATE POLICY testhub_proofs_private_delete ON storage.objects');
    expect(sql).toContain('public.is_app_admin()');
    expect(sql).toContain("NOTIFY pgrst, 'reload schema';");
  });

  it('Edge Function admin-sync-action enforces Firebase RS256 verification, strict CORS, admin/staff checks, and Firebase Auth + Storage sync', () => {
    const fn = readProjectFile('supabase/functions/admin-sync-action/index.ts');

    // Cryptographic Firebase ID token verification & strict project/issuer validation
    expect(fn).toContain('admin.auth().verifyIdToken(idToken, true)');
    expect(fn).toContain('https://securetoken.google.com/${expectedProjectId}');
    expect(fn).toContain('Boolean(decodedToken.email_verified)');
    expect(fn).toContain('decodedToken.firebase?.sign_in_provider === "anonymous"');

    // Strict origin CORS (no wildcard)
    expect(fn).toContain('ALLOWED_ORIGINS');
    expect(fn).not.toContain('"Access-Control-Allow-Origin": "*"');
    expect(fn).not.toContain("'Access-Control-Allow-Origin': '*'");

    // Admin / Staff checks via DB
    expect(fn).toContain('canModerateUsers');
    expect(fn).toContain('canManageCards');
    expect(fn).toContain('callerUser.is_banned || !callerUser.is_email_verified');

    // Synchronized actions across Firebase Auth & Storage
    expect(fn).toContain('action === "delete_user"');
    expect(fn).toContain('admin.auth().deleteUser(uid)');
    expect(fn).toContain('admin.auth().getUserByEmail(targetEmail)');
    expect(fn).toContain('action === "update_user_moderation"');
    expect(fn).toContain('admin.auth().updateUser(uid, { disabled: nextIsBanned })');
    expect(fn).toContain('admin.auth().revokeRefreshTokens(uid)');
    expect(fn).toContain('action === "delete_card"');
    expect(fn).toContain('"delete_card_with_cascade_atomic"');
    expect(fn).toContain('removeStorageManifest("public-assets"');
    expect(fn).toContain('removeStorageManifest("proofs"');
  });

  it('supabaseDataService routes admin mutations through invokeAdminSyncAction / atomic RPCs and exposes identity & storage audit methods', () => {
    const svc = readProjectFile('src/services/supabaseDataService.ts');

    expect(svc).toContain('invokeAdminSyncAction(');
    expect(svc).toContain("supabase.functions.invoke('admin-sync-action'");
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
});
