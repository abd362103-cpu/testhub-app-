import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { buildMergedAuthenticatedClaims } from '../functions/src/claims';

export const EXPECTED_FIREBASE_PROJECT_ID = 'testhub-50e79';

export interface FirebaseAuthUserLike {
  uid: string;
  email?: string;
  customClaims?: Record<string, unknown>;
}

export interface FirebaseAuthAdminClient {
  listUsers(
    maxResults?: number,
    pageToken?: string
  ): Promise<{
    users: FirebaseAuthUserLike[];
    pageToken?: string;
  }>;
  setCustomUserClaims(uid: string, customUserClaims: Record<string, unknown>): Promise<void>;
}

export interface BackfillResult {
  dryRun: boolean;
  totalScanned: number;
  updatedCount: number;
  skippedAlreadySetCount: number;
  failedCount: number;
  failures: Array<{ uid: string; reason: string }>;
}

/**
 * Paginates through ALL Firebase Auth users and merges `{ role: 'authenticated' }`
 * into customClaims without deleting users, altering emails/UIDs, or granting admin.
 */
export async function backfillAuthenticatedRoleClaims(
  authClient: FirebaseAuthAdminClient,
  options?: { dryRun?: boolean; batchSize?: number }
): Promise<BackfillResult> {
  const dryRun = Boolean(options?.dryRun);
  const batchSize = Math.min(1000, Math.max(1, options?.batchSize ?? 1000));

  let pageToken: string | undefined = undefined;
  let totalScanned = 0;
  let updatedCount = 0;
  let skippedAlreadySetCount = 0;
  const failures: Array<{ uid: string; reason: string }> = [];

  do {
    const page = await authClient.listUsers(batchSize, pageToken);
    for (const user of page.users) {
      totalScanned += 1;
      const { claims, changed } = buildMergedAuthenticatedClaims(user.customClaims);
      if (!changed) {
        skippedAlreadySetCount += 1;
        continue;
      }
      if (dryRun) {
        updatedCount += 1;
        continue;
      }
      try {
        await authClient.setCustomUserClaims(user.uid, claims);
        updatedCount += 1;
      } catch (err) {
        failures.push({
          uid: user.uid,
          reason: err instanceof Error ? err.message : String(err || 'Unknown error'),
        });
      }
    }
    pageToken = page.pageToken;
  } while (pageToken);

  return {
    dryRun,
    totalScanned,
    updatedCount,
    skippedAlreadySetCount,
    failedCount: failures.length,
    failures,
  };
}

function loadServiceAccountFromEnv(): Record<string, unknown> {
  const rawInline = (process.env.FIREBASE_SERVICE_ACCOUNT || '').trim();
  const credentialsFilePath = (process.env.GOOGLE_APPLICATION_CREDENTIALS || '').trim();

  let jsonText = '';
  if (rawInline) {
    if (rawInline.startsWith('{')) {
      jsonText = rawInline;
    } else if (fs.existsSync(rawInline)) {
      jsonText = fs.readFileSync(rawInline, 'utf8');
    } else {
      const decoded = Buffer.from(rawInline, 'base64').toString('utf8');
      if (!decoded.trim().startsWith('{')) {
        throw new Error(
          'FIREBASE_SERVICE_ACCOUNT must be raw JSON, base64-encoded JSON, or an existing file path.'
        );
      }
      jsonText = decoded;
    }
  } else if (credentialsFilePath) {
    if (!fs.existsSync(credentialsFilePath)) {
      throw new Error(`GOOGLE_APPLICATION_CREDENTIALS file not found: ${credentialsFilePath}`);
    }
    jsonText = fs.readFileSync(credentialsFilePath, 'utf8');
  } else {
    throw new Error(
      'Missing Firebase Admin credentials. Set FIREBASE_SERVICE_ACCOUNT or GOOGLE_APPLICATION_CREDENTIALS in your environment.'
    );
  }

  const parsed = JSON.parse(jsonText) as Record<string, unknown>;
  if (parsed.project_id !== EXPECTED_FIREBASE_PROJECT_ID) {
    throw new Error(
      `Project ID mismatch: expected "${EXPECTED_FIREBASE_PROJECT_ID}", received "${String(parsed.project_id || '')}". Aborting.`
    );
  }
  return parsed;
}

async function runCli(): Promise<void> {
  const dryRun = process.argv.includes('--dry-run');
  const serviceAccount = loadServiceAccountFromEnv();

  const require = createRequire(import.meta.url);
  const functionsAdminPath = path.resolve(process.cwd(), 'functions/node_modules/firebase-admin');
  const adminModule = fs.existsSync(functionsAdminPath)
    ? require(functionsAdminPath)
    : require('firebase-admin');

  if (!adminModule.apps || adminModule.apps.length === 0) {
    adminModule.initializeApp({
      credential: adminModule.credential.cert(serviceAccount),
      projectId: EXPECTED_FIREBASE_PROJECT_ID,
    });
  }

  const authClient = adminModule.auth() as FirebaseAuthAdminClient;
  const result = await backfillAuthenticatedRoleClaims(authClient, { dryRun });

  console.log(
    JSON.stringify(
      {
        projectId: EXPECTED_FIREBASE_PROJECT_ID,
        ...result,
      },
      null,
      2
    )
  );

  if (result.failedCount > 0) {
    process.exitCode = 1;
  }
}

const isDirectExecution =
  typeof process !== 'undefined' &&
  Array.isArray(process.argv) &&
  process.argv[1] &&
  path.resolve(process.argv[1]) === path.resolve(import.meta.filename || '');

if (isDirectExecution) {
  runCli().catch((err) => {
    console.error('Backfill failed:', err instanceof Error ? err.message : String(err));
    process.exit(1);
  });
}
