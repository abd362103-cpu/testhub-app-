import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.8";
import admin from "npm:firebase-admin@11.11.0";

const rawServiceAccount = (Deno.env.get("FIREBASE_SERVICE_ACCOUNT") ?? "").trim();
const supabaseUrl = (Deno.env.get("SUPABASE_URL") ?? "").trim();
const supabaseServiceKey = (Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "").trim();
const isDryRun = Deno.args.includes("--dry-run") || (Deno.env.get("DRY_RUN") ?? "").toLowerCase() === "true";

if (!rawServiceAccount) {
  console.error("Error: Missing FIREBASE_SERVICE_ACCOUNT environment variable.");
  Deno.exit(1);
}

if (!supabaseUrl || !supabaseServiceKey) {
  console.error("Error: Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY environment variables.");
  Deno.exit(1);
}

try {
  const parsedCert = JSON.parse(rawServiceAccount);
  if (!admin.apps.length) {
    admin.initializeApp({
      credential: admin.credential.cert(parsedCert),
    });
  }
} catch (err) {
  console.error("Error initializing Firebase Admin SDK:", err);
  Deno.exit(1);
}

const supabaseAdmin = createClient(supabaseUrl, supabaseServiceKey, {
  auth: { persistSession: false, autoRefreshToken: false },
});

async function runIdentitySync() {
  console.log(`[TestHub Identity Sync] Starting identity mapping synchronization (dry_run: ${isDryRun})...`);

  // 1. Fetch all users from Supabase public.users
  const { data: dbUsers, error: dbErr } = await supabaseAdmin
    .from("users")
    .select("id, email, is_admin, created_at");

  if (dbErr || !dbUsers) {
    console.error("Failed to fetch public.users from Supabase:", dbErr);
    Deno.exit(1);
  }

  const emailToDbUserMap = new Map<string, { id: string; is_admin: boolean; email: string }>();
  for (const u of dbUsers) {
    if (u.email && typeof u.email === "string") {
      const normEmail = u.email.trim().toLowerCase();
      if (normEmail && normEmail !== "developer@testhub.local") {
        emailToDbUserMap.set(normEmail, {
          id: String(u.id),
          is_admin: Boolean(u.is_admin),
          email: u.email,
        });
      }
    }
  }

  console.log(`Loaded ${emailToDbUserMap.size} unique developer emails from Supabase public.users.`);

  // 2. Fetch existing mappings in public.user_identity_mappings
  const { data: existingMappings, error: mapErr } = await supabaseAdmin
    .from("user_identity_mappings")
    .select("firebase_uid, user_id");

  if (mapErr) {
    console.error("Failed to fetch existing user_identity_mappings:", mapErr);
    Deno.exit(1);
  }

  const mappedFirebaseUids = new Set<string>();
  const mappedUserIds = new Set<string>();
  for (const m of existingMappings || []) {
    if (m.firebase_uid) mappedFirebaseUids.add(String(m.firebase_uid));
    if (m.user_id) mappedUserIds.add(String(m.user_id));
  }

  console.log(`Loaded ${mappedFirebaseUids.size} existing identity mappings.`);

  // 3. Paginate through Firebase Auth users
  let matchedCount = 0;
  let insertedCount = 0;
  let skippedCount = 0;
  let conflictCount = 0;

  let nextPageToken: string | undefined = undefined;
  do {
    const listResult = await admin.auth().listUsers(1000, nextPageToken);
    const fbUsers = listResult.users;
    nextPageToken = listResult.pageToken;

    for (const fbUser of fbUsers) {
      if (!fbUser.emailVerified || !fbUser.email) {
        continue;
      }

      const fbEmail = fbUser.email.trim().toLowerCase();
      const fbUid = fbUser.uid.trim();

      if (!fbEmail || fbEmail === "developer@testhub.local") {
        continue;
      }

      const dbUser = emailToDbUserMap.get(fbEmail);
      if (!dbUser) {
        continue; // No matching legacy user in Supabase by email
      }

      matchedCount++;

      // Check if already mapped
      if (mappedFirebaseUids.has(fbUid) || mappedUserIds.has(dbUser.id)) {
        skippedCount++;
        continue;
      }

      // Check if fbUid matches dbUser.id directly (already synchronized PK)
      if (fbUid === dbUser.id) {
        skippedCount++;
        continue;
      }

      // Potential conflict check: does dbUser.id already have another mapping?
      if (mappedUserIds.has(dbUser.id)) {
        console.warn(`[Conflict] User ID ${dbUser.id} (${fbEmail}) is already mapped to another Firebase UID.`);
        conflictCount++;
        continue;
      }

      console.log(`[Match Found] Email: ${fbEmail} | Firebase UID: ${fbUid} -> Supabase User ID: ${dbUser.id} (Admin: ${dbUser.is_admin})`);

      if (!isDryRun) {
        const { error: insErr } = await supabaseAdmin.from("user_identity_mappings").insert({
          firebase_uid: fbUid,
          user_id: dbUser.id,
          created_by: "github_action_verified_email_bridge",
        });

        if (insErr) {
          console.error(`Failed to insert mapping for UID ${fbUid} -> User ID ${dbUser.id}:`, insErr);
          conflictCount++;
        } else {
          insertedCount++;
          mappedFirebaseUids.add(fbUid);
          mappedUserIds.add(dbUser.id);
          console.log(`Successfully mapped Firebase UID ${fbUid} to User ID ${dbUser.id}.`);
        }
      } else {
        insertedCount++;
      }
    }
  } while (nextPageToken);

  console.log("\n========================================");
  console.log("TestHub Identity Mapping Sync Summary:");
  console.log(`- Dry Run Mode: ${isDryRun}`);
  console.log(`- Verified Firebase Emails Matched: ${matchedCount}`);
  console.log(`- Mappings Inserted / Ready to Insert: ${insertedCount}`);
  console.log(`- Already Mapped / Skipped: ${skippedCount}`);
  console.log(`- Conflicts / Errors: ${conflictCount}`);
  console.log("========================================");
}

runIdentitySync().catch((err) => {
  console.error("Fatal error during identity sync execution:", err);
  Deno.exit(1);
});
