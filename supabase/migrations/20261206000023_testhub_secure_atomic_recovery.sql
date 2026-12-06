-- ============================================================================
-- TestHub Migration 023: Secure Atomic Admin Identity Recovery & Key Consumption
-- ============================================================================
-- Guarantees:
--   1. Independent single-use cryptographically strong recovery keys (hashed).
--   2. Atomic PostgreSQL transaction with pg_advisory_xact_lock preventing race conditions.
--   3. Strict validation: is_admin = true, is_banned = false, exactly one matching record.
--   4. Idempotent re-execution safety and zero mutation of public.users.id.
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.admin_recovery_keys (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  key_hash text NOT NULL UNIQUE,
  target_user_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  is_consumed boolean NOT NULL DEFAULT false,
  consumed_at timestamptz,
  consumed_by_uid text,
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.admin_recovery_keys ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.admin_recovery_keys FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.secure_link_admin_identity(
  p_firebase_uid text,
  p_recovery_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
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

  -- Consistent atomic advisory lock preventing concurrent race conditions
  PERFORM pg_advisory_xact_lock(hashtext('testhub_secure_link_admin_identity_' || v_clean_uid));

  -- Hash the provided recovery key securely using sha256
  v_key_hash := encode(digest(v_clean_key, 'sha256'), 'hex');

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

  -- 2. Validate target admin user record with strict conditions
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

  -- 3. Check if firebase_uid is already mapped to another user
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

  -- 5. Atomically insert/upsert identity mapping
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

REVOKE ALL ON FUNCTION public.secure_link_admin_identity(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.secure_link_admin_identity(text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';
