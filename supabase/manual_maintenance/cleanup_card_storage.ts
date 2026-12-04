/// <reference types="node" />
import 'dotenv/config';
import { createClient, type SupabaseClient } from '@supabase/supabase-js';

type StorageBucketName = 'public-assets' | 'proofs' | 'group-proofs' | 'chat-uploads';

interface StorageTarget {
  bucket: StorageBucketName;
  path: string;
  source: string;
}

const KNOWN_BUCKETS: StorageBucketName[] = [
  'public-assets',
  'proofs',
  'group-proofs',
  'chat-uploads',
];

const PAGE_SIZE = 1000;
const REMOVE_BATCH_SIZE = 100;

function parseArgs(): { execute: boolean } {
  const args = new Set(process.argv.slice(2));
  if (args.has('--execute')) {
    return { execute: true };
  }
  return { execute: false };
}

function getField(row: Record<string, any>, ...keys: string[]): string {
  for (const k of keys) {
    const val = row[k];
    if (typeof val === 'string' && val.trim() !== '') {
      return val.trim();
    }
  }
  return '';
}

function collectJsonbStorageStrings(value: unknown, out: string[]): void {
  if (!value) return;
  if (typeof value === 'string') {
    const trimmed = value.trim();
    if (
      trimmed &&
      !trimmed.startsWith('data:') &&
      !trimmed.startsWith('blob:') &&
      (/\/storage\/v1\/object\//.test(trimmed) ||
        /^(public-assets|proofs|group-proofs|chat-uploads)\//.test(trimmed))
    ) {
      out.push(trimmed);
    }
    return;
  }
  if (Array.isArray(value)) {
    for (const item of value) {
      collectJsonbStorageStrings(item, out);
    }
    return;
  }
  if (typeof value === 'object') {
    for (const v of Object.values(value as Record<string, unknown>)) {
      collectJsonbStorageStrings(v, out);
    }
  }
}

function normalizeStorageRef(
  rawRef: string,
  defaultBucket: StorageBucketName | null
): { bucket: StorageBucketName; path: string } | null {
  if (!rawRef) return null;
  const clean = rawRef.split('?')[0].split('#')[0].trim();
  if (!clean || clean.startsWith('data:') || clean.startsWith('blob:')) {
    return null;
  }

  for (const b of KNOWN_BUCKETS) {
    if (clean.startsWith(`${b}/`)) {
      const p = decodeURIComponent(clean.slice(b.length + 1)).replace(/^\/+/, '');
      return p ? { bucket: b, path: p } : null;
    }
    const re = new RegExp(`/storage/v1/object/(?:public|sign|authenticated)/${b}/(.+)$`);
    const m = clean.match(re);
    if (m?.[1]) {
      const p = decodeURIComponent(m[1]).replace(/^\/+/, '');
      return p ? { bucket: b, path: p } : null;
    }
  }

  if (
    defaultBucket &&
    !clean.startsWith('http://') &&
    !clean.startsWith('https://') &&
    /^[^/\s]+\/.+$/.test(clean)
  ) {
    const p = decodeURIComponent(clean).replace(/^\/+/, '');
    return p ? { bucket: defaultBucket, path: p } : null;
  }

  return null;
}

async function safeFetchAllRows(
  supabase: SupabaseClient,
  table: string
): Promise<{ exists: boolean; rows: Record<string, any>[] }> {
  const rows: Record<string, any>[] = [];
  let from = 0;

  while (true) {
    const { data, error } = await supabase
      .from(table)
      .select('*')
      .range(from, from + PAGE_SIZE - 1);

    if (error) {
      const msg = `${error.code || ''} ${error.message || ''}`.toLowerCase();
      if (
        error.code === '42P01' ||
        error.code === 'PGRST205' ||
        msg.includes('could not find the table') ||
        msg.includes('does not exist')
      ) {
        return { exists: false, rows: [] };
      }
      throw new Error(`Failed reading ${table}: ${error.message}`);
    }

    if (!data || data.length === 0) {
      break;
    }

    rows.push(...data);
    if (data.length < PAGE_SIZE) {
      break;
    }
    from += PAGE_SIZE;
  }

  return { exists: true, rows };
}

async function storageObjectExists(
  supabase: SupabaseClient,
  bucket: StorageBucketName,
  objectPath: string,
  folderCache: Map<string, Set<string>>
): Promise<boolean> {
  const lastSlash = objectPath.lastIndexOf('/');
  const folder = lastSlash >= 0 ? objectPath.slice(0, lastSlash) : '';
  const fileName = lastSlash >= 0 ? objectPath.slice(lastSlash + 1) : objectPath;
  const cacheKey = `${bucket}::${folder}`;

  let namesSet = folderCache.get(cacheKey);
  if (!namesSet) {
    namesSet = new Set<string>();
    let offset = 0;
    while (true) {
      const { data, error } = await supabase.storage.from(bucket).list(folder, {
        limit: 1000,
        offset,
      });
      if (error) {
        throw new Error(`Storage list failed for ${bucket}/${folder}: ${error.message}`);
      }
      if (!data || data.length === 0) break;
      for (const entry of data) {
        if (entry.name) namesSet.add(entry.name);
      }
      if (data.length < 1000) break;
      offset += 1000;
    }
    folderCache.set(cacheKey, namesSet);
  }

  return namesSet.has(fileName);
}

async function main() {
  const { execute } = parseArgs();
  const supabaseUrl = (process.env.SUPABASE_URL || process.env.VITE_SUPABASE_URL || '').trim();
  const serviceRoleKey = (process.env.SUPABASE_SERVICE_ROLE_KEY || '').trim();

  if (!supabaseUrl || !serviceRoleKey) {
    console.error(
      'Missing environment variables: SUPABASE_URL (or VITE_SUPABASE_URL) and SUPABASE_SERVICE_ROLE_KEY are required in .env or shell environment.'
    );
    process.exit(1);
  }

  const supabase = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  console.log(`Mode: ${execute ? 'EXECUTE DELETE' : 'DRY-RUN (no files will be deleted)'}`);

  // 1. Read target tables & protected tables
  const [
    cardsRes,
    reqsRes,
    sessionsRes,
    activeSessionsRes,
    dailyProofsRes,
    groupAppsRes,
    groupProofsRes,
    groupAttemptsRes,
    groupMsgsRes,
    usersRes,
    reviewsRes,
    notificationsRes,
  ] = await Promise.all([
    safeFetchAllRows(supabase, 'cards'),
    safeFetchAllRows(supabase, 'exchange_requests'),
    safeFetchAllRows(supabase, 'shared_sessions'),
    safeFetchAllRows(supabase, 'active_sessions'),
    safeFetchAllRows(supabase, 'daily_proofs'),
    safeFetchAllRows(supabase, 'group_apps'),
    safeFetchAllRows(supabase, 'group_daily_proofs'),
    safeFetchAllRows(supabase, 'group_daily_proof_attempts'),
    safeFetchAllRows(supabase, 'group_private_messages'),
    safeFetchAllRows(supabase, 'users'),
    safeFetchAllRows(supabase, 'reviews'),
    safeFetchAllRows(supabase, 'notifications'),
  ]);

  const cardIdSet = new Set<string>(
    cardsRes.rows.map((r) => String(r.id || '')).filter(Boolean)
  );

  if (cardIdSet.size === 0) {
    console.log('No rows found in public.cards. Zero storage objects targeted.');
    return;
  }

  // Filter strictly linked child rows
  const linkedReqs = reqsRes.rows.filter((r) => {
    const c1 = getField(r, 'card_id', 'cardId');
    const c2 = getField(r, 'tester_card_id', 'testerCardId');
    return cardIdSet.has(c1) || cardIdSet.has(c2);
  });
  const reqIdSet = new Set<string>(linkedReqs.map((r) => String(r.id || '')).filter(Boolean));

  const linkedSessions = sessionsRes.rows.filter((s) => {
    const c = getField(s, 'card_id', 'cardId');
    const ca = getField(s, 'card_id_a', 'cardIdA');
    const cb = getField(s, 'card_id_b', 'cardIdB');
    const reqId = getField(s, 'exchange_request_id', 'exchangeRequestId');
    return (
      cardIdSet.has(c) ||
      cardIdSet.has(ca) ||
      cardIdSet.has(cb) ||
      reqIdSet.has(reqId)
    );
  });
  const sessionIdSet = new Set<string>(
    linkedSessions.map((s) => String(s.id || '')).filter(Boolean)
  );

  const linkedActiveSessions = activeSessionsRes.rows.filter((a) => {
    const cardRefs = [
      getField(a, 'card_id', 'cardId'),
      getField(a, 'card_id_a', 'cardIdA'),
      getField(a, 'card_id_b', 'cardIdB'),
      getField(a, 'app_id', 'appId'),
    ];
    const reqRef = getField(a, 'exchange_request_id', 'exchangeRequestId', 'request_id', 'requestId');
    const sessRef = getField(a, 'session_id', 'sessionId');
    return (
      cardRefs.some((id) => cardIdSet.has(id)) ||
      reqIdSet.has(reqRef) ||
      sessionIdSet.has(sessRef)
    );
  });

  const linkedDailyProofs = dailyProofsRes.rows.filter((dp) => {
    const c = getField(dp, 'card_id', 'cardId');
    const s = getField(dp, 'session_id', 'sessionId');
    return cardIdSet.has(c) || sessionIdSet.has(s);
  });

  const linkedGroupApps = groupAppsRes.rows.filter((ga) =>
    cardIdSet.has(String(ga.app_id || ''))
  );
  const linkedGroupProofs = groupProofsRes.rows.filter((gp) =>
    cardIdSet.has(String(gp.app_id || ''))
  );
  const groupProofIdSet = new Set<string>(
    linkedGroupProofs.map((gp) => String(gp.id || '')).filter(Boolean)
  );
  const linkedGroupAttempts = groupAttemptsRes.rows.filter((ga) =>
    groupProofIdSet.has(String(ga.proof_id || ''))
  );
  const linkedGroupMsgs = groupMsgsRes.rows.filter((gm) =>
    cardIdSet.has(String(gm.app_id || ''))
  );

  // 2. Build protected path set (users avatars, reviews, notifications, cached avatar fields)
  const protectedKeys = new Set<string>();
  const addProtected = (raw: string, defaultBucket: StorageBucketName | null = 'public-assets') => {
    const norm = normalizeStorageRef(raw, defaultBucket);
    if (norm) protectedKeys.add(`${norm.bucket}::${norm.path}`);
  };

  for (const u of usersRes.rows) {
    addProtected(getField(u, 'avatar_url', 'avatarUrl'), 'public-assets');
  }
  for (const rv of reviewsRes.rows) {
    addProtected(getField(rv, 'reviewer_avatar', 'reviewerAvatar'), 'public-assets');
  }
  for (const n of notificationsRes.rows) {
    const jsonStrings: string[] = [];
    collectJsonbStorageStrings(n, jsonStrings);
    for (const s of jsonStrings) addProtected(s, null);
  }
  for (const c of cardsRes.rows) {
    addProtected(getField(c, 'owner_avatar', 'ownerAvatar'), 'public-assets');
  }
  for (const r of reqsRes.rows) {
    addProtected(getField(r, 'tester_avatar', 'testerAvatar'), 'public-assets');
  }
  for (const dp of dailyProofsRes.rows) {
    addProtected(getField(dp, 'tester_avatar', 'testerAvatar'), 'public-assets');
  }
  for (const s of sessionsRes.rows) {
    addProtected(getField(s, 'dev_a_avatar', 'devAAvatar'), 'public-assets');
    addProtected(getField(s, 'dev_b_avatar', 'devBAvatar'), 'public-assets');
  }

  // 3. Collect strictly confirmed card-linked storage targets
  const targetMap = new Map<string, StorageTarget>();
  const addTarget = (
    raw: string,
    defaultBucket: StorageBucketName | null,
    source: string
  ) => {
    const norm = normalizeStorageRef(raw, defaultBucket);
    if (!norm) return;
    const key = `${norm.bucket}::${norm.path}`;
    if (protectedKeys.has(key)) {
      console.warn(`[PROTECTED SKIP] ${norm.bucket}/${norm.path} (referenced by protected avatar/table)`);
      return;
    }
    if (!targetMap.has(key)) {
      targetMap.set(key, { bucket: norm.bucket, path: norm.path, source });
    }
  };

  for (const c of cardsRes.rows) {
    addTarget(getField(c, 'app_icon_url', 'appIcon'), 'public-assets', 'cards.app_icon_url');
  }
  for (const ga of linkedGroupApps) {
    addTarget(getField(ga, 'app_icon_url'), 'public-assets', 'group_apps.app_icon_url');
  }
  for (const r of linkedReqs) {
    addTarget(getField(r, 'initial_proof_photo_url', 'initialProofPhotoUrl'), 'proofs', 'exchange_requests.initial_proof_photo_url');
    addTarget(getField(r, 'proof_image_url'), 'proofs', 'exchange_requests.proof_image_url');
    addTarget(getField(r, 'owner_proof_image_url'), 'proofs', 'exchange_requests.owner_proof_image_url');
    addTarget(getField(r, 'card_app_icon', 'cardAppIcon'), 'public-assets', 'exchange_requests.card_app_icon');
    addTarget(getField(r, 'tester_card_app_icon', 'testerCardAppIcon'), 'public-assets', 'exchange_requests.tester_card_app_icon');
    const jsonRefs: string[] = [];
    collectJsonbStorageStrings(r.tester_steps, jsonRefs);
    collectJsonbStorageStrings(r.owner_steps, jsonRefs);
    for (const ref of jsonRefs) addTarget(ref, null, 'exchange_requests.steps_json');
  }
  for (const dp of linkedDailyProofs) {
    addTarget(getField(dp, 'photo_url', 'photoUrl'), 'proofs', 'daily_proofs.photo_url');
  }
  for (const s of linkedSessions) {
    addTarget(getField(s, 'dev_a_app_icon', 'devAAppIcon'), 'public-assets', 'shared_sessions.dev_a_app_icon');
    addTarget(getField(s, 'dev_b_app_icon', 'devBAppIcon'), 'public-assets', 'shared_sessions.dev_b_app_icon');
    addTarget(getField(s, 'dev_a_proof_image_url'), 'proofs', 'shared_sessions.dev_a_proof_image_url');
    addTarget(getField(s, 'dev_b_proof_image_url'), 'proofs', 'shared_sessions.dev_b_proof_image_url');
    addTarget(getField(s, 'proof_image_url'), 'proofs', 'shared_sessions.proof_image_url');
    const jsonRefs: string[] = [];
    collectJsonbStorageStrings(s.notes, jsonRefs);
    collectJsonbStorageStrings(s.session_data, jsonRefs);
    for (const ref of jsonRefs) addTarget(ref, null, 'shared_sessions.json');
  }
  for (const a of linkedActiveSessions) {
    const jsonRefs: string[] = [];
    collectJsonbStorageStrings(a, jsonRefs);
    for (const ref of jsonRefs) addTarget(ref, null, 'active_sessions');
  }
  for (const gp of linkedGroupProofs) {
    addTarget(getField(gp, 'storage_path'), 'group-proofs', 'group_daily_proofs.storage_path');
    addTarget(getField(gp, 'public_url'), 'group-proofs', 'group_daily_proofs.public_url');
  }
  for (const ga of linkedGroupAttempts) {
    addTarget(getField(ga, 'storage_path'), 'group-proofs', 'group_daily_proof_attempts.storage_path');
  }
  for (const gm of linkedGroupMsgs) {
    addTarget(getField(gm, 'attachment_storage_path'), 'chat-uploads', 'group_private_messages.attachment_storage_path');
  }

  // 4. Verify existence of each targeted object in Storage
  const folderCache = new Map<string, Set<string>>();
  const existingByBucket = new Map<StorageBucketName, StorageTarget[]>();
  let missingCount = 0;

  for (const target of targetMap.values()) {
    const exists = await storageObjectExists(supabase, target.bucket, target.path, folderCache);
    if (!exists) {
      missingCount += 1;
      continue;
    }
    const list = existingByBucket.get(target.bucket) || [];
    list.push(target);
    existingByBucket.set(target.bucket, list);
  }

  let totalExisting = 0;
  for (const [bucket, items] of existingByBucket.entries()) {
    totalExisting += items.length;
    console.log(`[${bucket}] confirmed existing card-linked objects: ${items.length}`);
    for (const item of items) {
      console.log(`  - ${item.bucket}/${item.path} (${item.source})`);
    }
  }
  console.log(
    `Summary: cards=${cardIdSet.size}, existing_targets=${totalExisting}, already_missing_refs=${missingCount}, protected_excluded=${protectedKeys.size}`
  );

  if (!execute) {
    console.log('Dry-run complete. Re-run with `--execute` BEFORE running the SQL purge migration.');
    return;
  }

  // 5. Execute targeted removals via Supabase Storage API
  let totalRemoved = 0;
  for (const [bucket, items] of existingByBucket.entries()) {
    const paths = items.map((i) => i.path);
    for (let i = 0; i < paths.length; i += REMOVE_BATCH_SIZE) {
      const batch = paths.slice(i, i + REMOVE_BATCH_SIZE);
      const { data, error } = await supabase.storage.from(bucket).remove(batch);
      if (error) {
        throw new Error(`Storage remove failed in bucket ${bucket}: ${error.message}`);
      }
      totalRemoved += Array.isArray(data) ? data.length : batch.length;
    }
  }

  console.log(`Storage cleanup completed successfully. Removed ${totalRemoved} confirmed object(s).`);
}

main().catch((err) => {
  console.error('Storage cleanup aborted:', err);
  process.exit(1);
});