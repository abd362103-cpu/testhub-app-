/// <reference types="node" />
import 'dotenv/config';
import { createSign } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { createClient, type SupabaseClient } from '@supabase/supabase-js';

const KEEP_ADMIN_EMAIL = 'abd362103@gmail.com';
const ACTIVE_BUCKETS = ['public-assets', 'proofs'] as const;
const LEGACY_BUCKETS = ['chat-uploads', 'group-proofs'] as const;
const ALL_BUCKETS = [...ACTIVE_BUCKETS, ...LEGACY_BUCKETS] as const;

type KnownBucket = (typeof ALL_BUCKETS)[number];

interface FirebaseServiceAccount {
  project_id: string;
  client_email: string;
  private_key: string;
}

interface FirebaseAuthAccount {
  localId: string;
  email?: string;
  emailVerified?: boolean;
  providerUserInfo?: Array<{ providerId?: string; email?: string }>;
}

interface FirebaseBatchDeleteErrorItem {
  index?: number;
  localId?: string;
  message?: string;
}

interface CleanRebuildArgs {
  execute: boolean;
  backupOnly: boolean;
  firebaseAndStorageOnly: boolean;
  dbPurgeOnly: boolean;
  backupDir?: string;
}

function parseArgs(): CleanRebuildArgs {
  const rawArgs = process.argv.slice(2);
  let backupDir: string | undefined = process.env.TESTHUB_BACKUP_DIR?.trim() || undefined;
  for (let i = 0; i < rawArgs.length; i++) {
    if (rawArgs[i] === '--backup-dir' && rawArgs[i + 1]) {
      backupDir = rawArgs[i + 1].trim();
    }
  }
  const args = new Set(rawArgs);
  return {
    execute: args.has('--execute'),
    backupOnly: args.has('--backup-only'),
    firebaseAndStorageOnly: args.has('--firebase-and-storage-only'),
    dbPurgeOnly: args.has('--db-purge-only'),
    backupDir,
  };
}

function base64UrlEncode(input: Buffer | string): string {
  const buf = typeof input === 'string' ? Buffer.from(input, 'utf8') : input;
  return buf.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

function parseFirebaseServiceAccount(): FirebaseServiceAccount {
  const raw = (process.env.FIREBASE_SERVICE_ACCOUNT || '').trim();
  if (!raw) {
    throw new Error('FIREBASE_SERVICE_ACCOUNT is required in environment.');
  }
  const parsed = JSON.parse(raw) as Partial<FirebaseServiceAccount>;
  if (!parsed.project_id || !parsed.client_email || !parsed.private_key) {
    throw new Error('FIREBASE_SERVICE_ACCOUNT is missing project_id, client_email, or private_key.');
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

async function deleteFirebaseUsersBatch(
  projectId: string,
  accessToken: string,
  localIds: string[]
): Promise<number> {
  if (localIds.length === 0) return 0;
  let deletedTotal = 0;

  for (let i = 0; i < localIds.length; i += 1000) {
    const chunk = localIds.slice(i, i + 1000);
    const res = await fetch(
      `https://identitytoolkit.googleapis.com/v1/projects/${encodeURIComponent(projectId)}/accounts:batchDelete`,
      {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${accessToken}`,
          'Content-Type': 'application/json',
        },
        body: JSON.stringify({ localIds: chunk, force: true }),
      }
    );

    const rawText = await res.text().catch(() => '');
    if (!res.ok) {
      throw new Error(`Firebase accounts:batchDelete failed (${res.status}): ${rawText}`);
    }

    let payload: { errors?: FirebaseBatchDeleteErrorItem[] } = {};
    if (rawText.trim()) {
      try {
        payload = JSON.parse(rawText) as { errors?: FirebaseBatchDeleteErrorItem[] };
      } catch (err) {
        throw new Error(
          `Firebase accounts:batchDelete returned unreadable JSON response: ${err instanceof Error ? err.message : String(err)}`
        );
      }
    }

    // Google Identity Toolkit batchDelete can return HTTP 200 with per-UID errors[]
    if (Array.isArray(payload.errors) && payload.errors.length > 0) {
      const errorSummary = payload.errors
        .map(
          (e) =>
            `localId=${e.localId ?? chunk[e.index ?? -1] ?? 'unknown'}: ${e.message ?? 'unknown error'}`
        )
        .join('; ');
      throw new Error(
        `FIREBASE_BATCH_DELETE_PARTIAL_ERROR: batchDelete returned ${payload.errors.length} per-account error(s): ${errorSummary}`
      );
    }

    deletedTotal += chunk.length;
  }

  return deletedTotal;
}

function normalizeEmail(raw?: string | null): string {
  return String(raw || '').trim().toLowerCase();
}

function extractRelativeStoragePath(rawUrl: string | null | undefined, expectedBucket: string): string | null {
  if (!rawUrl || typeof rawUrl !== 'string') return null;
  const clean = rawUrl.split('?')[0].split('#')[0].trim();
  if (!clean || clean.startsWith('data:') || clean.startsWith('blob:')) return null;

  if (clean.startsWith(`${expectedBucket}/`)) {
    return decodeURIComponent(clean.slice(expectedBucket.length + 1)).replace(/^\/+/, '') || null;
  }
  const re = new RegExp(`/storage/v1/object/(?:public|sign|authenticated)/${expectedBucket}/(.+)$`);
  const m = clean.match(re);
  if (m?.[1]) {
    return decodeURIComponent(m[1]).replace(/^\/+/, '') || null;
  }
  if (!clean.startsWith('http://') && !clean.startsWith('https://') && clean.includes('/')) {
    return decodeURIComponent(clean).replace(/^\/+/, '') || null;
  }
  return null;
}

async function listBucketObjectsRecursive(
  supabase: SupabaseClient,
  bucket: KnownBucket,
  prefix = '',
  includeEmptyPlaceholders = false
): Promise<string[]> {
  const paths: string[] = [];
  let offset = 0;

  while (true) {
    const { data, error } = await supabase.storage.from(bucket).list(prefix, {
      limit: 1000,
      offset,
      sortBy: { column: 'name', order: 'asc' },
    });

    if (error) {
      const msg = (error.message || '').toLowerCase();
      if (msg.includes('bucket not found') || msg.includes('not found')) {
        return [];
      }
      throw new Error(`Storage list failed for ${bucket}/${prefix}: ${error.message}`);
    }

    if (!data || data.length === 0) break;

    for (const item of data) {
      if (!item.name) continue;
      if (item.name === '.emptyFolderPlaceholder') {
        if (includeEmptyPlaceholders) {
          const placeholderPath = prefix ? `${prefix}/${item.name}` : item.name;
          paths.push(placeholderPath);
        }
        continue;
      }
      const fullPath = prefix ? `${prefix}/${item.name}` : item.name;
      if (item.id === null) {
        const nested = await listBucketObjectsRecursive(
          supabase,
          bucket,
          fullPath,
          includeEmptyPlaceholders
        );
        paths.push(...nested);
      } else {
        paths.push(fullPath);
      }
    }

    if (data.length < 1000) break;
    offset += 1000;
  }

  return paths;
}

async function removeStoragePathsInBatches(
  supabase: SupabaseClient,
  bucket: KnownBucket,
  paths: string[]
): Promise<number> {
  if (paths.length === 0) return 0;
  let removed = 0;
  for (let i = 0; i < paths.length; i += 100) {
    const batch = paths.slice(i, i + 100);
    const { data, error } = await supabase.storage.from(bucket).remove(batch);
    if (error) {
      throw new Error(`Storage remove failed for bucket ${bucket}: ${error.message}`);
    }
    removed += Array.isArray(data) ? data.length : batch.length;
  }
  return removed;
}

async function fetchOptionalTableRows(
  supabase: SupabaseClient,
  tableName: string
): Promise<{ exists: boolean; rows: Record<string, unknown>[] }> {
  const { data, error } = await supabase.from(tableName).select('*');
  if (error) {
    const msg = (error.message || '').toLowerCase();
    const code = String(error.code || '');
    if (code === '42P01' || code === 'PGRST205' || msg.includes('does not exist') || msg.includes('could not find the table')) {
      return { exists: false, rows: [] };
    }
    throw new Error(`Failed reading optional backup table ${tableName}: ${error.message}`);
  }
  return { exists: true, rows: (data || []) as Record<string, unknown>[] };
}

async function createAndVerifyPrePurgeBackup(params: {
  supabase: SupabaseClient;
  adminUserId: string;
  fbUsers: FirebaseAuthAccount[];
  backupDirOverride?: string;
  storageManifest: {
    publicAssets: string[];
    publicAssetsToDeleteCount: number;
    proofs: string[];
    chatUploads: string[];
    groupProofs: string[];
  };
}): Promise<string> {
  const { supabase, adminUserId, fbUsers, backupDirOverride, storageManifest } = params;

  const [
    usersRes,
    mappingsRes,
    walletsRes,
    starSettingsRes,
    uiSettingsRes,
    adminTxRes,
    allTxRes,
    transfersRes,
    violationsRes,
    auditLogsRes,
    reviewsRes,
    notificationsRes,
    cardsRes,
    tasksRes,
    proofsRes,
    proofAttemptsRes,
  ] = await Promise.all([
    supabase.from('users').select('*'),
    supabase.from('user_identity_mappings').select('*'),
    supabase.from('user_wallets').select('*'),
    supabase.from('star_system_settings').select('*'),
    supabase.from('app_ui_settings').select('*'),
    supabase.from('star_transactions').select('*').eq('user_id', adminUserId),
    supabase.from('star_transactions').select('*'),
    supabase.from('star_transfers').select('*'),
    supabase.from('user_violations').select('*'),
    supabase.from('admin_audit_logs').select('*'),
    supabase.from('reviews').select('*'),
    supabase.from('notifications').select('*'),
    supabase.from('cards').select('*'),
    supabase.from('individual_test_tasks').select('*'),
    supabase.from('individual_proofs').select('*'),
    supabase.from('individual_proof_attempts').select('*'),
  ]);

  const errors = [
    usersRes.error,
    mappingsRes.error,
    walletsRes.error,
    starSettingsRes.error,
    uiSettingsRes.error,
    adminTxRes.error,
    allTxRes.error,
    transfersRes.error,
    violationsRes.error,
    auditLogsRes.error,
    reviewsRes.error,
    notificationsRes.error,
    cardsRes.error,
    tasksRes.error,
    proofsRes.error,
    proofAttemptsRes.error,
  ].filter(Boolean);

  if (errors.length > 0) {
    throw new Error(
      `PRE_PURGE_BACKUP_FAILED: ${errors.map((e) => e?.message || 'unknown').join('; ')}`
    );
  }

  const legacyTableNames = [
    'test_groups',
    'group_members',
    'group_apps',
    'group_app_tasks',
    'group_daily_proofs',
    'group_daily_proof_attempts',
    'group_private_messages',
    'exchange_requests',
    'shared_sessions',
    'daily_proofs',
    'app_fingerprints',
  ];
  const legacyTablesBackup: Record<string, { exists: boolean; rows: Record<string, unknown>[] }> = {};
  for (const tbl of legacyTableNames) {
    legacyTablesBackup[tbl] = await fetchOptionalTableRows(supabase, tbl);
  }

  const backupDir = backupDirOverride
    ? path.resolve(backupDirOverride)
    : path.resolve(process.cwd(), 'supabase/manual_maintenance/.backups');
  fs.mkdirSync(backupDir, { recursive: true });
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const backupFile = path.join(backupDir, `pre_rebuild_backup_${stamp}.json`);

  const snapshot = {
    createdAt: new Date().toISOString(),
    keepAdminEmail: KEEP_ADMIN_EMAIL,
    keepAdminUserId: adminUserId,
    firebaseAuthSummary: {
      totalUsers: fbUsers.length,
      users: fbUsers.map((u) => ({
        localId: u.localId,
        email: u.email || null,
        emailVerified: Boolean(u.emailVerified),
        providers: (u.providerUserInfo || []).map((p) => p.providerId).filter(Boolean),
      })),
    },
    database: {
      users: usersRes.data || [],
      user_identity_mappings: mappingsRes.data || [],
      user_wallets: walletsRes.data || [],
      admin_star_transactions: adminTxRes.data || [],
      star_transactions: allTxRes.data || [],
      star_transfers: transfersRes.data || [],
      user_violations: violationsRes.data || [],
      admin_audit_logs: auditLogsRes.data || [],
      reviews: reviewsRes.data || [],
      notifications: notificationsRes.data || [],
      star_system_settings: starSettingsRes.data || [],
      app_ui_settings: uiSettingsRes.data || [],
      cards: cardsRes.data || [],
      individual_test_tasks: tasksRes.data || [],
      individual_proofs: proofsRes.data || [],
      individual_proof_attempts: proofAttemptsRes.data || [],
      legacy_tables: legacyTablesBackup,
    },
    storageSummary: {
      publicAssetsTotal: storageManifest.publicAssets.length,
      publicAssetsToDeleteCount: storageManifest.publicAssetsToDeleteCount,
      proofsCount: storageManifest.proofs.length,
      chatUploadsCount: storageManifest.chatUploads.length,
      groupProofsCount: storageManifest.groupProofs.length,
      paths: {
        publicAssets: storageManifest.publicAssets,
        proofs: storageManifest.proofs,
        chatUploads: storageManifest.chatUploads,
        groupProofs: storageManifest.groupProofs,
      },
    },
  };

  fs.writeFileSync(backupFile, JSON.stringify(snapshot, null, 2), 'utf8');

  // Verify backup exists, is readable, and contains critical preserved records
  const rawSaved = fs.readFileSync(backupFile, 'utf8');
  const parsedCheck = JSON.parse(rawSaved) as typeof snapshot;
  const hasAdminInBackup = parsedCheck.database.users.some(
    (u: { id?: string; is_admin?: boolean }) => u.id === adminUserId && Boolean(u.is_admin)
  );
  const hasAdminInFirebaseBackup = parsedCheck.firebaseAuthSummary.users.some(
    (u) => normalizeEmail(u.email) === KEEP_ADMIN_EMAIL
  );
  if (!hasAdminInBackup || !hasAdminInFirebaseBackup || parsedCheck.database.star_system_settings.length === 0) {
    throw new Error(
      'PRE_PURGE_BACKUP_VERIFICATION_FAILED: Backup verification failed to find preserved admin user, Firebase admin, or star_system_settings.'
    );
  }

  return backupFile;
}

async function main() {
  const { execute, backupOnly, firebaseAndStorageOnly, dbPurgeOnly, backupDir } = parseArgs();
  const supabaseUrl = (process.env.SUPABASE_URL || process.env.VITE_SUPABASE_URL || '').trim();
  const serviceRoleKey = (process.env.SUPABASE_SERVICE_ROLE_KEY || '').trim();

  if (!supabaseUrl || !serviceRoleKey) {
    throw new Error('SUPABASE_URL (or VITE_SUPABASE_URL) and SUPABASE_SERVICE_ROLE_KEY are required.');
  }

  const serviceAccount = parseFirebaseServiceAccount();
  const fbAccessToken = await getGoogleIdentityToolkitAccessToken(serviceAccount);

  const supabase = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const modeLabel = execute
    ? 'EXECUTE-FULL'
    : firebaseAndStorageOnly
      ? 'EXECUTE-FIREBASE-AND-STORAGE-ONLY'
      : dbPurgeOnly
        ? 'EXECUTE-DB-PURGE-ONLY'
        : backupOnly
          ? 'BACKUP-ONLY'
          : 'DRY-RUN';
  console.log('===================================================================');
  console.log(`TestHub Clean Individual Rebuild Runner — Mode: ${modeLabel}`);
  console.log(`Sole Protected Admin Email: ${KEEP_ADMIN_EMAIL}`);
  console.log('===================================================================');

  // -------------------------------------------------------------------------
  // 1. Verify Sole Admin in Supabase BEFORE deleting anything anywhere
  // -------------------------------------------------------------------------
  const { data: allUsers, error: usersErr } = await supabase
    .from('users')
    .select('id, email, is_admin, is_banned, avatar_url');
  if (usersErr) {
    throw new Error(`Failed reading public.users: ${usersErr.message}`);
  }

  const adminRows = (allUsers || []).filter((u) => normalizeEmail(u.email) === KEEP_ADMIN_EMAIL);
  if (adminRows.length !== 1) {
    throw new Error(
      `ADMIN_IDENTITY_CONFLICT_ABORT: Expected exactly 1 public.users row for ${KEEP_ADMIN_EMAIL}, found ${adminRows.length}. Aborting without changes.`
    );
  }

  const adminUser = adminRows[0];
  if (!adminUser.is_admin || adminUser.is_banned) {
    throw new Error(
      `ADMIN_IDENTITY_CONFLICT_ABORT: public.users record ${adminUser.id} for ${KEEP_ADMIN_EMAIL} is not an active unbanned admin.`
    );
  }

  const { data: adminMappings, error: mapErr } = await supabase
    .from('user_identity_mappings')
    .select('firebase_uid, user_id')
    .eq('user_id', adminUser.id);
  if (mapErr) {
    throw new Error(`Failed reading public.user_identity_mappings: ${mapErr.message}`);
  }

  const allowedAdminFirebaseUids = new Set<string>([adminUser.id]);
  for (const m of adminMappings || []) {
    if (m.firebase_uid) allowedAdminFirebaseUids.add(String(m.firebase_uid));
  }

  // -------------------------------------------------------------------------
  // 2. Verify Firebase Auth Accounts (Protect sole admin, abort on conflicts)
  // -------------------------------------------------------------------------
  const fbUsers = await listAllFirebaseUsers(serviceAccount.project_id, fbAccessToken);
  const fbAdmins = fbUsers.filter((u) => {
    const primaryMatch = normalizeEmail(u.email) === KEEP_ADMIN_EMAIL;
    const providerMatch = (u.providerUserInfo || []).some(
      (p) => normalizeEmail(p.email) === KEEP_ADMIN_EMAIL
    );
    return primaryMatch || providerMatch;
  });

  if (fbAdmins.length !== 1) {
    throw new Error(
      `FIREBASE_ADMIN_CONFLICT_ABORT: Expected exactly 1 Firebase Auth account for ${KEEP_ADMIN_EMAIL}, found ${fbAdmins.length}. Aborting without deletions.`
    );
  }

  const keptFbAdmin = fbAdmins[0];
  if (!allowedAdminFirebaseUids.has(keptFbAdmin.localId)) {
    throw new Error(
      `FIREBASE_ADMIN_UID_CONFLICT_ABORT: Firebase UID ${keptFbAdmin.localId} for ${KEEP_ADMIN_EMAIL} does not match public.users.id (${adminUser.id}) or user_identity_mappings. Resolve identity mapping first before running cleanup.`
    );
  }

  const fbNonAdminIds = fbUsers
    .filter((u) => u.localId !== keptFbAdmin.localId)
    .map((u) => u.localId);

  console.log(
    `[Firebase Auth] Total=${fbUsers.length}, KeptAdmin=${keptFbAdmin.localId} (${KEEP_ADMIN_EMAIL}), ToDelete=${fbNonAdminIds.length}`
  );

  // -------------------------------------------------------------------------
  // 3. Plan Supabase Storage API Cleanup (Never raw SQL on storage.objects!)
  // -------------------------------------------------------------------------
  const adminAvatarPath = extractRelativeStoragePath(adminUser.avatar_url, 'public-assets');
  const { data: allCards, error: cardsErr } = await supabase
    .from('cards')
    .select('id, owner_id, app_icon_url');
  if (cardsErr) {
    throw new Error(`Failed reading public.cards: ${cardsErr.message}`);
  }

  const cardIconStoragePaths = new Set<string>();
  for (const card of allCards || []) {
    const rel = extractRelativeStoragePath(card.app_icon_url, 'public-assets');
    if (rel && rel !== adminAvatarPath) {
      cardIconStoragePaths.add(rel);
    }
  }

  const nonAdminUidPrefixes = new Set<string>(
    (allUsers || []).filter((u) => u.id !== adminUser.id).map((u) => String(u.id))
  );

  const publicAssetObjects = await listBucketObjectsRecursive(supabase, 'public-assets', '', true);
  const publicAssetsToDelete = publicAssetObjects.filter((objPath) => {
    if (adminAvatarPath && objPath === adminAvatarPath) {
      return false;
    }
    const firstSegment = objPath.split('/')[0] || '';
    if (objPath.startsWith('frame-templates/')) return true;
    if (objPath.includes('/app-icons/')) return true;
    if (cardIconStoragePaths.has(objPath)) return true;
    if (nonAdminUidPrefixes.has(firstSegment)) return true;
    // Remove orphaned user folders not belonging to any allowed admin UID or top-level brand asset
    if (
      objPath.includes('/') &&
      !allowedAdminFirebaseUids.has(firstSegment) &&
      firstSegment !== 'brand' &&
      firstSegment !== 'system'
    ) {
      return true;
    }
    return false;
  });

  const proofsObjects = await listBucketObjectsRecursive(supabase, 'proofs', '', true);
  const chatUploadsObjects = await listBucketObjectsRecursive(supabase, 'chat-uploads', '', true);
  const groupProofsObjects = await listBucketObjectsRecursive(supabase, 'group-proofs', '', true);

  console.log('[Storage API Plan]');
  console.log(
    `  - public-assets: delete ${publicAssetsToDelete.length} / ${publicAssetObjects.length} objects (protected admin avatar: ${adminAvatarPath || 'none'})`
  );
  console.log(`  - proofs: delete ${proofsObjects.length} objects`);
  console.log(`  - chat-uploads (legacy): delete ${chatUploadsObjects.length} objects + remove bucket if present`);
  console.log(`  - group-proofs (legacy): delete ${groupProofsObjects.length} objects + remove bucket if present`);
  console.log(
    `[Database Plan] Cards=${(allCards || []).length}, NonAdminUsers=${(allUsers || []).length - 1}, KeptAdmin=${adminUser.id}`
  );

  const shouldWriteAnyChanges = execute || firebaseAndStorageOnly || dbPurgeOnly;

  if (!shouldWriteAnyChanges && !backupOnly) {
    console.log('\nDRY-RUN complete. No accounts, files, buckets, or rows were modified.');
    console.log('Run with `--backup-only` to save & verify a pre-purge backup, or `--execute` after applying migration 20261206000025.');
    return;
  }

  // -------------------------------------------------------------------------
  // 4. Create & Verify Pre-Purge Backup Snapshot BEFORE ANY Deletion
  // -------------------------------------------------------------------------
  if (backupOnly || execute || firebaseAndStorageOnly) {
    const backupFilePath = await createAndVerifyPrePurgeBackup({
      supabase,
      adminUserId: adminUser.id,
      fbUsers,
      backupDirOverride: backupDir,
      storageManifest: {
        publicAssets: publicAssetObjects,
        publicAssetsToDeleteCount: publicAssetsToDelete.length,
        proofs: proofsObjects,
        chatUploads: chatUploadsObjects,
        groupProofs: groupProofsObjects,
      },
    });
    console.log(`[Backup Verified] Snapshot saved to: ${backupFilePath}`);
  }

  if (backupOnly && !shouldWriteAnyChanges) {
    console.log('\nBACKUP-ONLY complete. Backup verified; no accounts, files, buckets, or rows were modified.');
    return;
  }

  // -------------------------------------------------------------------------
  // 5. Execute Firebase Auth Non-Admin Deletions + Mandatory Verification
  // -------------------------------------------------------------------------
  if (execute || firebaseAndStorageOnly) {
    const deletedFbCount = await deleteFirebaseUsersBatch(
      serviceAccount.project_id,
      fbAccessToken,
      fbNonAdminIds
    );

    const postDeleteFbUsers = await listAllFirebaseUsers(serviceAccount.project_id, fbAccessToken);
    const remainingNonAdmins = postDeleteFbUsers.filter((u) => u.localId !== keptFbAdmin.localId);
    const adminStillExists = postDeleteFbUsers.some((u) => u.localId === keptFbAdmin.localId);

    if (!adminStillExists || remainingNonAdmins.length > 0) {
      throw new Error(
        `FIREBASE_POST_DELETE_VERIFICATION_ABORT: Expected only admin ${keptFbAdmin.localId} to remain in Firebase Auth, found total=${postDeleteFbUsers.length}, remainingNonAdmins=${remainingNonAdmins.length}. Aborting before modifying Supabase Storage or Database.`
      );
    }
    console.log(
      `[Executed & Verified] Firebase Auth deleted=${deletedFbCount}, remaining=${postDeleteFbUsers.length} (${keptFbAdmin.localId})`
    );

    // -------------------------------------------------------------------------
    // 6. Execute Supabase Storage API Cleanup + Legacy Bucket Removal + Verification
    // -------------------------------------------------------------------------
    const delPublic = await removeStoragePathsInBatches(supabase, 'public-assets', publicAssetsToDelete);
    const delProofs = await removeStoragePathsInBatches(supabase, 'proofs', proofsObjects);
    const delChat = await removeStoragePathsInBatches(supabase, 'chat-uploads', chatUploadsObjects);
    const delGroupProofs = await removeStoragePathsInBatches(supabase, 'group-proofs', groupProofsObjects);

    const postProofsObjects = await listBucketObjectsRecursive(supabase, 'proofs', '', true);
    if (postProofsObjects.length > 0) {
      throw new Error(
        `STORAGE_POST_DELETE_VERIFICATION_ABORT: Bucket "proofs" still contains ${postProofsObjects.length} object(s) after cleanup.`
      );
    }

    for (const legacyBucket of LEGACY_BUCKETS) {
      const { data: existingBucket } = await supabase.storage.getBucket(legacyBucket);
      if (existingBucket) {
        const { error: delBucketErr } = await supabase.storage.deleteBucket(legacyBucket);
        if (delBucketErr) {
          throw new Error(
            `STORAGE_LEGACY_BUCKET_DELETE_ABORT: Could not delete legacy bucket "${legacyBucket}": ${delBucketErr.message}`
          );
        }
        console.log(`[Executed] Deleted legacy bucket: ${legacyBucket}`);
      }
    }
    console.log(
      `[Executed & Verified] Storage API removed objects — public-assets:${delPublic}, proofs:${delProofs}, chat-uploads:${delChat}, group-proofs:${delGroupProofs}`
    );

    if (firebaseAndStorageOnly && !execute && !dbPurgeOnly) {
      console.log('\nFIREBASE-AND-STORAGE-ONLY complete. Apply migration 20261206000025 and run `--db-purge-only` next.');
      return;
    }
  }

  // -------------------------------------------------------------------------
  // 7. Execute Guarded Database Purge RPC (Migration 20261206000025)
  // -------------------------------------------------------------------------
  if (execute || dbPurgeOnly) {
    if (fbNonAdminIds.length > 0 && dbPurgeOnly && !execute) {
      throw new Error(
        `FIREBASE_PRECONDITION_ABORT: Found ${fbNonAdminIds.length} non-admin Firebase Auth user(s) still present. Run --firebase-and-storage-only first.`
      );
    }
    const { data: purgeResult, error: purgeErr } = await supabase.rpc(
      'admin_purge_legacy_trial_data_for_clean_rebuild',
      { p_keep_admin_email: KEEP_ADMIN_EMAIL }
    );
    if (purgeErr) {
      throw new Error(`Database clean rebuild RPC failed: ${purgeErr.message}`);
    }
    console.log('[Executed] Database purge result:', JSON.stringify(purgeResult, null, 2));
  }

  // -------------------------------------------------------------------------
  // 8. Post-Execution Verification
  // -------------------------------------------------------------------------
  const { data: remainingUsers, error: remUsersErr } = await supabase
    .from('users')
    .select('id, email, is_admin');
  if (remUsersErr) throw new Error(`Post-check failed reading users: ${remUsersErr.message}`);

  if (!remainingUsers || remainingUsers.length !== 1 || remainingUsers[0].id !== adminUser.id) {
    throw new Error(
      `POST_PURGE_VERIFICATION_FAILED: Expected 1 admin row (${adminUser.id}), found ${JSON.stringify(remainingUsers)}`
    );
  }

  const [{ data: settingsRow }, { count: remainingCardsCount }, { count: adminTxCount }] =
    await Promise.all([
      supabase
        .from('star_system_settings')
        .select('id, publish_reward_stars, download_proof_reward_stars, daily_proof_reward_stars')
        .eq('id', 1)
        .maybeSingle(),
      supabase.from('cards').select('id', { count: 'exact', head: true }),
      supabase
        .from('star_transactions')
        .select('id', { count: 'exact', head: true })
        .eq('user_id', adminUser.id),
    ]);

  console.log('[Verified] Remaining public.users:', JSON.stringify(remainingUsers));
  console.log('[Verified] Remaining cards count:', remainingCardsCount ?? 0);
  console.log('[Verified] Preserved admin star_transactions count:', adminTxCount ?? 0);
  console.log('[Verified] Preserved star_system_settings:', JSON.stringify(settingsRow));
}

main().catch((err) => {
  console.error('Clean rebuild aborted:', err instanceof Error ? err.message : err);
  process.exit(1);
});
