// ============================================================================
// Supabase Edge Function: admin-sync-action
// Server-Side Synchronized Admin/Moderation Actions Across Supabase DB, Storage & Auth
// ============================================================================

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.8";

const supabaseUrl = (Deno.env.get("SUPABASE_URL") ?? "").trim();
const supabaseServiceKey = (Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "").trim();
const supabaseAdmin =
  supabaseUrl && supabaseServiceKey
    ? createClient(supabaseUrl, supabaseServiceKey, {
        auth: { persistSession: false, autoRefreshToken: false },
      })
    : null;

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function isUuid(value: string): boolean {
  return UUID_REGEX.test(value.trim());
}

const allowedOrigins = (
  Deno.env.get("ALLOWED_ORIGINS") ??
  Deno.env.get("APP_ORIGIN") ??
  ""
)
  .split(",")
  .map((o) => o.trim())
  .filter(Boolean);

function isTrustedAppOrigin(origin: string): boolean {
  if (!origin) return true;
  if (allowedOrigins.length === 0) {
    return true;
  }
  if (allowedOrigins.includes(origin) || allowedOrigins.includes("*")) {
    return true;
  }
  try {
    const host = new URL(origin).hostname.toLowerCase();
    return (
      host === "localhost" ||
      host === "127.0.0.1" ||
      host.endsWith(".run.app") ||
      host.endsWith(".web.app") ||
      host.endsWith(".firebaseapp.com") ||
      host.endsWith(".vercel.app")
    );
  } catch {
    return false;
  }
}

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

  if (isTrustedAppOrigin(origin)) {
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

async function listStorageFilesRecursively(
  bucket: "public-assets" | "proofs",
  folderPrefix: string,
  depth = 0
): Promise<string[]> {
  if (!supabaseAdmin || !folderPrefix || depth > 10) return [];
  const collected: string[] = [];
  let offset = 0;
  const pageSize = 1000;

  while (true) {
    const { data, error } = await supabaseAdmin.storage.from(bucket).list(folderPrefix, {
      limit: pageSize,
      offset,
    });
    if (error || !Array.isArray(data) || data.length === 0) {
      break;
    }

    for (const entry of data) {
      if (!entry?.name || entry.name === ".emptyFolderPlaceholder") continue;
      const fullPath = `${folderPrefix}/${entry.name}`;
      if (entry.id === null) {
        const nested = await listStorageFilesRecursively(bucket, fullPath, depth + 1);
        collected.push(...nested);
      } else {
        collected.push(fullPath);
      }
    }

    if (data.length < pageSize) {
      break;
    }
    offset += pageSize;
  }

  return collected;
}

async function removeStorageFoldersForUids(
  bucket: "public-assets" | "proofs",
  uids: string[]
): Promise<number> {
  if (!supabaseAdmin || uids.length === 0) return 0;
  const allFilePaths = new Set<string>();

  for (const uid of uids) {
    const cleanUid = uid.replace(/^\/+|\/+$/g, "");
    if (!cleanUid) continue;
    const files = await listStorageFilesRecursively(bucket, cleanUid);
    for (const filePath of files) {
      allFilePaths.add(filePath);
    }
  }

  const pathsArray = Array.from(allFilePaths);
  if (pathsArray.length === 0) return 0;

  let removed = 0;
  for (let i = 0; i < pathsArray.length; i += 100) {
    const chunk = pathsArray.slice(i, i + 100);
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

interface CallerUserRow {
  id: string;
  email: string;
  is_admin: boolean;
  is_banned: boolean;
  is_restricted: boolean;
  is_email_verified: boolean;
  staff_role: string | null;
  staff_permissions: Record<string, unknown> | null;
}

interface VerifiedAuthUser {
  id: string;
  email?: string | null;
  email_confirmed_at?: string | null;
  is_anonymous?: boolean;
  app_metadata?: Record<string, unknown>;
}

async function resolveCallerUser(authUser: VerifiedAuthUser): Promise<{
  user: CallerUserRow | null;
  resolvedCallerId: string;
  errorCode?: string;
  errorMessage?: string;
}> {
  if (!supabaseAdmin) {
    return {
      user: null,
      resolvedCallerId: "",
      errorCode: "SERVER_NOT_CONFIGURED",
      errorMessage: "Server configuration error",
    };
  }

  const rawUid = String(authUser?.id || "").trim();
  const tokenEmail = String(authUser?.email || "").trim().toLowerCase();
  const isEmailVerified = Boolean(authUser?.email_confirmed_at);

  if (!rawUid || !tokenEmail || !isEmailVerified) {
    return {
      user: null,
      resolvedCallerId: rawUid,
      errorCode: "CALLER_UNVERIFIED",
      errorMessage: "CALLER_UNVERIFIED: يجب تأكيد البريد الإلكتروني في نظام المصادقة أولاً.",
    };
  }

  const selectCols =
    "id, email, is_admin, is_banned, is_restricted, is_email_verified, staff_role, staff_permissions";

  // 1. Strict lookup via user_identity_mappings (explicitly linked identities only)
  const { data: mappingRow } = await supabaseAdmin
    .from("user_identity_mappings")
    .select("user_id")
    .eq("firebase_uid", rawUid)
    .maybeSingle();

  if (mappingRow?.user_id) {
    const mappedId = String(mappingRow.user_id).trim();
    const { data: mappedUser } = await supabaseAdmin
      .from("users")
      .select(selectCols)
      .eq("id", mappedId)
      .maybeSingle();
    if (mappedUser) {
      const rowEmail = String(mappedUser.email || "").trim().toLowerCase();
      if (rowEmail && rowEmail !== tokenEmail) {
        return {
          user: null,
          resolvedCallerId: String(mappedUser.id),
          errorCode: "CALLER_EMAIL_MISMATCH",
          errorMessage: "CALLER_EMAIL_MISMATCH: البريد الإلكتروني للجلسة لا يطابق السجل المربوط.",
        };
      }
      return { user: mappedUser as CallerUserRow, resolvedCallerId: String(mappedUser.id) };
    }
  }

  // 2. Direct match on public.users.id = rawUid (NEVER fall back to unmapped email lookup!)
  const { data: directUser } = await supabaseAdmin
    .from("users")
    .select(selectCols)
    .eq("id", rawUid)
    .maybeSingle();

  if (directUser) {
    const rowEmail = String(directUser.email || "").trim().toLowerCase();
    if (rowEmail && rowEmail !== tokenEmail) {
      return {
        user: null,
        resolvedCallerId: String(directUser.id),
        errorCode: "CALLER_EMAIL_MISMATCH",
        errorMessage: "CALLER_EMAIL_MISMATCH: البريد الإلكتروني للجلسة لا يطابق سجل المستخدم.",
      };
    }
    return { user: directUser as CallerUserRow, resolvedCallerId: String(directUser.id) };
  }

  return {
    user: null,
    resolvedCallerId: rawUid,
    errorCode: "CALLER_NOT_FOUND",
    errorMessage:
      `CALLER_NOT_FOUND: لم يتم العثور على سجل الحساب المنفذ (${rawUid}) في public.users أو user_identity_mappings.`,
  };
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

  if (!supabaseAdmin) {
    return new Response(
      JSON.stringify({ error: "Server configuration error: missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY" }),
      {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }
    );
  }

  try {
    const authHeader = req.headers.get("Authorization");
    if (!authHeader || !authHeader.startsWith("Bearer ")) {
      return new Response(JSON.stringify({ error: "Missing or invalid authorization header" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const accessToken = authHeader.slice(7).trim();
    if (!accessToken) {
      return new Response(JSON.stringify({ error: "Empty Supabase Auth session token" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const {
      data: { user: authUser },
      error: authErr,
    } = await supabaseAdmin.auth.getUser(accessToken);

    if (authErr || !authUser) {
      return new Response(JSON.stringify({ error: "Invalid or expired Supabase Auth session token" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    if (Boolean(authUser.is_anonymous) || authUser.app_metadata?.provider === "anonymous") {
      return new Response(JSON.stringify({ error: "Anonymous accounts are not permitted" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const callerResolution = await resolveCallerUser(authUser);
    if (!callerResolution.user) {
      return new Response(
        JSON.stringify({
          error: callerResolution.errorMessage || "CALLER_NOT_FOUND",
          code: callerResolution.errorCode || "CALLER_NOT_FOUND",
        }),
        {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        }
      );
    }

    const callerUser = callerResolution.user;
    const resolvedCallerId = callerResolution.resolvedCallerId;

    if (callerUser.is_banned) {
      return new Response(
        JSON.stringify({
          error: "CALLER_BANNED: حساب المنفذ محظور ولا يمكنه تنفيذ إجراءات إدارية.",
          code: "CALLER_BANNED",
        }),
        {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        }
      );
    }

    if (!callerUser.is_email_verified) {
      return new Response(
        JSON.stringify({
          error: "CALLER_UNVERIFIED: حساب المنفذ غير مفعّل في قاعدة البيانات.",
          code: "CALLER_UNVERIFIED",
        }),
        {
          status: 403,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        }
      );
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
        return new Response(
          JSON.stringify({
            error: "CALLER_NOT_ADMIN: حذف حسابات المستخدمين متاح للأدمن الرئيسي فقط.",
            code: "CALLER_NOT_ADMIN",
          }),
          {
            status: 403,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          }
        );
      }

      const targetUserId = String(body.target_user_id || body.targetUserId || "").trim();
      if (!targetUserId || targetUserId === resolvedCallerId) {
        return new Response(JSON.stringify({ error: "Invalid target_user_id" }), {
          status: 400,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const { data: rpcData, error: rpcErr } = await supabaseAdmin.rpc(
        "admin_delete_user_atomic",
        {
          p_target_user_id: targetUserId,
        }
      );

      if (rpcErr || !rpcData) {
        return new Response(
          JSON.stringify({ error: rpcErr?.message || "Atomic user deletion failed" }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }

      const mappedUids: string[] = Array.isArray(rpcData.firebase_uids)
        ? rpcData.firebase_uids.map((u: unknown) => String(u || "").trim()).filter(Boolean)
        : [targetUserId];
      const allCleanupUids = Array.from(new Set([targetUserId, ...mappedUids]));

      const removedPublicManifest = await removeStorageManifest(
        "public-assets",
        rpcData.public_asset_urls ?? rpcData.public_asset_paths
      );
      const removedProofsManifest = await removeStorageManifest(
        "proofs",
        rpcData.proof_storage_paths
      );
      const removedPublicFolders = await removeStorageFoldersForUids(
        "public-assets",
        allCleanupUids
      );
      const removedProofFolders = await removeStorageFoldersForUids("proofs", allCleanupUids);

      let authUsersDeleted = 0;
      const targetEmail = typeof rpcData.email === "string" ? rpcData.email.trim().toLowerCase() : "";

      if (targetEmail !== "abd362103@gmail.com") {
        for (const uid of allCleanupUids) {
          if (!isUuid(uid)) continue;
          try {
            const { error: delAuthErr } = await supabaseAdmin.auth.admin.deleteUser(uid);
            if (!delAuthErr) {
              authUsersDeleted += 1;
            }
          } catch (authDelErr: any) {
            console.warn(`Supabase Auth deleteUser warning (${uid}):`, authDelErr?.message || authDelErr);
          }
        }
      }

      if (!rpcData.already_missing) {
        await supabaseAdmin
          .from("admin_audit_logs")
          .insert({
            actor_id: resolvedCallerId,
            action_type: "admin_delete_user",
            target_user_id: targetUserId,
            details: {
              email: targetEmail || null,
              auth_users_deleted: authUsersDeleted,
              storage_removed: {
                public_assets: removedPublicManifest + removedPublicFolders,
                proofs: removedProofsManifest + removedProofFolders,
              },
            },
          })
          .then(() => {}, () => {});
      }

      return new Response(
        JSON.stringify({
          success: true,
          deleted: true,
          user_id: targetUserId,
          auth_users_deleted: authUsersDeleted,
          storage_removed: {
            public_assets: removedPublicManifest + removedPublicFolders,
            proofs: removedProofsManifest + removedProofFolders,
          },
        }),
        { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    if (action === "update_user_moderation") {
      if (!canModerateUsers) {
        return new Response(
          JSON.stringify({
            error: "CALLER_INSUFFICIENT_PERMISSION: صلاحية moderate_users مطلوبة.",
            code: "CALLER_INSUFFICIENT_PERMISSION",
          }),
          {
            status: 403,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          }
        );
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
        return new Response(
          JSON.stringify({
            error: "CALLER_NOT_ADMIN: تعديل صلاحية الأدمن متاح للأدمن الرئيسي فقط.",
            code: "CALLER_NOT_ADMIN",
          }),
          {
            status: 403,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          }
        );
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

      let authUsersUpdated = 0;
      const targetEmail =
        typeof rpcData.email === "string"
          ? rpcData.email.trim().toLowerCase()
          : typeof rpcData.user?.email === "string"
            ? rpcData.user.email.trim().toLowerCase()
            : "";

      if (nextIsBanned !== null && targetEmail !== "abd362103@gmail.com") {
        const mappedUids: string[] = Array.isArray(rpcData.firebase_uids)
          ? rpcData.firebase_uids.map((u: unknown) => String(u || "").trim()).filter(Boolean)
          : [targetUserId];
        const allTargetUids = Array.from(new Set([targetUserId, ...mappedUids]));

        for (const uid of allTargetUids) {
          if (!isUuid(uid)) continue;
          try {
            const { error: updAuthErr } = await supabaseAdmin.auth.admin.updateUserById(uid, {
              ban_duration: nextIsBanned ? "876000h" : "none",
            });
            if (!updAuthErr) {
              authUsersUpdated += 1;
            }
          } catch (authUpdErr: any) {
            console.warn(`Supabase Auth updateUserById warning (${uid}):`, authUpdErr?.message || authUpdErr);
          }
        }
      }

      return new Response(
        JSON.stringify({
          success: true,
          user: rpcData.user,
          auth_users_updated: authUsersUpdated,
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
            JSON.stringify({
              error: "CALLER_NOT_ADMIN: حذف هذا التطبيق متاح للمالك أو للأدمن/المشرف المخوّل فقط.",
              code: "CALLER_NOT_ADMIN",
            }),
            { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }
        if (!isAdmin && callerUser.is_restricted) {
          return new Response(
            JSON.stringify({
              error: "CALLER_RESTRICTED: الحسابات المقيدة لا يمكنها حذف التطبيقات.",
              code: "CALLER_RESTRICTED",
            }),
            { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
          );
        }
      } else if (!canManageCards) {
        return new Response(
          JSON.stringify({
            error: "CALLER_NOT_ADMIN: صلاحية manage_cards مطلوبة لحذف البطاقة.",
            code: "CALLER_NOT_ADMIN",
          }),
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
        return new Response(
          JSON.stringify({
            error: "CALLER_INSUFFICIENT_PERMISSION: صلاحية manage_cards مطلوبة.",
            code: "CALLER_INSUFFICIENT_PERMISSION",
          }),
          {
            status: 403,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          }
        );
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
  } catch (err: any) {
    return new Response(
      JSON.stringify({ error: String(err?.message || "Internal server error") }),
      {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }
    );
  }
});
