import fs from 'node:fs';
import path from 'node:path';
import { describe, it, expect } from 'vitest';

const ROOT = process.cwd();

function readProjectFile(relPath: string): string {
  return fs.readFileSync(path.resolve(ROOT, relPath), 'utf8');
}

describe('Edge Function link-identity & Storage/Client Security Invariants', () => {
  it('enforces native Supabase Auth JWT verification without Firebase Admin or unauthenticated fallback and restricts CORS', () => {
    const edgeFn = readProjectFile('supabase/functions/link-identity/index.ts');

    // Must verify Supabase Auth session server-side via service_role client
    expect(edgeFn).toContain('supabaseAdmin.auth.getUser(accessToken)');
    expect(edgeFn).not.toContain('firebase-admin');
    expect(edgeFn).not.toContain('admin.auth().verifyIdToken');

    // Must NOT permit wildcard CORS
    expect(edgeFn).not.toContain('"Access-Control-Allow-Origin": "*"');
    expect(edgeFn).toContain('ALLOWED_ORIGINS');

    // Must reject anonymous / unverified callers and validate recovery_key bounds
    expect(edgeFn).toContain('authUser.is_anonymous');
    expect(edgeFn).toContain('authUser.app_metadata?.provider === "anonymous"');
    expect(edgeFn).toContain('Boolean(authUser.email_confirmed_at)');
    expect(edgeFn).toContain('recoveryKey.length < 16');

    // Must NEVER trust client-supplied UID or target_user_id or fall back to email-only linking
    expect(edgeFn).toContain('supabaseAdmin.rpc("secure_link_admin_identity"');
    expect(edgeFn).toContain('p_firebase_uid: newAuthUid');
    expect(edgeFn).not.toMatch(/body\.target_user_id|target_user_id\s*:/);
    expect(edgeFn).not.toContain('admin_link_identity');
    expect(edgeFn).not.toContain('abd362103@gmail.com');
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

  it('harmonizes upload path resolution and realtime auth UID handling for mapped accounts', () => {
    const imageService = readProjectFile('src/services/imageService.ts');
    expect(imageService).toContain('getEffectiveSessionUserId');
    expect(imageService).toContain('isCurrentEffectiveUserId');

    const appContext = readProjectFile('src/context/AppContext.tsx');
    expect(appContext).toContain('syncedAuthUidRef');
    expect(appContext).toContain('getEffectiveSessionUserId');
  });
});
