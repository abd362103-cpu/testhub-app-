import * as admin from 'firebase-admin';
import { beforeUserCreated, beforeUserSignedIn } from 'firebase-functions/v2/identity';
import * as functionsV1 from 'firebase-functions/v1';
import { buildMergedAuthenticatedClaims } from './claims';

if (admin.apps.length === 0) {
  admin.initializeApp();
}

/**
 * Identity Platform Blocking Function:
 * Injects `{ role: 'authenticated' }` BEFORE the first Firebase ID Token is minted
 * for newly created users (Google OAuth or Email/Password).
 * Preserves any existing custom claims and never elevates admin privileges.
 */
export const injectRoleOnUserCreate = beforeUserCreated((event) => {
  const existingClaims = (event.data?.customClaims as Record<string, unknown> | undefined) ?? {};
  const { claims } = buildMergedAuthenticatedClaims(existingClaims);
  return {
    customClaims: claims,
  };
});

/**
 * Identity Platform Blocking Function:
 * Ensures every signing-in user (including pre-existing accounts) receives
 * `{ role: 'authenticated' }` BEFORE their Firebase ID Token is issued.
 * Preserves existing custom claims and avoids unnecessary mutations.
 */
export const injectRoleOnUserSignIn = beforeUserSignedIn((event) => {
  const existingClaims = (event.data?.customClaims as Record<string, unknown> | undefined) ?? {};
  const { claims, changed } = buildMergedAuthenticatedClaims(existingClaims);
  if (!changed) {
    return;
  }
  return {
    customClaims: claims,
  };
});

/**
 * Standard Firebase Auth v1 onCreate trigger (fallback if Identity Platform
 * Blocking Functions are not yet enabled on the project).
 * Merges `{ role: 'authenticated' }` via Firebase Admin SDK immediately after creation.
 */
export const onAuthUserCreatedSetAuthenticatedRole = functionsV1.auth
  .user()
  .onCreate(async (user) => {
    const uid = String(user?.uid || '').trim();
    if (!uid) return;

    const record = await admin.auth().getUser(uid);
    const { claims, changed } = buildMergedAuthenticatedClaims(
      record.customClaims as Record<string, unknown> | undefined
    );

    if (!changed) {
      return;
    }

    await admin.auth().setCustomUserClaims(uid, claims);
  });
