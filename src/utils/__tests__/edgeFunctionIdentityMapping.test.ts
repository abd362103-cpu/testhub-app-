import fs from 'node:fs';
import path from 'node:path';
import { describe, it, expect } from 'vitest';

const ROOT = process.cwd();

function readProjectFile(relPath: string): string {
  return fs.readFileSync(path.resolve(ROOT, relPath), 'utf8');
}

describe('Native Supabase Edge Function & Storage/Client Security Invariants', () => {
  it('uses native Supabase Auth for admin caller verification and has no legacy identity-linking endpoint', () => {
    const edgeFn = readProjectFile('supabase/functions/admin-sync-action/index.ts');
    const deployWorkflow = readProjectFile('.github/workflows/deploy-admin-supabase.yml');

    expect(edgeFn).toContain('supabaseAdmin.auth.getUser(accessToken)');
    expect(edgeFn).not.toContain('firebase-admin');
    expect(edgeFn).not.toContain('user_identity_mappings');
    expect(edgeFn).not.toContain('firebase_uid');
    expect(edgeFn).toContain('authUser.is_anonymous');
    expect(edgeFn).toContain('Boolean(authUser?.email_confirmed_at)');
    expect(edgeFn).toContain('.eq("id", rawUid)');
    expect(edgeFn).not.toContain('"Access-Control-Allow-Origin": "*"');
    expect(edgeFn).toContain('ALLOWED_ORIGINS');

    expect(fs.existsSync(path.resolve(ROOT, 'supabase/functions/link-identity/index.ts'))).toBe(false);
    expect(deployWorkflow).toContain('supabase functions deploy admin-sync-action');
    expect(deployWorkflow).not.toContain('--no-verify-jwt');
    expect(deployWorkflow).not.toMatch(/psql .*supabase\/migrations/i);
  });

  it('prevents unauthenticated public project ZIP archive exposure and client-side Firestore/secret leaks', () => {
    expect(fs.existsSync(path.resolve(ROOT, 'public/testhub-project-archive.zip'))).toBe(false);

    const viteConfig = readProjectFile('vite.config.ts');
    expect(viteConfig).not.toContain('projectArchivePlugin');
    expect(viteConfig).not.toContain('testhub-project-archive.zip');

    const adminModal = readProjectFile('src/components/modals/AdminDashboardModal.tsx');
    expect(adminModal).not.toContain('testhub-project-archive.zip');
    expect(adminModal).not.toContain('handleDownloadProjectArchive');

    expect(fs.existsSync(path.resolve(ROOT, 'src/services/firebase.ts'))).toBe(false);
    expect(fs.existsSync(path.resolve(ROOT, 'src/services/firebaseDataService.ts'))).toBe(false);

    const supabaseClient = readProjectFile('src/services/supabase.ts');
    expect(supabaseClient).not.toContain('SERVICE_ROLE');
  });

  it('keeps user storage paths and realtime identity bound to the exact native Supabase UID', () => {
    const imageService = readProjectFile('src/services/imageService.ts');
    expect(imageService).toContain('getEffectiveSessionUserId');
    expect(imageService).toContain('isCurrentEffectiveUserId');

    const supabaseClient = readProjectFile('src/services/supabase.ts');
    expect(supabaseClient).toContain('cleanAuth !== cleanDb');

    const appContext = readProjectFile('src/context/AppContext.tsx');
    expect(appContext).toContain('syncedAuthUidRef');
    expect(appContext).toContain('getEffectiveSessionUserId');
    expect(appContext).not.toContain('identity_recovery');
  });
});
