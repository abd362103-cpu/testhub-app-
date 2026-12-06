// ============================================================================
// Supabase Edge Function: link-identity
// Hardened Identity Linking: Cryptographic Firebase ID Token Verification + Atomic RPC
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

    const recoveryKey = typeof body.recovery_key === "string" ? body.recovery_key.trim() : "";
    if (!recoveryKey || recoveryKey.length < 16 || recoveryKey.length > 256) {
      return new Response(JSON.stringify({ error: "Valid recovery key is required" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // 1. Cryptographically verify Firebase ID Token (RS256 + revocation check)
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

    const signInProvider = decodedToken.firebase?.sign_in_provider;
    if (signInProvider === "anonymous") {
      return new Response(JSON.stringify({ error: "Anonymous accounts are not permitted" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const newFirebaseUid = (decodedToken.uid || "").trim();
    const verifiedEmail = (decodedToken.email || "").trim();
    const emailVerified = Boolean(decodedToken.email_verified);
    if (!newFirebaseUid || !verifiedEmail || !emailVerified) {
      return new Response(JSON.stringify({ error: "Verified email and UID are required" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // 2. Invoke atomic PostgreSQL RPC via service_role only (never accepts client target_user_id)
    const { data: rpcData, error: rpcErr } = await supabaseAdmin.rpc("secure_link_admin_identity", {
      p_firebase_uid: newFirebaseUid,
      p_recovery_key: recoveryKey,
    });

    if (rpcErr || !rpcData) {
      const errMsg = rpcErr?.message || "Atomic identity linking failed";
      const status = errMsg.includes("RECOVERY_KEY_INVALID")
        ? 401
        : errMsg.includes("IDENTITY_MAPPING_CONFLICT")
          ? 409
          : errMsg.includes("ADMIN_RECORD_INVALID")
            ? 403
            : 400;
      const safeErrorCode = errMsg.includes("RECOVERY_KEY_INVALID")
        ? "RECOVERY_KEY_INVALID"
        : errMsg.includes("IDENTITY_MAPPING_CONFLICT")
          ? "IDENTITY_MAPPING_CONFLICT"
          : errMsg.includes("ADMIN_RECORD_INVALID")
            ? "ADMIN_RECORD_INVALID"
            : "IDENTITY_LINK_REJECTED";
      return new Response(JSON.stringify({ error: safeErrorCode }), {
        status,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    return new Response(JSON.stringify(rpcData), {
      status: 200,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch {
    return new Response(JSON.stringify({ error: "Internal server error" }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
