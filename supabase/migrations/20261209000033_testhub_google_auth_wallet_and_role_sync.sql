-- ============================================================================
-- TestHub Migration 033: Google Auth Role Enforcement & Auto-Wallet Creation
-- ============================================================================
-- Strictly Additive & Non-Destructive:
--   1. Preserves all design/UI/star settings (`app_ui_settings`,
--      `star_system_settings`) and existing RLS helper signatures without
--      dropping RLS-referenced functions.
--   2. Adds an AFTER INSERT trigger on `public.users` (`trg_users_auto_create_wallet`)
--      so every newly registered user automatically receives a `public.user_wallets`
--      record without granting direct client INSERT/UPDATE privileges on wallets.
--   3. Updates `public.sync_verified_user_profile_atomic(text, text)` (preserving
--      all Migration 027 verified-JWT bridge & conflict rules) to:
--        - Enforce `authenticated` role (reject `anon` / invalid role claims).
--        - Atomically ensure `public.user_wallets` exists via `ensure_user_wallet`.
--   4. Adds non-PII `public.get_auth_context_diagnostics()` RPC to verify live
--      Supabase Third-Party Auth role recognition (`authenticated` vs `anon`)
--      without exposing any `public.users` data to `anon`.
--   5. Reaffirms zero `anon` privileges on `public.users` and `public.user_wallets`.
-- ============================================================================

-- ============================================================================
-- SECTION 1: Automatic Wallet Creation Trigger & Idempotent Backfill
-- ============================================================================

CREATE OR REPLACE FUNCTION public.trg_users_ensure_wallet()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.id IS NOT NULL AND trim(NEW.id) <> '' THEN
    INSERT INTO public.user_wallets (user_id)
    VALUES (NEW.id)
    ON CONFLICT (user_id) DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_users_auto_create_wallet ON public.users;
CREATE TRIGGER trg_users_auto_create_wallet
  AFTER INSERT ON public.users
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_users_ensure_wallet();

INSERT INTO public.user_wallets (user_id)
SELECT u.id
FROM public.users u
ON CONFLICT (user_id) DO NOTHING;

-- ============================================================================
-- SECTION 2: Harden sync_verified_user_profile_atomic (Role + Auto-Wallet)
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
  v_auth_role text := lower(trim(COALESCE(auth.role(), '')));
  v_jwt_role text := lower(trim(COALESCE(v_jwt ->> 'role', '')));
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
  IF v_auth_role = 'anon' OR current_user = 'anon' THEN
    RAISE EXCEPTION 'AUTH_ROLE_NOT_AUTHENTICATED: رفضت قاعدة البيانات المزامنة لأن الطلب وصل بدور anon بدل authenticated. تأكد من إضافة Custom Claim ("role": "authenticated") في Firebase وتفعيل Third-Party Auth في Supabase.';
  END IF;

  IF v_jwt_role <> '' AND v_jwt_role <> 'authenticated' THEN
    RAISE EXCEPTION 'INVALID_JWT_ROLE_CLAIM: قيمة role داخل رمز المصادقة (%) غير صالحة؛ المطلوب authenticated.', v_jwt_role;
  END IF;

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
        RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مسجل ومربوط مسبقاً بمعرّف هوية (Firebase UID) مختلف. تم إيقاف المزامنة لحماية السجل الأصلي.', v_jwt_email;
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
    PERFORM public.ensure_user_wallet(v_uid);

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

    PERFORM public.ensure_user_wallet(v_uid);

    RETURN to_jsonb(v_final_row);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_verified_user_profile_atomic(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_verified_user_profile_atomic(text, text) TO authenticated;

-- ============================================================================
-- SECTION 3: Non-PII Auth Context Diagnostics RPC (Verify Role & Wallet Sync)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_auth_context_diagnostics()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_auth_role text := COALESCE(auth.role(), '');
  v_uid text := NULLIF(trim(COALESCE(public.firebase_uid(), '')), '');
  v_is_auth boolean := (lower(trim(v_auth_role)) = 'authenticated' AND v_uid IS NOT NULL);
  v_profile_exists boolean := false;
  v_wallet_exists boolean := false;
BEGIN
  IF v_is_auth THEN
    SELECT EXISTS (SELECT 1 FROM public.users u WHERE u.id = v_uid) INTO v_profile_exists;
    SELECT EXISTS (SELECT 1 FROM public.user_wallets w WHERE w.user_id = v_uid) INTO v_wallet_exists;
  END IF;

  RETURN jsonb_build_object(
    'pg_role', current_user::text,
    'auth_role', v_auth_role,
    'jwt_role_claim', NULLIF(trim(COALESCE(v_jwt ->> 'role', '')), ''),
    'has_sub', (NULLIF(trim(COALESCE(v_jwt ->> 'sub', '')), '') IS NOT NULL),
    'email_verified', (lower(trim(COALESCE(v_jwt ->> 'email_verified', ''))) = 'true'),
    'has_resolved_uid', (v_uid IS NOT NULL),
    'profile_exists', v_profile_exists,
    'wallet_exists', v_wallet_exists
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_auth_context_diagnostics() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_auth_context_diagnostics() TO anon, authenticated;

-- ============================================================================
-- SECTION 4: Reaffirm Strict Non-Anon Table Privileges & Reload Schema Cache
-- ============================================================================

REVOKE ALL ON TABLE public.users FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.users TO authenticated;

REVOKE ALL ON TABLE public.user_wallets FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.user_wallets TO authenticated;

NOTIFY pgrst, 'reload schema';
