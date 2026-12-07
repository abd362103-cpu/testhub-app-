-- ============================================================================
-- TestHub Migration 027: Safe Verified JWT Auto-Bridge via user_identity_mappings
-- ============================================================================
-- Strictly Additive & Non-Destructive:
--   1. Preserves public.firebase_uid() and public.user_identity_mappings as
--      hardened in migration 024.
--   2. Never modifies or deletes any Primary Key in public.users.id, preserving
--      all foreign keys (cards, wallets, tasks, proofs, transactions, audits).
--   3. Updates public.sync_verified_user_profile_atomic(text, text) and
--      public.reconcile_firebase_uid_by_verified_email() so that when a
--      cryptographically verified Firebase JWT (email_verified = true) has a
--      single unmapped legacy record in public.users matching the exact lower-
--      trimmed email, it safely inserts a mapping into public.user_identity_mappings
--      (created_by = 'verified_jwt_auto_bridge') without altering public.users.id.
--   4. Strictly rejects (IDENTITY_EMAIL_CONFLICT) any duplicate email rows,
--      unverified JWTs, conflicting existing mappings in user_identity_mappings,
--      or separate user records already occupying the raw Firebase UID.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.sync_verified_user_profile_atomic(
  p_name text DEFAULT NULL,
  p_avatar_url text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_raw_sub text := left(
    trim(COALESCE(
      NULLIF(v_jwt ->> 'sub', ''),
      NULLIF(v_jwt ->> 'user_id', '')
    )),
    128
  );
  v_resolved_uid text := trim(COALESCE(public.firebase_uid(), ''));
  v_uid text;
  v_jwt_email text := lower(trim(COALESCE(v_jwt ->> 'email', '')));
  v_jwt_verified boolean := (lower(trim(COALESCE(v_jwt ->> 'email_verified', ''))) = 'true');
  v_email_match_count integer := 0;
  v_matched_user_id text;
  v_existing_sub_mapping text;
  v_existing_user_mapping text;
  v_verified_mapping text;
  v_bridge_inserted integer := 0;
  v_existing public.users%ROWTYPE;
  v_final_row public.users%ROWTYPE;
  v_default_avatar text := 'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=120&auto=format&fit=crop&q=80';
  v_candidate_name text;
  v_candidate_avatar text;
  v_jwt_picture text;
  v_resolved_name text;
  v_resolved_avatar text;
BEGIN
  IF v_raw_sub = '' OR v_resolved_uid = '' THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  IF NOT v_jwt_verified THEN
    RAISE EXCEPTION 'EMAIL_VERIFICATION_REQUIRED: يجب تفعيل البريد الإلكتروني أولاً قبل مزامنة الحساب.';
  END IF;

  IF v_jwt_email = ''
     OR v_jwt_email = 'developer@testhub.local'
     OR v_jwt_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' THEN
    RAISE EXCEPTION 'VALID_VERIFIED_EMAIL_REQUIRED: لا يحتوي رمز المصادقة على بريد إلكتروني صالح وموثق.';
  END IF;

  -- Deterministic lock order: email lock then raw UID lock (prevents race conditions & deadlocks)
  PERFORM pg_advisory_xact_lock(hashtext('testhub_email_sync_' || v_jwt_email));
  PERFORM pg_advisory_xact_lock(hashtext('testhub_uid_sync_' || v_raw_sub));

  v_uid := v_resolved_uid;

  SELECT count(*)
  INTO v_email_match_count
  FROM public.users u
  WHERE lower(trim(u.email)) = v_jwt_email;

  IF v_email_match_count > 1 THEN
    RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مكرر في أكثر من سجل بقاعدة البيانات. تم إيقاف المزامنة لحماية السجلات.', v_jwt_email;
  END IF;

  IF v_email_match_count = 1 THEN
    SELECT u.id
    INTO v_matched_user_id
    FROM public.users u
    WHERE lower(trim(u.email)) = v_jwt_email
    LIMIT 1;

    IF v_matched_user_id IS NOT NULL AND v_matched_user_id <> v_resolved_uid THEN
      -- Ensure raw Firebase sub is not already mapped to a different user_id
      SELECT m.user_id
      INTO v_existing_sub_mapping
      FROM public.user_identity_mappings m
      WHERE m.firebase_uid = v_raw_sub;

      IF v_existing_sub_mapping IS NOT NULL AND v_existing_sub_mapping <> v_matched_user_id THEN
        RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: معرّف Firebase UID الحالي (%) مربوط مسبقاً بحساب مختلف.', v_raw_sub;
      END IF;

      -- Ensure matched legacy user_id is not already mapped to a different Firebase UID
      SELECT m.firebase_uid
      INTO v_existing_user_mapping
      FROM public.user_identity_mappings m
      WHERE m.user_id = v_matched_user_id;

      IF v_existing_user_mapping IS NOT NULL AND v_existing_user_mapping <> v_raw_sub THEN
        RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مسجل ومربوط مسبقاً بمعرّف هوية (Firebase UID) مختلف. تم إيقاف المزامنة لحماية السجل الأصلي.', v_jwt_email;
      END IF;

      -- Never auto-bridge if a separate user profile already occupies v_raw_sub
      IF EXISTS (
        SELECT 1
        FROM public.users u
        WHERE u.id = v_raw_sub
          AND u.id <> v_matched_user_id
      ) THEN
        RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: معرّف Firebase UID الحالي (%) يمتلك سجلاً مستقلاً لا يطابق السجل المرتبط بالبريد (%).', v_raw_sub, v_jwt_email;
      END IF;

      -- Safe unmapped legacy account: create immutable mapping without touching public.users.id
      INSERT INTO public.user_identity_mappings (firebase_uid, user_id, created_by)
      VALUES (v_raw_sub, v_matched_user_id, 'verified_jwt_auto_bridge')
      ON CONFLICT DO NOTHING;

      GET DIAGNOSTICS v_bridge_inserted = ROW_COUNT;

      SELECT m.user_id
      INTO v_verified_mapping
      FROM public.user_identity_mappings m
      WHERE m.firebase_uid = v_raw_sub;

      IF v_verified_mapping IS DISTINCT FROM v_matched_user_id THEN
        RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: تعذر ربط هوية البريد الإلكتروني (%) بسبب تعارض متزامن.', v_jwt_email;
      END IF;

      IF v_bridge_inserted = 1 AND to_regclass('public.admin_audit_logs') IS NOT NULL THEN
        INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
        VALUES (
          v_matched_user_id,
          'verified_jwt_auto_bridge',
          v_matched_user_id,
          jsonb_build_object(
            'firebase_uid', v_raw_sub,
            'email', v_jwt_email,
            'created_by', 'verified_jwt_auto_bridge'
          )
        );
      END IF;

      v_uid := v_matched_user_id;
    END IF;
  END IF;

  IF v_uid <> v_raw_sub THEN
    PERFORM pg_advisory_xact_lock(hashtext('testhub_uid_sync_' || v_uid));
  END IF;

  v_candidate_name := left(trim(COALESCE(p_name, '')), 100);
  v_candidate_avatar := left(trim(COALESCE(p_avatar_url, '')), 2048);

  IF v_candidate_avatar ~* '^(data:|blob:|javascript:|vbscript:|file:)' OR v_candidate_avatar ~ '\.\.' THEN
    RAISE EXCEPTION 'Invalid avatar URL protocol';
  END IF;

  IF v_candidate_avatar <> ''
     AND v_candidate_avatar !~* '^https?://'
     AND v_candidate_avatar !~ '^[a-zA-Z0-9._/-]+$' THEN
    v_candidate_avatar := '';
  END IF;

  v_jwt_picture := left(trim(COALESCE(v_jwt ->> 'picture', '')), 2048);
  IF v_jwt_picture !~* '^https?://' THEN
    v_jwt_picture := '';
  END IF;

  SELECT * INTO v_existing
  FROM public.users
  WHERE id = v_uid
  FOR UPDATE;

  IF FOUND THEN
    -- Never mutate banned profiles; return authoritative record so client enforces sign-out
    IF COALESCE(v_existing.is_banned, false) THEN
      RETURN to_jsonb(v_existing);
    END IF;

    v_resolved_name := COALESCE(
      NULLIF(v_candidate_name, ''),
      NULLIF(trim(COALESCE(v_existing.name, '')), ''),
      NULLIF(left(trim(COALESCE(v_jwt ->> 'name', '')), 100), ''),
      'مطور TestHub'
    );

    v_resolved_avatar := COALESCE(
      NULLIF(
        CASE
          WHEN trim(COALESCE(v_existing.avatar_url, '')) <> ''
               AND trim(COALESCE(v_existing.avatar_url, '')) <> v_default_avatar
          THEN trim(v_existing.avatar_url)
          ELSE ''
        END,
        ''
      ),
      NULLIF(v_candidate_avatar, ''),
      NULLIF(trim(COALESCE(v_existing.avatar_url, '')), ''),
      NULLIF(v_jwt_picture, ''),
      v_default_avatar
    );

    IF v_existing.email IS DISTINCT FROM v_jwt_email
       OR v_existing.name IS DISTINCT FROM v_resolved_name
       OR v_existing.avatar_url IS DISTINCT FROM v_resolved_avatar
       OR v_existing.is_email_verified IS DISTINCT FROM true THEN
      UPDATE public.users
      SET email = v_jwt_email,
          name = v_resolved_name,
          avatar_url = v_resolved_avatar,
          is_email_verified = true,
          updated_at = now()
      WHERE id = v_uid
      RETURNING * INTO v_final_row;
      RETURN to_jsonb(v_final_row);
    END IF;

    RETURN to_jsonb(v_existing);
  ELSE
    v_resolved_name := COALESCE(
      NULLIF(v_candidate_name, ''),
      NULLIF(left(trim(COALESCE(v_jwt ->> 'name', '')), 100), ''),
      'مطور TestHub'
    );

    v_resolved_avatar := COALESCE(
      NULLIF(v_candidate_avatar, ''),
      NULLIF(v_jwt_picture, ''),
      v_default_avatar
    );

    INSERT INTO public.users (
      id,
      email,
      name,
      avatar_url,
      is_email_verified,
      is_admin,
      is_banned,
      is_restricted,
      is_verified_badge,
      user_badges,
      staff_role,
      staff_permissions,
      trust_score,
      negative_notes_count,
      created_at,
      updated_at
    ) VALUES (
      v_uid,
      v_jwt_email,
      v_resolved_name,
      v_resolved_avatar,
      true,
      false,
      false,
      false,
      false,
      '[]'::jsonb,
      'user',
      '{}'::jsonb,
      100,
      0,
      now(),
      now()
    )
    ON CONFLICT (id) DO NOTHING;

    SELECT * INTO v_final_row
    FROM public.users
    WHERE id = v_uid;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: تعذر إنشاء سجل المستخدم بسبب تعارض في البريد الإلكتروني (%).', v_jwt_email;
    END IF;

    RETURN to_jsonb(v_final_row);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_verified_user_profile_atomic(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_verified_user_profile_atomic(text, text) TO authenticated;

-- Reconcile helper using the same non-destructive verified-email bridge rules
CREATE OR REPLACE FUNCTION public.reconcile_firebase_uid_by_verified_email()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_raw_sub text := left(
    trim(COALESCE(
      NULLIF(v_jwt ->> 'sub', ''),
      NULLIF(v_jwt ->> 'user_id', '')
    )),
    128
  );
  v_caller text := trim(COALESCE(public.firebase_uid(), ''));
  v_jwt_email text := lower(trim(COALESCE(v_jwt ->> 'email', '')));
  v_jwt_verified boolean := (lower(trim(COALESCE(v_jwt ->> 'email_verified', ''))) = 'true');
  v_email_match_count integer := 0;
  v_matched_user_id text;
  v_existing_sub_mapping text;
  v_existing_user_mapping text;
  v_verified_mapping text;
  v_bridge_inserted integer := 0;
  v_caller_row public.users%ROWTYPE;
BEGIN
  IF v_raw_sub = '' OR v_caller = '' OR NOT v_jwt_verified THEN
    RETURN NULL;
  END IF;

  IF v_jwt_email <> ''
     AND v_jwt_email <> 'developer@testhub.local'
     AND v_jwt_email ~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' THEN
    PERFORM pg_advisory_xact_lock(hashtext('testhub_email_sync_' || v_jwt_email));
    PERFORM pg_advisory_xact_lock(hashtext('testhub_uid_sync_' || v_raw_sub));

    SELECT count(*)
    INTO v_email_match_count
    FROM public.users u
    WHERE lower(trim(u.email)) = v_jwt_email;

    IF v_email_match_count > 1 THEN
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مكرر في أكثر من سجل بقاعدة البيانات.', v_jwt_email;
    END IF;

    IF v_email_match_count = 1 THEN
      SELECT u.id
      INTO v_matched_user_id
      FROM public.users u
      WHERE lower(trim(u.email)) = v_jwt_email
      LIMIT 1;

      IF v_matched_user_id IS NOT NULL AND v_matched_user_id <> v_caller THEN
        SELECT m.user_id
        INTO v_existing_sub_mapping
        FROM public.user_identity_mappings m
        WHERE m.firebase_uid = v_raw_sub;

        IF v_existing_sub_mapping IS NOT NULL AND v_existing_sub_mapping <> v_matched_user_id THEN
          RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: معرّف Firebase UID الحالي (%) مربوط مسبقاً بحساب مختلف.', v_raw_sub;
        END IF;

        SELECT m.firebase_uid
        INTO v_existing_user_mapping
        FROM public.user_identity_mappings m
        WHERE m.user_id = v_matched_user_id;

        IF v_existing_user_mapping IS NOT NULL AND v_existing_user_mapping <> v_raw_sub THEN
          RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مسجل ومربوط مسبقاً بمعرّف هوية (Firebase UID) مختلف. تم إيقاف المزامنة وعدم نقل الملكية تلقائياً.', v_jwt_email;
        END IF;

        IF EXISTS (
          SELECT 1
          FROM public.users u
          WHERE u.id = v_raw_sub
            AND u.id <> v_matched_user_id
        ) THEN
          RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: معرّف Firebase UID الحالي (%) يمتلك سجلاً مستقلاً لا يطابق السجل المرتبط بالبريد (%).', v_raw_sub, v_jwt_email;
        END IF;

        INSERT INTO public.user_identity_mappings (firebase_uid, user_id, created_by)
        VALUES (v_raw_sub, v_matched_user_id, 'verified_jwt_auto_bridge')
        ON CONFLICT DO NOTHING;

        GET DIAGNOSTICS v_bridge_inserted = ROW_COUNT;

        SELECT m.user_id
        INTO v_verified_mapping
        FROM public.user_identity_mappings m
        WHERE m.firebase_uid = v_raw_sub;

        IF v_verified_mapping IS DISTINCT FROM v_matched_user_id THEN
          RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: تعذر ربط هوية البريد الإلكتروني (%) بسبب تعارض متزامن.', v_jwt_email;
        END IF;

        IF v_bridge_inserted = 1 AND to_regclass('public.admin_audit_logs') IS NOT NULL THEN
          INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
          VALUES (
            v_matched_user_id,
            'verified_jwt_auto_bridge',
            v_matched_user_id,
            jsonb_build_object(
              'firebase_uid', v_raw_sub,
              'email', v_jwt_email,
              'created_by', 'verified_jwt_auto_bridge'
            )
          );
        END IF;

        v_caller := v_matched_user_id;
      END IF;
    END IF;
  END IF;

  SELECT * INTO v_caller_row FROM public.users WHERE id = v_caller;
  IF FOUND THEN
    RETURN to_jsonb(v_caller_row);
  END IF;

  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_firebase_uid_by_verified_email() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reconcile_firebase_uid_by_verified_email() TO authenticated;

NOTIFY pgrst, 'reload schema';
