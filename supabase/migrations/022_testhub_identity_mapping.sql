-- ============================================================================
-- TestHub Migration 022 (Hardened): Secure Identity Mapping (UID-to-UserId Bridge)
-- ============================================================================
-- Guarantees:
--   1. Zero modification of existing primary key IDs in public.users.
--   2. Preserves all foreign key relationships (cards, wallets, tasks, proofs,
--      transactions, notifications, reviews, audits) without breaking CASCADE rules.
--   3. Introduces public.user_identity_mappings table to securely map a new
--      Firebase UID to an existing Supabase user record ID.
--   4. Overrides public.firebase_uid() to transparently resolve through the
--      mapping table, ensuring all RLS policies, triggers, and RPCs seamlessly
--      resolve to the correct user record and inherit admin/staff privileges.
--   5. Hardens public.admin_link_identity() against arbitrary overwrites, requiring
--      explicit authorization (p_allow_overwrite = true), preventing conflicting
--      mappings, and adding comprehensive audit logging.
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.user_identity_mappings (
  firebase_uid text PRIMARY KEY,
  user_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by text,
  CONSTRAINT uidx_user_identity_mappings_user_id UNIQUE (user_id)
);

ALTER TABLE public.user_identity_mappings ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.user_identity_mappings FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE ON TABLE public.user_identity_mappings TO authenticated;

DROP POLICY IF EXISTS "Allow users to read own identity mapping" ON public.user_identity_mappings;
CREATE POLICY "Allow users to read own identity mapping"
  ON public.user_identity_mappings
  FOR SELECT
  TO authenticated
  USING (firebase_uid = public.firebase_uid() OR user_id = public.firebase_uid() OR public.is_app_admin());

DROP POLICY IF EXISTS "Allow admins to manage identity mappings" ON public.user_identity_mappings;
CREATE POLICY "Allow admins to manage identity mappings"
  ON public.user_identity_mappings
  FOR ALL
  TO authenticated
  USING (public.is_app_admin())
  WITH CHECK (public.is_app_admin());

-- Update public.firebase_uid() to resolve through user_identity_mappings if present
CREATE OR REPLACE FUNCTION public.firebase_uid()
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_raw_sub text := left(trim(COALESCE(auth.jwt() ->> 'sub', '')), 128);
  v_mapped_id text;
BEGIN
  IF v_raw_sub = '' THEN
    RETURN NULL;
  END IF;

  -- Resolve mapped user_id if an identity mapping exists
  SELECT user_id
  INTO v_mapped_id
  FROM public.user_identity_mappings
  WHERE firebase_uid = v_raw_sub;

  IF v_mapped_id IS NOT NULL THEN
    RETURN v_mapped_id;
  END IF;

  RETURN v_raw_sub;
END;
$$;

-- Secure admin linking function (idempotent, protected against unauthorized overwrites, audit-logged)
CREATE OR REPLACE FUNCTION public.admin_link_identity(
  p_firebase_uid text,
  p_target_user_id text,
  p_allow_overwrite boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := COALESCE(public.firebase_uid(), auth.jwt() ->> 'sub', 'admin');
  v_target_user public.users%ROWTYPE;
  v_existing_mapping text;
  v_clean_uid text := trim(COALESCE(p_firebase_uid, ''));
  v_clean_target text := trim(COALESCE(p_target_user_id, ''));
BEGIN
  IF v_clean_uid = '' OR v_clean_target = '' THEN
    RAISE EXCEPTION 'Firebase UID and target user ID are required';
  END IF;

  IF NOT public.is_app_admin() AND current_setting('testhub.internal_call', true) <> 'on' THEN
    RAISE EXCEPTION 'Forbidden: admin access required to link identity mapping';
  END IF;

  SELECT * INTO v_target_user FROM public.users WHERE id = v_clean_target;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Target user record not found: %', v_clean_target;
  END IF;

  -- Check if firebase_uid is already mapped
  SELECT user_id INTO v_existing_mapping
  FROM public.user_identity_mappings
  WHERE firebase_uid = v_clean_uid;

  IF v_existing_mapping IS NOT NULL THEN
    IF v_existing_mapping = v_clean_target THEN
      -- Idempotent: already correctly mapped
      RETURN jsonb_build_object(
        'linked', true,
        'already_existed', true,
        'firebase_uid', v_clean_uid,
        'user_id', v_clean_target,
        'email', v_target_user.email
      );
    ELSIF NOT p_allow_overwrite THEN
      RAISE EXCEPTION 'IDENTITY_MAPPING_CONFLICT: Firebase UID is already mapped to user record (%). Overwrite not allowed without explicit authorization (p_allow_overwrite = true).', v_existing_mapping;
    END IF;
  END IF;

  -- Check if target user_id is already mapped to another firebase_uid
  IF EXISTS (SELECT 1 FROM public.user_identity_mappings WHERE user_id = v_clean_target AND firebase_uid <> v_clean_uid) THEN
    RAISE EXCEPTION 'IDENTITY_MAPPING_CONFLICT: Target user record is already mapped to a different Firebase UID.';
  END IF;

  INSERT INTO public.user_identity_mappings (firebase_uid, user_id, created_by)
  VALUES (v_clean_uid, v_clean_target, v_caller)
  ON CONFLICT (firebase_uid) DO UPDATE
  SET user_id = EXCLUDED.user_id,
      created_by = EXCLUDED.created_by
  WHERE p_allow_overwrite;

  IF to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
    VALUES (
      v_caller,
      'link_identity_mapping',
      v_clean_target,
      jsonb_build_object('firebase_uid', v_clean_uid, 'email', v_target_user.email, 'overwrite', p_allow_overwrite)
    );
  END IF;

  RETURN jsonb_build_object(
    'linked', true,
    'firebase_uid', v_clean_uid,
    'user_id', v_clean_target,
    'email', v_target_user.email
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_link_identity(text, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_link_identity(text, text, boolean) TO authenticated;

NOTIFY pgrst, 'reload schema';
