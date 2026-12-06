/// <reference types="node" />
import 'dotenv/config';
import { createSign } from 'node:crypto';
import { createClient, type SupabaseClient } from '@supabase/supabase-js';

interface FirebaseServiceAccount {
  project_id: string;
  client_email: string;
  private_key: string;
}

interface FirebaseAuthAccount {
  localId: string;
  email?: string;
  emailVerified?: boolean;
  displayName?: string;
  providerUserInfo?: Array<{ providerId?: string; email?: string }>;
}

interface DbUser {
  id: string;
  email: string | null;
  name?: string | null;
  is_admin?: boolean | null;
  created_at?: string;
}

interface IdentityMapping {
  firebase_uid: string;
  user_id: string;
  created_by?: string | null;
  created_at?: string;
}

function parseCliArgs(): { isDryRun: boolean } {
  const args = new Set(process.argv.slice(2));
  const envDryRun = process.env.DRY_RUN?.trim().toLowerCase();
  const envMode = process.env.MODE?.trim().toLowerCase();

  if (args.has('--apply') || envMode === 'apply' || envDryRun === 'false') {
    return { isDryRun: false };
  }

  // Default to dry-run for safety unless explicitly requested to apply
  return { isDryRun: true };
}

function base64UrlEncode(input: Buffer | string): string {
  const buf = typeof input === 'string' ? Buffer.from(input, 'utf8') : input;
  return buf.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

function parseFirebaseServiceAccount(): FirebaseServiceAccount {
  const raw = (process.env.FIREBASE_SERVICE_ACCOUNT || '').trim();
  if (!raw) {
    throw new Error('FIREBASE_SERVICE_ACCOUNT is required in environment variables or GitHub Secrets.');
  }

  let parsed: Partial<FirebaseServiceAccount>;
  try {
    parsed = JSON.parse(raw);
  } catch (err) {
    throw new Error(`FIREBASE_SERVICE_ACCOUNT is not valid JSON: ${err instanceof Error ? err.message : String(err)}`);
  }

  if (!parsed.project_id || !parsed.client_email || !parsed.private_key) {
    throw new Error('FIREBASE_SERVICE_ACCOUNT JSON must contain project_id, client_email, and private_key.');
  }

  return {
    project_id: parsed.project_id.trim(),
    client_email: parsed.client_email.trim(),
    private_key: parsed.private_key.replace(/\\n/g, '\n'),
  };
}

async function getGoogleIdentityToolkitAccessToken(sa: FirebaseServiceAccount): Promise<string> {
  const nowSec = Math.floor(Date.now() / 1000);
  const header = base64UrlEncode(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  const claim = base64UrlEncode(
    JSON.stringify({
      iss: sa.client_email,
      sub: sa.client_email,
      aud: 'https://oauth2.googleapis.com/token',
      scope: 'https://www.googleapis.com/auth/identitytoolkit https://www.googleapis.com/auth/firebase',
      iat: nowSec,
      exp: nowSec + 3600,
    })
  );

  const signingInput = `${header}.${claim}`;
  const signer = createSign('RSA-SHA256');
  signer.update(signingInput);
  signer.end();
  const signature = base64UrlEncode(signer.sign(sa.private_key));
  const assertion = `${signingInput}.${signature}`;

  const tokenRes = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion,
    }),
  });

  if (!tokenRes.ok) {
    const errText = await tokenRes.text().catch(() => '');
    throw new Error(`Google OAuth2 token exchange failed (${tokenRes.status}): ${errText}`);
  }

  const tokenJson = (await tokenRes.json()) as { access_token?: string };
  if (!tokenJson.access_token) {
    throw new Error('Google OAuth2 response missing access_token.');
  }

  return tokenJson.access_token;
}

async function listAllFirebaseUsers(
  projectId: string,
  accessToken: string
): Promise<FirebaseAuthAccount[]> {
  const users: FirebaseAuthAccount[] = [];
  let nextPageToken = '';

  while (true) {
    const url = new URL(
      `https://identitytoolkit.googleapis.com/v1/projects/${encodeURIComponent(projectId)}/accounts:batchGet`
    );
    url.searchParams.set('maxResults', '500');
    if (nextPageToken) url.searchParams.set('nextPageToken', nextPageToken);

    const res = await fetch(url.toString(), {
      headers: { Authorization: `Bearer ${accessToken}` },
    });
    if (!res.ok) {
      const txt = await res.text().catch(() => '');
      throw new Error(`Firebase accounts:batchGet failed (${res.status}): ${txt}`);
    }
    const payload = (await res.json()) as {
      users?: FirebaseAuthAccount[];
      nextPageToken?: string;
    };
    if (Array.isArray(payload.users)) {
      users.push(...payload.users);
    }
    if (!payload.nextPageToken) break;
    nextPageToken = payload.nextPageToken;
  }

  return users;
}

async function main() {
  const { isDryRun } = parseCliArgs();

  console.log('================================================================');
  console.log(`[TestHub Identity Sync Bridge] Starting Execution`);
  console.log(`- Mode: ${isDryRun ? 'DRY-RUN (Preview Only, No Database Writes)' : 'APPLY (Live Database Insertion)'}`);
  console.log(`- Time: ${new Date().toISOString()}`);
  console.log('================================================================');

  const supabaseUrl = (process.env.SUPABASE_URL || '').trim();
  const supabaseServiceKey = (process.env.SUPABASE_SERVICE_ROLE_KEY || '').trim();

  if (!supabaseUrl || !supabaseServiceKey) {
    throw new Error('SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY environment variables are required.');
  }

  // 1. Firebase Admin Auth via Google OAuth2
  const serviceAccount = parseFirebaseServiceAccount();
  console.log(`Connecting to Firebase Auth for project: ${serviceAccount.project_id}...`);
  const accessToken = await getGoogleIdentityToolkitAccessToken(serviceAccount);
  const fbUsers = await listAllFirebaseUsers(serviceAccount.project_id, accessToken);
  console.log(`Retrieved ${fbUsers.length} total Firebase Auth users.`);

  // Filter only emailVerified === true users with valid email
  const verifiedFbUsers = fbUsers.filter((u) => {
    return Boolean(u.emailVerified && u.email && u.email.trim() && u.localId);
  });
  console.log(`Filtered ${verifiedFbUsers.length} verified Firebase Auth users (emailVerified: true).`);

  // 2. Connect to Supabase
  const supabase: SupabaseClient = createClient(supabaseUrl, supabaseServiceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // 3. Fetch all public.users
  const { data: dbUsers, error: dbErr } = await supabase
    .from('users')
    .select('id, email, name, is_admin, created_at');

  if (dbErr || !dbUsers) {
    throw new Error(`Failed to fetch public.users from Supabase: ${dbErr?.message}`);
  }
  console.log(`Retrieved ${dbUsers.length} existing users from Supabase public.users.`);

  // Map database users by normalized email
  const dbUsersByEmail = new Map<string, DbUser>();
  for (const u of dbUsers as DbUser[]) {
    if (u.email && typeof u.email === 'string') {
      const norm = u.email.trim().toLowerCase();
      if (norm) {
        dbUsersByEmail.set(norm, u);
      }
    }
  }

  // 4. Fetch existing identity mappings from public.user_identity_mappings
  const { data: existingMappings, error: mapErr } = await supabase
    .from('user_identity_mappings')
    .select('firebase_uid, user_id, created_by, created_at');

  if (mapErr) {
    throw new Error(`Failed to fetch public.user_identity_mappings: ${mapErr.message}`);
  }

  const mappedFbUidToUserId = new Map<string, string>();
  const mappedUserIdToFbUid = new Map<string, string>();

  for (const m of (existingMappings || []) as IdentityMapping[]) {
    if (m.firebase_uid && m.user_id) {
      mappedFbUidToUserId.set(m.firebase_uid, m.user_id);
      mappedUserIdToFbUid.set(m.user_id, m.firebase_uid);
    }
  }
  console.log(`Retrieved ${mappedFbUidToUserId.size} existing mappings from public.user_identity_mappings.`);

  // 5. Match and determine required bridges
  let matchedCount = 0;
  let alreadyAlignedCount = 0;
  let alreadyMappedCount = 0;
  let proposedInsertCount = 0;
  let appliedInsertCount = 0;
  let conflictCount = 0;
  let unmatchedCount = 0;

  const recordsToInsert: Array<{ firebase_uid: string; user_id: string; created_by: string; email: string }> = [];

  for (const fbUser of verifiedFbUsers) {
    const normEmail = fbUser.email!.trim().toLowerCase();
    const fbUid = fbUser.localId.trim();
    const dbUser = dbUsersByEmail.get(normEmail);

    if (!dbUser) {
      unmatchedCount++;
      continue;
    }

    matchedCount++;

    // Case 1: Firebase UID matches public.users.id directly (Primary Key identical)
    if (fbUid === dbUser.id) {
      alreadyAlignedCount++;
      console.log(`  [ALIGNED] ${normEmail} (Firebase UID matches public.users.id: ${fbUid})`);
      continue;
    }

    // Case 2: Mapping already exists for this Firebase UID
    const existingUserIdForFbUid = mappedFbUidToUserId.get(fbUid);
    const existingFbUidForUserId = mappedUserIdToFbUid.get(dbUser.id);

    if (existingUserIdForFbUid === dbUser.id) {
      alreadyMappedCount++;
      console.log(`  [ALREADY MAPPED] ${normEmail} (Firebase UID: ${fbUid} -> DB User: ${dbUser.id})`);
      continue;
    }

    // Case 3: Conflict detection
    if (existingUserIdForFbUid && existingUserIdForFbUid !== dbUser.id) {
      conflictCount++;
      console.warn(`  [CONFLICT] Firebase UID ${fbUid} (${normEmail}) is already mapped to a different DB User: ${existingUserIdForFbUid}`);
      continue;
    }

    if (existingFbUidForUserId && existingFbUidForUserId !== fbUid) {
      conflictCount++;
      console.warn(`  [CONFLICT] DB User ${dbUser.id} (${normEmail}) is already mapped to a different Firebase UID: ${existingFbUidForUserId}`);
      continue;
    }

    // Case 4: Eligible for bridge mapping insertion
    proposedInsertCount++;
    recordsToInsert.push({
      firebase_uid: fbUid,
      user_id: dbUser.id,
      created_by: 'github_action_verified_email_bridge',
      email: normEmail,
    });
  }

  console.log('\n--- Processing Bridge Insertions ---');

  for (const record of recordsToInsert) {
    if (isDryRun) {
      console.log(`  [DRY-RUN PROPOSED] ${record.email}: Would insert mapping (${record.firebase_uid} -> ${record.user_id})`);
    } else {
      console.log(`  [APPLYING] ${record.email}: Inserting mapping (${record.firebase_uid} -> ${record.user_id})...`);
      const { error: insErr } = await supabase
        .from('user_identity_mappings')
        .insert({
          firebase_uid: record.firebase_uid,
          user_id: record.user_id,
          created_by: record.created_by,
        });

      if (insErr) {
        conflictCount++;
        console.error(`  [ERROR] Failed to insert mapping for ${record.email} (${record.firebase_uid} -> ${record.user_id}): ${insErr.message}`);
      } else {
        appliedInsertCount++;
        mappedFbUidToUserId.set(record.firebase_uid, record.user_id);
        mappedUserIdToFbUid.set(record.user_id, record.firebase_uid);
        console.log(`  [SUCCESS] Mapped ${record.email} -> ${record.user_id}`);
      }
    }
  }

  console.log('\n================================================================');
  console.log('TestHub Identity Mapping Synchronization Summary:');
  console.log('================================================================');
  console.log(`Mode:                               ${isDryRun ? 'DRY-RUN (No Changes)' : 'APPLY (Changes Written)'}`);
  console.log(`Total Firebase Auth Accounts:       ${fbUsers.length}`);
  console.log(`Verified Firebase Accounts:         ${verifiedFbUsers.length}`);
  console.log(`Total DB Users in public.users:     ${dbUsers.length}`);
  console.log(`Verified Accounts Matched by Email: ${matchedCount}`);
  console.log(`Already Aligned (UID == users.id):  ${alreadyAlignedCount}`);
  console.log(`Already Mapped in DB:               ${alreadyMappedCount}`);
  console.log(`Unmatched (Not in public.users):    ${unmatchedCount}`);
  console.log(`Conflicts / Warnings:               ${conflictCount}`);
  if (isDryRun) {
    console.log(`Mappings Ready to Insert:          ${proposedInsertCount}`);
  } else {
    console.log(`Mappings Successfully Inserted:     ${appliedInsertCount}`);
  }
  console.log('================================================================\n');

  if (conflictCount > 0 && !isDryRun) {
    console.warn(`Completed with ${conflictCount} conflicts or insertion errors.`);
  } else {
    console.log('Identity mapping sync operation completed successfully.');
  }
}

main().catch((err) => {
  console.error('\n[FATAL ERROR] Identity mapping sync script failed:');
  console.error(err);
  process.exit(1);
});
