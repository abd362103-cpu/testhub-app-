import fs from 'node:fs';
import path from 'node:path';
import { describe, it, expect } from 'vitest';

const ROOT = process.cwd();

function readProjectFile(relPath: string): string {
  return fs.readFileSync(path.resolve(ROOT, relPath), 'utf8');
}

describe('Edge Function link-identity & Storage/Client Security Invariants', () => {
  it('enforces real Firebase Admin RS256 verification without unauthenticated fallback and restricts CORS', () => {
    const edgeFn = readProjectFile('supabase/functions/link-identity/index.ts');

    // Must verify ID token cryptographically with revocation check
    expect(edgeFn).toContain('admin.auth().verifyIdToken(idToken, true)');
    expect(edgeFn).toContain('admin.credential.cert(parsed)');

    // Must NOT fall back to initializing Firebase Admin without a service account certificate
    expect(edgeFn).not.toMatch(/initializeApp\s*\(\s*\{\s*projectId/i);

    // Must NOT permit wildcard CORS
    expect(edgeFn).not.toContain('"Access-Control-Allow-Origin": "*"');
    expect(edgeFn).toContain('ALLOWED_ORIGINS');

    // Must validate project aud/iss, non-anonymous provider, verified email, and recovery_key bounds
    expect(edgeFn).toContain('decodedToken.aud !== expectedProjectId');
    expect(edgeFn).toContain('decodedToken.iss !== expectedIssuer');
    expect(edgeFn).toContain('decodedToken.firebase?.sign_in_provider');
    expect(edgeFn).toContain('signInProvider === "anonymous"');
    expect(edgeFn).toContain('Boolean(decodedToken.email_verified)');
    expect(edgeFn).toContain('recoveryKey.length < 16');

    // Must NEVER trust client-supplied UID or target_user_id or fall back to email-only linking
    expect(edgeFn).toContain('supabaseAdmin.rpc("secure_link_admin_identity"');
    expect(edgeFn).toContain('p_firebase_uid: newFirebaseUid');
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

    const firebaseClient = readProjectFile('src/services/firebase.ts');
    expect(firebaseClient).not.toContain('firebase/firestore');

    const supabaseClient = readProjectFile('src/services/supabase.ts');
    expect(supabaseClient).not.toContain('SERVICE_ROLE');
  });

  it('harmonizes upload path resolution and realtime auth UID handling for mapped accounts', () => {
    const imageService = readProjectFile('src/services/imageService.ts');
    expect(imageService).toContain('getEffectiveSessionUserId');
    expect(imageService).toContain('isCurrentEffectiveUserId');

    const appContext = readProjectFile('src/context/AppContext.tsx');
    expect(appContext).toContain('syncedFbUidRef');
    expect(appContext).toContain('getEffectiveSessionUserId');
  });
});
