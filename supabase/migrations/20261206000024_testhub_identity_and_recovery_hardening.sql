-- ============================================================================
-- TestHub Migration 024: Identity Mapping, Recovery RPC & Diagnostic Audit Hardening
-- ============================================================================
-- Strictly Idempotent & Non-Destructive (zero DELETE / TRUNCATE / ID mutation).
-- Fixes verified vulnerabilities and compatibility gaps from 022 & 023:
--   1. Restores JWT `user_id` fallback inside public.firebase_uid() while
--      keeping user_identity_mappings resolution intact.
--   2. Restricts public.secure_link_admin_identity(text, text) EXECUTE
--      exclusively to service_role (revoking PUBLIC, anon, authenticated).
--   3. Fixes SET search_path = public, extensions, pg_temp on
--      secure_link_admin_identity so extensions.digest(..., 'sha256') resolves
--      reliably on hosted Supabase PostgreSQL.
--   4. Locks both recovery key hash and Firebase UID atomically to close
--      cross-UID concurrent race attempts on a single-use recovery key.
--   5. Tightens public.user_identity_mappings table DML privileges for
--      authenticated to SELECT only (writes go through SECURITY DEFINER RPCs).
--   6. Adds read-only admin diagnostic RPC:
--      public.admin_audit_identity_and_storage_summary()
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- 1. Hardened public.firebase_uid() preserving both `sub` and `user_id` claims
CREATE OR REPLACE FUNCTION public.firebase_uid()
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_raw_sub text := left(
    trim(COALESCE(
      NULLIF(auth.jwt() ->> 'sub', ''),
      NULLIF(auth.jwt() ->> 'user_id', '')
    )),
    128
  );
  v_mapped_id text;
BEGIN
  IF v_raw_sub IS NULL OR v_raw_sub = '' THEN
    RETURN NULL;
  END IF;

  IF to_regclass('public.user_identity_mappings') IS NOT NULL THEN
    SELECT user_id
    INTO v_mapped_id
    FROM public.user_identity_mappings
    WHERE firebase_uid = v_raw_sub;

    IF v_mapped_id IS NOT NULL THEN
      RETURN v_mapped_id;
    END IF;
  END IF;

  RETURN v_raw_sub;
END;
$$;

REVOKE ALL ON FUNCTION public.firebase_uid() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.firebase_uid() TO anon, authenticated, service_role;

-- 2. Defense-in-depth table privileges & read policy for user_identity_mappings
REVOKE ALL ON TABLE public.user_identity_mappings FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.user_identity_mappings FROM authenticated;
GRANT SELECT ON TABLE public.user_identity_mappings TO authenticated;

DROP POLICY IF EXISTS "Allow users to read own identity mapping" ON public.user_identity_mappings;
CREATE POLICY "Allow users to read own identity mapping"
  ON public.user_identity_mappings
  FOR SELECT
  TO authenticated
  USING (
    firebase_uid = left(trim(COALESCE(NULLIF(auth.jwt() ->> 'sub', ''), NULLIF(auth.jwt() ->> 'user_id', ''), '')), 128)
    OR user_id = public.firebase_uid()
    OR public.is_app_admin()
  );

-- 3. Harden secure_link_admin_identity:
--    - SET search_path = public, extensions, pg_temp (pgcrypto digest compatibility)
--    - Dual deterministic advisory locks (key_hash + firebase_uid)
--    - EXECUTE restricted strictly to service_role
CREATE OR REPLACE FUNCTION public.secure_link_admin_identity(
  p_firebase_uid text,
  p_recovery_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
  v_clean_uid text := trim(COALESCE(p_firebase_uid, ''));
  v_clean_key text := trim(COALESCE(p_recovery_key, ''));
  v_key_hash text;
  v_key_row public.admin_recovery_keys%ROWTYPE;
  v_admin_count integer := 0;
  v_user_row public.users%ROWTYPE;
  v_existing_mapping text;
  v_existing_user_mapping text;
BEGIN
  IF v_clean_uid = '' OR v_clean_key = '' THEN
    RAISE EXCEPTION 'RECOVERY_VALIDATION_ERROR: Firebase UID and recovery key are required.';
  END IF;

  -- Hash the provided recovery key securely using SHA-256
  v_key_hash := encode(digest(v_clean_key, 'sha256'), 'hex');

  -- Consistent atomic advisory locks preventing cross-UID & same-UID race conditions
  PERFORM pg_advisory_xact_lock(hashtext('testhub_recovery_key_' || v_key_hash));
  PERFORM pg_advisory_xact_lock(hashtext('testhub_secure_link_admin_identity_' || v_clean_uid));

  -- 1. Fetch and lock the recovery key
  SELECT * INTO v_key_row
  FROM public.admin_recovery_keys
  WHERE key_hash = v_key_hash
    AND is_consumed = false
    AND expires_at > now()
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'RECOVERY_KEY_INVALID: مفتاح الاسترداد غير صالح أو منتهي الصلاحية أو مستهلك مسبقاً.';
  END IF;

  -- 2. Validate target admin user record with strict conditions (must remain untouched legacy PK)
  SELECT count(*) INTO v_admin_count
  FROM public.users
  WHERE id = v_key_row.target_user_id
    AND is_admin = true
    AND COALESCE(is_banned, false) = false;

  IF v_admin_count <> 1 THEN
    RAISE EXCEPTION 'ADMIN_RECORD_INVALID: سجل المدير المستهدف غير موجود أو غير صالح أو متعارض.';
  END IF;

  SELECT * INTO v_user_row
  FROM public.users
  WHERE id = v_key_row.target_user_id;

  -- 3. Check if firebase_uid is already mapped
  SELECT user_id INTO v_existing_mapping
  FROM public.user_identity_mappings
  WHERE firebase_uid = v_clean_uid;

  IF v_existing_mapping IS NOT NULL THEN
    IF v_existing_mapping = v_key_row.target_user_id THEN
      -- Idempotent: already correctly linked
      RETURN jsonb_build_object(
        'success', true,
        'already_existed', true,
        'firebase_uid', v_clean_uid,
        'user_id', v_key_row.target_user_id,
        'email', v_user_row.email
      );
    ELSE
      RAISE EXCEPTION 'IDENTITY_MAPPING_CONFLICT: Firebase UID is already mapped to a different user record.';
    END IF;
  END IF;

  -- 4. Check if target user_id is already mapped to a different firebase_uid
  SELECT firebase_uid INTO v_existing_user_mapping
  FROM public.user_identity_mappings
  WHERE user_id = v_key_row.target_user_id;

  IF v_existing_user_mapping IS NOT NULL AND v_existing_user_mapping <> v_clean_uid THEN
    RAISE EXCEPTION 'IDENTITY_MAPPING_CONFLICT: User record is already mapped to a different Firebase UID.';
  END IF;

  -- 5. Atomically insert identity mapping (never mutating public.users.id)
  INSERT INTO public.user_identity_mappings (firebase_uid, user_id, created_by)
  VALUES (v_clean_uid, v_key_row.target_user_id, 'secure_recovery_key_atomic')
  ON CONFLICT (firebase_uid) DO NOTHING;

  -- 6. Consume the recovery key atomically (single-use enforcement)
  UPDATE public.admin_recovery_keys
  SET is_consumed = true,
      consumed_at = now(),
      consumed_by_uid = v_clean_uid
  WHERE id = v_key_row.id;

  -- 7. Audit log
  IF to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
    VALUES (
      v_key_row.target_user_id,
      'secure_admin_identity_recovery',
      v_key_row.target_user_id,
      jsonb_build_object('firebase_uid', v_clean_uid, 'email', v_user_row.email)
    );
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'linked', true,
    'firebase_uid', v_clean_uid,
    'user_id', v_key_row.target_user_id,
    'email', v_user_row.email
  );
END;
$$;

REVOKE ALL ON FUNCTION public.secure_link_admin_identity(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.secure_link_admin_identity(text, text) TO service_role;

-- 4. Read-Only Admin/Service Diagnostic RPC (Zero Mutations, Zero Key/Hash Exposure)
CREATE OR REPLACE FUNCTION public.admin_audit_identity_and_storage_summary()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, storage, pg_temp
AS $$
DECLARE
  v_duplicate_emails jsonb;
  v_admins jsonb;
  v_mappings_count bigint := 0;
  v_recovery_keys_summary jsonb;
  v_orphan_records jsonb;
  v_storage_buckets jsonb;
  v_storage_objects_summary jsonb;
  v_unreferenced_storage jsonb;
BEGIN
  IF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
     AND COALESCE(auth.role(), '') <> 'service_role'
     AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin or service_role access required';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'normalized_email', grp.norm_email,
    'count', grp.cnt,
    'user_ids', grp.ids
  )), '[]'::jsonb)
  INTO v_duplicate_emails
  FROM (
    SELECT
      lower(trim(u.email)) AS norm_email,
      count(*) AS cnt,
      array_agg(u.id ORDER BY u.created_at ASC) AS ids
    FROM public.users u
    WHERE u.email IS NOT NULL AND trim(u.email) <> ''
    GROUP BY lower(trim(u.email))
    HAVING count(*) > 1
  ) grp;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', u.id,
    'email', u.email,
    'is_email_verified', u.is_email_verified,
    'is_banned', u.is_banned,
    'created_at', u.created_at
  ) ORDER BY u.created_at ASC), '[]'::jsonb)
  INTO v_admins
  FROM public.users u
  WHERE u.is_admin = true;

  SELECT count(*) INTO v_mappings_count
  FROM public.user_identity_mappings;

  SELECT jsonb_build_object(
    'total', count(*),
    'active_unconsumed', count(*) FILTER (WHERE is_consumed = false AND expires_at > now()),
    'consumed', count(*) FILTER (WHERE is_consumed = true),
    'expired_unconsumed', count(*) FILTER (WHERE is_consumed = false AND expires_at <= now())
  )
  INTO v_recovery_keys_summary
  FROM public.admin_recovery_keys;

  SELECT jsonb_build_object(
    'cards_without_owner', (
      SELECT count(*) FROM public.cards c
      WHERE NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = c.owner_id)
    ),
    'wallets_without_user', (
      SELECT count(*) FROM public.user_wallets w
      WHERE NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = w.user_id)
    ),
    'tasks_without_card_or_users', (
      SELECT count(*) FROM public.individual_test_tasks t
      WHERE NOT EXISTS (SELECT 1 FROM public.cards c WHERE c.id = t.card_id)
         OR NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = t.tester_id)
         OR NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = t.app_owner_id)
    ),
    'proofs_without_task', (
      SELECT count(*) FROM public.individual_proofs p
      WHERE NOT EXISTS (SELECT 1 FROM public.individual_test_tasks t WHERE t.id = p.task_id)
    ),
    'notifications_without_user', (
      SELECT count(*) FROM public.notifications n
      WHERE NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = n.user_id)
    )
  )
  INTO v_orphan_records;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', b.id,
    'name', b.name,
    'public', b.public,
    'file_size_limit', b.file_size_limit,
    'allowed_mime_types', b.allowed_mime_types
  ) ORDER BY b.id), '[]'::jsonb)
  INTO v_storage_buckets
  FROM storage.buckets b;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'bucket_id', s.bucket_id,
    'object_count', s.obj_count,
    'total_bytes', s.total_bytes
  ) ORDER BY s.bucket_id), '[]'::jsonb)
  INTO v_storage_objects_summary
  FROM (
    SELECT
      o.bucket_id,
      count(*) AS obj_count,
      COALESCE(sum(COALESCE((o.metadata ->> 'size')::bigint, 0)), 0) AS total_bytes
    FROM storage.objects o
    GROUP BY o.bucket_id
  ) s;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'bucket_id', uo.bucket_id,
    'unreferenced_count', uo.unreferenced_count
  ) ORDER BY uo.bucket_id), '[]'::jsonb)
  INTO v_unreferenced_storage
  FROM (
    SELECT
      o.bucket_id,
      count(*) AS unreferenced_count
    FROM storage.objects o
    WHERE o.bucket_id IN ('public-assets', 'proofs', 'chat-uploads', 'group-proofs')
      AND NOT EXISTS (
        SELECT 1 FROM public.users u
        WHERE u.avatar_url LIKE '%' || o.name || '%'
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.cards c
        WHERE c.app_icon_url LIKE '%' || o.name || '%'
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.individual_proofs ip
        WHERE ip.storage_path = o.name OR ip.storage_path = o.bucket_id || '/' || o.name
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.individual_proof_attempts ipa
        WHERE ipa.storage_path = o.name OR ipa.storage_path = o.bucket_id || '/' || o.name
      )
    GROUP BY o.bucket_id
  ) uo;

  RETURN jsonb_build_object(
    'audited_at', now(),
    'duplicate_emails', v_duplicate_emails,
    'admin_accounts', v_admins,
    'identity_mappings_count', v_mappings_count,
    'recovery_keys_summary', v_recovery_keys_summary,
    'orphan_records', v_orphan_records,
    'storage_buckets', v_storage_buckets,
    'storage_objects_summary', v_storage_objects_summary,
    'unreferenced_storage_summary', v_unreferenced_storage
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_audit_identity_and_storage_summary() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_audit_identity_and_storage_summary() TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
