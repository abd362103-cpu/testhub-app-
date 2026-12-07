// ============================================================================
// Supabase Edge Function: admin-sync-action
// Server-Side Synchronized Admin/Moderation Actions Across Supabase & Firebase Auth
// ============================================================================

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.8";
import admin from "npm:firebase-admin@11.11.0";

const rawServiceAccount = (Deno.env.get("FIREBASE_SERVICE_ACCOUNT") ?? "").trim();
let serviceAccountProjectId = "";
let firebaseInitError: string | null = null;

if (!rawServiceAccount) {
  firebaseInitError = "Missing FIREBASE_SERVICE_ACCOUNT secret";
} else {
  try {
    const parsed = JSON.parse(rawServiceAccount);
    if (
      !parsed ||
      typeof parsed !== "object" ||
      !parsed.project_id ||
      !parsed.private_key ||
      !parsed.client_email
    ) {
      firebaseInitError = "Invalid FIREBASE_SERVICE_ACCOUNT certificate fields";
    } else {
      serviceAccountProjectId = String(parsed.project_id).trim();
      if (!admin.apps.length) {
        admin.initializeApp({
          credential: admin.credential.cert(parsed),
        });
      }
    }
  } catch {
    firebaseInitError = "Malformed FIREBASE_SERVICE_ACCOUNT JSON";
  }
}

const expectedProjectId = (
  Deno.env.get("FIREBASE_PROJECT_ID") ||
  serviceAccountProjectId ||
  "testhub-50e79"
).trim();

const supabaseUrl = (Deno.env.get("SUPABASE_URL") ?? "").trim();
const supabaseServiceKey = (Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "").trim();
const supabaseAdmin =
  supabaseUrl && supabaseServiceKey
    ? createClient(supabaseUrl, supabaseServiceKey, {
        auth: { persistSession: false, autoRefreshToken: false },
      })
    : null;

const allowedOrigins = (
  Deno.env.get("ALLOWED_ORIGINS") ??
  Deno.env.get("APP_ORIGIN") ??
  ""
)
  .split(",")
  .map((o) => o.trim())
  .filter(Boolean);

function buildCorsHeaders(req: Request): { headers: Record<string, string>; originAllowed: boolean } {
  const origin = (req.headers.get("Origin") || "").trim();
  const headers: Record<string, string> = {
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };

  if (!origin) {
    return { headers, originAllowed: true };
  }

  if (allowedOrigins.includes(origin)) {
    headers["Access-Control-Allow-Origin"] = origin;
    return { headers, originAllowed: true };
  }

  return { headers, originAllowed: false };
}

function extractRelativeStoragePath(rawPath: string, bucket: "public-assets" | "proofs"): string | null {
  const trimmed = rawPath.trim();
  if (!trimmed || trimmed.startsWith("data:") || trimmed.startsWith("blob:")) return null;

  if (!trimmed.startsWith("http://") && !trimmed.startsWith("https://")) {
    const clean = trimmed.replace(/^\/+/, "");
    if (clean.startsWith(`${bucket}/`)) {
      return clean.slice(bucket.length + 1);
    }
    return clean;
  }

  const markerPublic = `/storage/v1/object/public/${bucket}/`;
  const markerSign = `/storage/v1/object/sign/${bucket}/`;
  const markerAuth = `/storage/v1/object/authenticated/${bucket}/`;

  for (const marker of [markerPublic, markerSign, markerAuth]) {
    const idx = trimmed.indexOf(marker);
    if (idx !== -1) {
      const rest = trimmed.slice(idx + marker.length).split("?")[0];
      try {
        return decodeURIComponent(rest);
      } catch {
        return rest;
      }
    }
  }
  return null;
}

async function removeStorageManifest(
  bucket: "public-assets" | "proofs",
  rawPaths: unknown
): Promise<number> {
  if (!supabaseAdmin || !Array.isArray(rawPaths) || rawPaths.length === 0) return 0;
  const uniquePaths = Array.from(
    new Set(
      rawPaths
        .map((p) => (typeof p === "string" ? extractRelativeStoragePath(p, bucket) : null))
        .filter((p): p is string => Boolean(p))
    )
  );
  if (uniquePaths.length === 0) return 0;

  let removed = 0;
  for (let i = 0; i < uniquePaths.length; i += 100) {
    const chunk = uniquePaths.slice(i, i + 100);
    const { error } = await supabaseAdmin.storage.from(bucket).remove(chunk);
    if (!error) {
      removed += chunk.length;
    }
  }
  return removed;
}

function resolveOptionalBoolean(
  body: Record<string, unknown>,
  snakeKey: string,
  camelKey: string
): boolean | null {
  if (typeof body[snakeKey] === "boolean") return body[snakeKey] as boolean;
  if (typeof body[camelKey] === "boolean") return body[camelKey] as boolean;
  return null;
}

serve(async (req) => {
  const { headers: corsHeaders, originAllowed } = buildCorsHeaders(req);

  if (req.method === "OPTIONS") {
    if (!originAllowed) {
      return new Response("Forbidden origin", { status: 403, headers: corsHeaders });
    }
    return new Response("ok", { headers: corsHeaders });
  }

  if (!originAllowed) {
    return new Response(JSON.stringify({ error: "Origin not allowed" }), {
      status: 403,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "Method not allowed" }), {
      status: 405,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  if (firebaseInitError || !supabaseAdmin) {
    return new Response(JSON.stringify({ error: "Server configuration error" }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  try {
    const authHeader = req.headers.get("Authorization");
    if (!authHeader || !authHeader.startsWith("Bearer ")) {
      return new Response(JSON.stringify({ error: "Missing or invalid authorization header" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const idToken = authHeader.slice(7).trim();
    if (!idToken) {
      return new Response(JSON.stringify({ error: "Empty Firebase ID Token" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    let decodedToken;
    try {
      decodedToken = await admin.auth().verifyIdToken(idToken, true);
    } catch {
      return new Response(JSON.stringify({ error: "Invalid or expired Firebase ID Token" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const expectedIssuer = `https://securetoken.google.com/${expectedProjectId}`;
    if (decodedToken.aud !== expectedProjectId || decodedToken.iss !== expectedIssuer) {
      return new Response(JSON.stringify({ error: "Firebase token project mismatch" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    if (decodedToken.firebase?.sign_in_provider === "anonymous") {
      return new Response(JSON.stringify({ error: "Anonymous accounts are not permitted" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const rawCallerUid = (decodedToken.uid || "").trim();
    if (!rawCallerUid || !Boolean(decodedToken.email_verified)) {
      return new Response(JSON.stringify({ error: "Verified Firebase authentication required" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Resolve mapped user_id if the caller uses a bridged Firebase UID
    let resolvedCallerId = rawCallerUid;
    const { data: mappingRow } = await supabaseAdmin
      .from("user_identity_mappings")
      .select("user_id")
      .eq("firebase_uid", rawCallerUid)
      .maybeSingle();
    if (mappingRow?.user_id) {
      resolvedCallerId = String(mappingRow.user_id).trim();
    }

    const { data: callerUser, error: callerErr } = await supabaseAdmin
      .from("users")
      .select("id, is_admin, is_banned, is_restricted, is_email_verified, staff_role, staff_permissions")
      .eq("id", resolvedCallerId)
      .maybeSingle();

    if (callerErr || !callerUser || callerUser.is_banned || !callerUser.is_email_verified) {
      return new Response(JSON.stringify({ error: "Forbidden: active verified account required" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const isAdmin = Boolean(callerUser.is_admin);
    const isActiveStaff =
      !callerUser.is_restricted &&
      (callerUser.staff_role === "supervisor" || callerUser.staff_role === "moderator");
    const staffPerms =
      callerUser.staff_permissions && typeof callerUser.staff_permissions === "object"
        ? (callerUser.staff_permissions as Record<string, unknown>)
        : {};
    const canModerateUsers = isAdmin || (isActiveStaff && staffPerms.moderate_users === true);
    const canManageCards = isAdmin || (isActiveStaff && staffPerms.manage_cards === true);

    let body: Record<string, unknown> = {};
    try {
      const parsedBody = await req.json();
      if (!parsedBody || typeof parsedBody !== "object" || Array.isArray(parsedBody)) {
        throw new Error("Invalid body");
      }
      body = parsedBody as Record<string, unknown>;
    } catch {
      return new Response(JSON.stringify({ error: "Invalid JSON request body" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const action = typeof body.action === "string" ? body.action.trim() : "";

    if (action === "delete_user") {
      if (!isAdmin) {
        return new Response(JSON.stringify({ error: "Forbidden: admin role required" }), {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const targetUserId = String(body.target_user_id || body.targetUserId || "").trim();
      if (!targetUserId || targetUserId === resolvedCallerId) {
        return new Response(JSON.stringify({ error: "Invalid target_user_id" }), {
          status: 400,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const { data: rpcData, error: rpcErr } = await supabaseAdmin.rpc("admin_delete_user_atomic", {
        p_target_user_id: targetUserId,
        p_actor_id: resolvedCallerId,
      });

      if (rpcErr || !rpcData) {
        return new Response(
          JSON.stringify({ error: rpcErr?.message || "Atomic user deletion failed" }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }

      const removedPublic = await removeStorageManifest(
        "public-assets",
        rpcData.public_asset_urls ?? rpcData.public_asset_paths
      );
      const removedProofs = await removeStorageManifest("proofs", rpcData.proof_storage_paths);

      const firebaseUids: string[] = Array.isArray(rpcData.firebase_uids)
        ? rpcData.firebase_uids.map((u: unknown) => String(u || "").trim()).filter(Boolean)
        : [targetUserId];

      let firebaseUsersDeleted = 0;
      const deletedSet = new Set<string>();
      for (const uid of firebaseUids) {
        try {
          await admin.auth().deleteUser(uid);
          deletedSet.add(uid);
          firebaseUsersDeleted += 1;
        } catch (fbErr: any) {
          if (fbErr?.code !== "auth/user-not-found") {
            console.warn(`Firebase deleteUser warning (${uid}):`, fbErr?.message || fbErr);
          }
        }
      }

      const targetEmail = typeof rpcData.email === "string" ? rpcData.email.trim().toLowerCase() : "";
      if (targetEmail && targetEmail !== "abd362103@gmail.com") {
        try {
          const userByEmail = await admin.auth().getUserByEmail(targetEmail);
          if (userByEmail?.uid && !deletedSet.has(userByEmail.uid)) {
            await admin.auth().deleteUser(userByEmail.uid);
            firebaseUsersDeleted += 1;
          }
        } catch (fbErr: any) {
          if (fbErr?.code !== "auth/user-not-found") {
            console.warn(`Firebase getUserByEmail/deleteUser fallback warning:`, fbErr?.message || fbErr);
          }
        }
      }

      return new Response(
        JSON.stringify({
          success: true,
          deleted: true,
          user_id: targetUserId,
          firebase_users_deleted: firebaseUsersDeleted,
          storage_removed: {
            public_assets: removedPublic,
            proofs: removedProofs,
          },
        }),
        { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    if (action === "update_user_moderation") {
      if (!canModerateUsers) {
        return new Response(JSON.stringify({ error: "Forbidden: moderate_users permission required" }), {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const targetUserId = String(body.target_user_id || body.targetUserId || "").trim();
      if (!targetUserId || targetUserId === resolvedCallerId) {
        return new Response(JSON.stringify({ error: "Invalid target_user_id" }), {
          status: 400,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const nextIsAdmin = resolveOptionalBoolean(body, "is_admin", "isAdmin");
      const nextIsBanned = resolveOptionalBoolean(body, "is_banned", "isBanned");
      const nextIsRestricted = resolveOptionalBoolean(body, "is_restricted", "isRestricted");

      if (nextIsAdmin !== null && !isAdmin) {
        return new Response(JSON.stringify({ error: "Forbidden: only admin can alter is_admin" }), {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const { data: rpcData, error: rpcErr } = await supabaseAdmin.rpc(
        "admin_update_user_moderation_atomic",
        {
          p_target_user_id: targetUserId,
          p_is_admin: nextIsAdmin,
          p_is_banned: nextIsBanned,
          p_is_restricted: nextIsRestricted,
          p_actor_id: resolvedCallerId,
        }
      );

      if (rpcErr || !rpcData) {
        return new Response(
          JSON.stringify({ error: rpcErr?.message || "Atomic user moderation failed" }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }

      let firebaseUsersUpdated = 0;
      if (nextIsBanned !== null) {
        const firebaseUids: string[] = Array.isArray(rpcData.firebase_uids)
          ? rpcData.firebase_uids.map((u: unknown) => String(u || "").trim()).filter(Boolean)
          : [targetUserId];
        const updatedSet = new Set<string>();

        for (const uid of firebaseUids) {
          try {
            await admin.auth().updateUser(uid, { disabled: nextIsBanned });
            if (nextIsBanned) {
              await admin.auth().revokeRefreshTokens(uid);
            }
            updatedSet.add(uid);
            firebaseUsersUpdated += 1;
          } catch (fbErr: any) {
            if (fbErr?.code !== "auth/user-not-found") {
              console.warn(`Firebase updateUser/revoke warning (${uid}):`, fbErr?.message || fbErr);
            }
          }
        }

        const targetEmail =
          typeof rpcData.email === "string"
            ? rpcData.email.trim().toLowerCase()
            : typeof rpcData.user?.email === "string"
              ? rpcData.user.email.trim().toLowerCase()
              : "";
        if (firebaseUsersUpdated === 0 && targetEmail && targetEmail !== "abd362103@gmail.com") {
          try {
            const fbUser = await admin.auth().getUserByEmail(targetEmail);
            if (fbUser?.uid && !updatedSet.has(fbUser.uid)) {
              await admin.auth().updateUser(fbUser.uid, { disabled: nextIsBanned });
              if (nextIsBanned) {
                await admin.auth().revokeRefreshTokens(fbUser.uid);
              }
              firebaseUsersUpdated += 1;
            }
          } catch (fbErr: any) {
            if (fbErr?.code !== "auth/user-not-found") {
              console.warn(`Firebase getUserByEmail/updateUser warning:`, fbErr?.message || fbErr);
            }
          }
        }
      }

      return new Response(
        JSON.stringify({
          success: true,
          user: rpcData.user,
          firebase_users_updated: firebaseUsersUpdated,
        }),
        { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    if (action === "delete_card") {
      const cardId = String(body.card_id || body.cardId || "").trim();
      if (!cardId) {
        return new Response(JSON.stringify({ error: "card_id is required" }), {
          status: 400,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const { data: cardRow } = await supabaseAdmin
        .from("cards")
        .select("id, owner_id, app_name")
        .eq("id", cardId)
        .maybeSingle();

      if (cardRow) {
        const isOwner = cardRow.owner_id === resolvedCallerId;
        if (!canManageCards && !isOwner) {
          return new Response(
            JSON.stringify({ error: "Forbidden: card owner or manage_cards permission required" }),
            { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }
        if (!isAdmin && callerUser.is_restricted) {
          return new Response(
            JSON.stringify({ error: "Forbidden: restricted accounts cannot delete applications" }),
            { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }
      } else if (!canManageCards) {
        return new Response(
          JSON.stringify({ error: "Forbidden: manage_cards permission required" }),
          { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }

      const { data: rpcData, error: rpcErr } = await supabaseAdmin.rpc(
        "delete_card_with_cascade_atomic",
        { p_card_id: cardId }
      );

      if (rpcErr || !rpcData) {
        return new Response(
          JSON.stringify({ error: rpcErr?.message || "Atomic card deletion failed" }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }

      const previousIconUrl =
        typeof rpcData.previous_icon_url === "string" ? rpcData.previous_icon_url : "";
      const removedPublic = await removeStorageManifest(
        "public-assets",
        previousIconUrl ? [previousIconUrl] : []
      );
      const removedProofs = await removeStorageManifest("proofs", rpcData.proof_storage_paths);

      if (canManageCards && !rpcData.already_missing) {
        await supabaseAdmin
          .from("admin_audit_logs")
          .insert({
            actor_id: resolvedCallerId,
            action_type: isAdmin ? "admin_delete_card" : "staff_delete_card",
            target_user_id: cardRow?.owner_id ?? rpcData.owner_id ?? null,
            target_card_id: cardId,
            details: {
              app_name: cardRow?.app_name || null,
              released_stars: Number(rpcData.released_stars ?? 0),
              storage_removed: { public_assets: removedPublic, proofs: removedProofs },
            },
          })
          .then(() => {}, () => {});
      }

      return new Response(
        JSON.stringify({
          success: true,
          ...rpcData,
          storage_removed: {
            public_assets: removedPublic,
            proofs: removedProofs,
          },
        }),
        { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    if (action === "cleanup_card_storage") {
      if (!canManageCards) {
        return new Response(JSON.stringify({ error: "Forbidden: manage_cards permission required" }), {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const removedPublic = await removeStorageManifest("public-assets", body.public_asset_paths);
      const removedProofs = await removeStorageManifest("proofs", body.proof_storage_paths);

      return new Response(
        JSON.stringify({
          success: true,
          storage_removed: {
            public_assets: removedPublic,
            proofs: removedProofs,
          },
        }),
        { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    return new Response(JSON.stringify({ error: "Unsupported admin sync action" }), {
      status: 400,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch {
    return new Response(JSON.stringify({ error: "Internal server error" }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
