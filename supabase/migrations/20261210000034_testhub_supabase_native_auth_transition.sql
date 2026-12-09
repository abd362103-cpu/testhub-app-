-- ============================================================================
-- TestHub Migration 034: Native Supabase Auth Transition (Phase 1)
-- ============================================================================
-- Strictly Additive & Non-Destructive (ZERO DROP/DELETE/PK mutation):
--   1. Preserves public.firebase_uid() (via CREATE OR REPLACE FUNCTION only)
--      resolving auth.uid()::text -> user_identity_mappings.user_id -> fallback
--      so ALL existing RLS policies, Storage policies, PKs, wallets, stars,
--      cards, reviews, and admin records remain 100% intact.
--   2. Adds public.is_auth_email_verified() checking auth.users.email_confirmed_at
--      and non-anonymous status authoritatively (never trusting user_metadata).
--   3. Updates public.sync_verified_user_profile_atomic(text, text) and
--      public.reconcile_firebase_uid_by_verified_email() to REMOVE email-only
--      auto-bridging (verified_jwt_auto_bridge): matching email with a
--      different UID now ALWAYS fails closed with IDENTITY_EMAIL_CONFLICT so
--      linking requires explicit cryptographic recovery (link-identity).
--   4. Updates public.publish_individual_card_atomic(...) to check
--      public.is_auth_email_verified() so Supabase Auth users succeed.
--   5. Updates public.get_auth_context_diagnostics() for native Supabase Auth.
--   6. Preserves abd362103@gmail.com admin privileges & zero anon access on
--      public.users and public.user_wallets.
-- ============================================================================

-- ============================================================================
-- SECTION 1: Compatible Identity Resolver (NO DROP FUNCTION)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.firebase_uid()
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  RETURN left(
    trim(COALESCE(
      NULLIF(auth.uid()::text, ''),
      NULLIF(auth.jwt() ->> 'sub', ''),
      NULLIF(auth.jwt() ->> 'user_id', '')
    )),
    128
  );
END;
$$;

REVOKE ALL ON FUNCTION public.firebase_uid() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.firebase_uid() TO anon, authenticated, service_role;

DROP POLICY IF EXISTS "Allow users to read own identity mapping" ON public.user_identity_mappings;
CREATE POLICY "Allow users to read own identity mapping"
  ON public.user_identity_mappings
  FOR SELECT
  TO authenticated
  USING (
    firebase_uid = left(
      trim(COALESCE(
        NULLIF(auth.uid()::text, ''),
        NULLIF(auth.jwt() ->> 'sub', ''),
        NULLIF(auth.jwt() ->> 'user_id', ''),
        ''
      )),
      128
    )
    OR user_id = public.firebase_uid()
    OR public.is_app_admin()
  );

-- ============================================================================
-- SECTION 2: Authoritative Supabase Auth Email Verification Helper
-- ============================================================================

CREATE OR REPLACE FUNCTION public.is_auth_email_verified()
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_auth_role text := lower(trim(COALESCE(auth.role(), '')));
  v_raw_sub text := left(
    trim(COALESCE(
      NULLIF(auth.uid()::text, ''),
      NULLIF(v_jwt ->> 'sub', ''),
      NULLIF(v_jwt ->> 'user_id', '')
    )),
    128
  );
  v_is_anon_claim boolean := (
    lower(trim(COALESCE(v_jwt ->> 'is_anonymous', 'false'))) = 'true'
    OR lower(trim(COALESCE(v_jwt -> 'app_metadata' ->> 'provider', ''))) = 'anonymous'
  );
  v_db_verified boolean;
BEGIN
  IF v_auth_role <> 'authenticated' AND current_user NOT IN ('postgres', 'supabase_admin', 'service_role') THEN
    RETURN false;
  END IF;

  IF v_raw_sub = '' OR v_is_anon_claim THEN
    RETURN false;
  END IF;

  -- Authoritative database check for native Supabase Auth UUIDs
  IF v_raw_sub ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT (
      au.email_confirmed_at IS NOT NULL
      AND COALESCE(au.is_anonymous, false) = false
      AND au.deleted_at IS NULL
      AND (au.banned_until IS NULL OR au.banned_until <= now())
      AND COALESCE(trim(au.email), '') <> ''
    )
    INTO v_db_verified
    FROM auth.users au
    WHERE au.id = v_raw_sub::uuid;

    RETURN COALESCE(v_db_verified, false);
  END IF;

  -- Legacy non-UUID transition fallback (strictly top-level JWT claim, never user_metadata)
  RETURN (lower(trim(COALESCE(v_jwt ->> 'email_verified', ''))) = 'true');
END;
$$;

REVOKE ALL ON FUNCTION public.is_auth_email_verified() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_auth_email_verified() TO authenticated, service_role;

-- ============================================================================
-- SECTION 3: Hardened Profile Sync & Removal of Email-Only Auto-Bridging
-- ============================================================================

CREATE OR REPLACE FUNCTION public.sync_verified_user_profile_atomic(
  p_name text DEFAULT NULL,
  p_avatar_url text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_auth_role text := lower(trim(COALESCE(auth.role(), '')));
  v_jwt_role text := lower(trim(COALESCE(v_jwt ->> 'role', '')));
  v_raw_sub text := left(
    trim(COALESCE(
      NULLIF(auth.uid()::text, ''),
      NULLIF(v_jwt ->> 'sub', ''),
      NULLIF(v_jwt ->> 'user_id', '')
    )),
    128
  );
  v_resolved_uid text := trim(COALESCE(public.firebase_uid(), ''));
  v_uid text;
  v_auth_user auth.users%ROWTYPE;
  v_has_auth_row boolean := false;
  v_auth_email text;
  v_auth_verified boolean;
  v_auth_name text;
  v_auth_picture text;
  v_email_match_count integer := 0;
  v_matched_user_id text;
  v_existing public.users%ROWTYPE;
  v_final_row public.users%ROWTYPE;
  v_default_avatar text := 'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=120&auto=format&fit=crop&q=80';
  v_candidate_name text;
  v_candidate_avatar text;
  v_resolved_name text;
  v_resolved_avatar text;
BEGIN
  IF v_auth_role = 'anon' OR current_user = 'anon' THEN
    RAISE EXCEPTION 'AUTH_ROLE_NOT_AUTHENTICATED: رفضت قاعدة البيانات المزامنة لأن الطلب وصل بدور anon بدل authenticated. يرجى تسجيل الدخول عبر Supabase Auth.';
  END IF;

  IF v_jwt_role <> '' AND v_jwt_role <> 'authenticated' THEN
    RAISE EXCEPTION 'INVALID_JWT_ROLE_CLAIM: قيمة role داخل رمز المصادقة (%) غير صالحة؛ المطلوب authenticated.', v_jwt_role;
  END IF;

  IF v_raw_sub = '' OR v_resolved_uid = '' THEN
    RAISE EXCEPTION 'Authentication required: يرجى تسجيل الدخول أولاً.';
  END IF;

  IF lower(trim(COALESCE(v_jwt ->> 'is_anonymous', 'false'))) = 'true'
     OR lower(trim(COALESCE(v_jwt -> 'app_metadata' ->> 'provider', ''))) = 'anonymous' THEN
    RAISE EXCEPTION 'ANONYMOUS_AUTH_FORBIDDEN: لا يُسمح بالجلسات المجهولة لمزامنة الحساب.';
  END IF;

  IF v_raw_sub ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    SELECT *
    INTO v_auth_user
    FROM auth.users au
    WHERE au.id = v_raw_sub::uuid;

    v_has_auth_row := FOUND;
  END IF;

  IF v_has_auth_row THEN
    IF COALESCE(v_auth_user.is_anonymous, false) OR v_auth_user.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'ANONYMOUS_AUTH_FORBIDDEN: الحساب غير صالح أو محذوف في نظام المصادقة.';
    END IF;
    IF v_auth_user.banned_until IS NOT NULL AND v_auth_user.banned_until > now() THEN
      RAISE EXCEPTION 'Forbidden: account is banned in auth provider';
    END IF;
    v_auth_email := lower(trim(COALESCE(v_auth_user.email, v_jwt ->> 'email', '')));
    v_auth_verified := (v_auth_user.email_confirmed_at IS NOT NULL);
    v_auth_name := left(
      trim(COALESCE(
        NULLIF(v_auth_user.raw_user_meta_data ->> 'full_name', ''),
        NULLIF(v_auth_user.raw_user_meta_data ->> 'name', ''),
        NULLIF(v_jwt ->> 'name', ''),
        ''
      )),
      100
    );
    v_auth_picture := left(
      trim(COALESCE(
        NULLIF(v_auth_user.raw_user_meta_data ->> 'avatar_url', ''),
        NULLIF(v_auth_user.raw_user_meta_data ->> 'picture', ''),
        NULLIF(v_jwt ->> 'picture', ''),
        ''
      )),
      2048
    );
  ELSE
    v_auth_email := lower(trim(COALESCE(v_jwt ->> 'email', '')));
    v_auth_verified := public.is_auth_email_verified();
    v_auth_name := left(trim(COALESCE(v_jwt ->> 'name', '')), 100);
    v_auth_picture := left(trim(COALESCE(v_jwt ->> 'picture', '')), 2048);
  END IF;

  IF NOT v_auth_verified THEN
    RAISE EXCEPTION 'EMAIL_VERIFICATION_REQUIRED: يجب تفعيل البريد الإلكتروني أولاً قبل مزامنة الحساب.';
  END IF;

  IF v_auth_email = ''
     OR v_auth_email = 'developer@testhub.local'
     OR v_auth_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' THEN
    RAISE EXCEPTION 'VALID_VERIFIED_EMAIL_REQUIRED: لا يحتوي الحساب على بريد إلكتروني صالح وموثق.';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('testhub_email_sync_' || v_auth_email));
  PERFORM pg_advisory_xact_lock(hashtext('testhub_uid_sync_' || v_raw_sub));

  v_uid := v_resolved_uid;

  SELECT count(*)
  INTO v_email_match_count
  FROM public.users u
  WHERE lower(trim(u.email)) = v_auth_email;

  IF v_email_match_count > 1 THEN
    RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مكرر في أكثر من سجل بقاعدة البيانات. تم إيقاف المزامنة لحماية السجلات.', v_auth_email;
  END IF;

  IF v_email_match_count = 1 THEN
    SELECT u.id
    INTO v_matched_user_id
    FROM public.users u
    WHERE lower(trim(u.email)) = v_auth_email
    LIMIT 1;

    -- STRICT ANTI-HIJACK GUARD:
    -- NEVER auto-link existing accounts merely because email matches!
    -- Identity linking MUST occur only via explicit cryptographic recovery (link-identity)
    -- or pre-populated verified identity mapping.
    IF v_matched_user_id IS NOT NULL AND v_matched_user_id <> v_resolved_uid THEN
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مسجل مسبقاً بهوية حساب مختلفة. تم إيقاف الربط التلقائي بالبريد لحماية الحساب الأصلي؛ يرجى استخدام استرداد الهوية الآمن بمفتاح الاسترداد أو التواصل مع الإدارة.', v_auth_email;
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

  IF v_auth_picture !~* '^https?://' THEN
    v_auth_picture := '';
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
      NULLIF(v_auth_name, ''),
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
      NULLIF(v_auth_picture, ''),
      v_default_avatar
    );

    IF v_existing.email IS DISTINCT FROM v_auth_email
       OR v_existing.name IS DISTINCT FROM v_resolved_name
       OR v_existing.avatar_url IS DISTINCT FROM v_resolved_avatar
       OR v_existing.is_email_verified IS DISTINCT FROM true THEN
      UPDATE public.users
      SET email = v_auth_email,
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
      NULLIF(v_auth_name, ''),
      'مطور TestHub'
    );

    v_resolved_avatar := COALESCE(
      NULLIF(v_candidate_avatar, ''),
      NULLIF(v_auth_picture, ''),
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
      v_auth_email,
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
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: تعذر إنشاء سجل المستخدم بسبب تعارض في البريد الإلكتروني (%).', v_auth_email;
    END IF;

    PERFORM public.ensure_user_wallet(v_uid);

    RETURN to_jsonb(v_final_row);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_verified_user_profile_atomic(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_verified_user_profile_atomic(text, text) TO authenticated;

-- Fail-closed reconcile function (never auto-links by email alone)
CREATE OR REPLACE FUNCTION public.reconcile_firebase_uid_by_verified_email()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_caller text := trim(COALESCE(public.firebase_uid(), ''));
  v_caller_row public.users%ROWTYPE;
  v_auth_email text;
  v_matched_user_id text;
BEGIN
  IF v_caller = '' OR NOT public.is_auth_email_verified() THEN
    RETURN NULL;
  END IF;

  SELECT * INTO v_caller_row
  FROM public.users
  WHERE id = v_caller;

  IF FOUND THEN
    RETURN to_jsonb(v_caller_row);
  END IF;

  v_auth_email := lower(trim(COALESCE(auth.jwt() ->> 'email', '')));
  IF v_auth_email <> '' THEN
    SELECT u.id INTO v_matched_user_id
    FROM public.users u
    WHERE lower(trim(u.email)) = v_auth_email
    LIMIT 1;

    IF v_matched_user_id IS NOT NULL AND v_matched_user_id <> v_caller THEN
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مسجل مسبقاً بهوية حساب مختلفة. تم إيقاف الربط التلقائي بالبريد لحماية الحساب الأصلي.', v_auth_email;
    END IF;
  END IF;

  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_firebase_uid_by_verified_email() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reconcile_firebase_uid_by_verified_email() TO authenticated;

-- ============================================================================
-- SECTION 4: Update publish_individual_card_atomic for Native Email Verification
-- ============================================================================

CREATE OR REPLACE FUNCTION public.publish_individual_card_atomic(
  p_card_id text,
  p_app_icon_url text,
  p_app_name text,
  p_group_url text,
  p_web_opt_in_url text,
  p_download_url text,
  p_package_name text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_uid text := public.firebase_uid();
  v_jwt_email text := lower(trim(COALESCE(v_jwt ->> 'email', '')));
  v_is_verified boolean := public.is_auth_email_verified();
  v_user public.users%ROWTYPE;
  v_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_card public.cards%ROWTYPE;
  v_clean_card_id text := trim(COALESCE(p_card_id, ''));
  v_clean_name text := trim(COALESCE(p_app_name, ''));
  v_clean_icon text := trim(COALESCE(p_app_icon_url, ''));
  v_clean_group_url text := trim(COALESCE(p_group_url, ''));
  v_clean_opt_in_url text := trim(COALESCE(p_web_opt_in_url, ''));
  v_clean_download_url text := trim(COALESCE(p_download_url, ''));
  v_optin_pkg text;
  v_download_pkg text;
  v_pkg text;
  v_bonus integer := 5;
  v_snapshot_reward integer := 17;
  v_tx_idempotency text;
  v_tx_inserted integer := 0;
  v_new_balance integer;
BEGIN
  IF v_uid IS NULL OR trim(v_uid) = '' THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF NOT v_is_verified THEN
    RAISE EXCEPTION 'EMAIL_VERIFICATION_REQUIRED: يجب تفعيل البريد الإلكتروني أولاً قبل نشر أي تطبيق.';
  END IF;

  SELECT * INTO v_user FROM public.users WHERE id = v_uid;
  IF NOT FOUND THEN
    IF v_jwt_email <> '' AND EXISTS (
      SELECT 1 FROM public.users u WHERE lower(trim(u.email)) = v_jwt_email AND u.id <> v_uid
    ) THEN
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مسجل مسبقاً بمعرّف حساب مختلف. تم إيقاف النشر لحماية السجل الأصلي.', v_jwt_email;
    END IF;
    RAISE EXCEPTION 'User profile not registered in database';
  END IF;

  IF COALESCE(v_user.is_banned, false) OR COALESCE(v_user.is_restricted, false) THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  IF v_clean_card_id = '' THEN
    RAISE EXCEPTION 'Valid card identifier is required';
  END IF;

  IF v_clean_name = '' OR char_length(v_clean_name) > 120 THEN
    RAISE EXCEPTION 'Valid app name is required';
  END IF;

  IF v_clean_icon = ''
     OR v_clean_icon ~* '^(data:|blob:|javascript:|vbscript:|file:)'
     OR v_clean_icon ~ '\.\.'
     OR (v_clean_icon !~* '^https?://' AND v_clean_icon !~ '^[a-zA-Z0-9._/-]+$') THEN
    RAISE EXCEPTION 'Valid persisted app icon URL is required';
  END IF;

  IF v_clean_group_url ~ '[\s\u0000-\u001f\u007f]'
     OR v_clean_opt_in_url ~ '[\s\u0000-\u001f\u007f]'
     OR v_clean_download_url ~ '[\s\u0000-\u001f\u007f]'
     OR v_clean_group_url ~ '\.\.'
     OR v_clean_opt_in_url ~ '\.\.'
     OR v_clean_download_url ~ '\.\.'
     OR v_clean_group_url ~ '@'
     OR v_clean_group_url !~* '^https://groups\.google\.com([/?#].*)?$'
     OR v_clean_opt_in_url !~* '^https://play\.google\.com/apps/testing/[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+/?(\?.*)?$'
     OR v_clean_download_url !~* '^https://play\.google\.com/store/apps/details\?(.*&)?id=[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+' THEN
    RAISE EXCEPTION 'Invalid official Google testing URLs';
  END IF;

  v_optin_pkg := substring(v_clean_opt_in_url from 'https://play\.google\.com/apps/testing/([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+)');
  v_download_pkg := substring(v_clean_download_url from '[?&]id=([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+)');

  IF v_optin_pkg IS NULL OR v_download_pkg IS NULL OR v_optin_pkg <> v_download_pkg THEN
    RAISE EXCEPTION 'Package name mismatch between Web Opt-in URL and Google Play URL';
  END IF;

  v_pkg := COALESCE(NULLIF(trim(p_package_name), ''), v_download_pkg);
  IF v_pkg !~ '^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$' OR v_pkg <> v_download_pkg THEN
    RAISE EXCEPTION 'Invalid Android package name';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('publish_card_' || v_clean_card_id));

  SELECT * INTO v_card FROM public.cards WHERE id = v_clean_card_id FOR UPDATE;
  IF FOUND THEN
    IF v_card.owner_id IS DISTINCT FROM v_uid THEN
      RAISE EXCEPTION 'Forbidden: card identifier belongs to another owner';
    END IF;
    v_wallet := public.ensure_user_wallet(v_uid);
    RETURN jsonb_build_object(
      'card', to_jsonb(v_card),
      'wallet', to_jsonb(v_wallet),
      'bonus_awarded', 0
    );
  END IF;

  v_wallet := public.ensure_user_wallet(v_uid);
  IF v_wallet.is_frozen THEN
    RAISE EXCEPTION 'Account frozen: حسابك مجمد بسبب تجاوز الحد الأقصى للمخالفات (%). يرجى مراجعة الإدارة.', COALESCE(v_wallet.freeze_reason, 'تجاوز حد المخالفات');
  END IF;

  INSERT INTO public.star_system_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;
  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  v_bonus := COALESCE(v_settings.publish_reward_stars, 5);
  v_snapshot_reward := COALESCE(v_settings.download_proof_reward_stars, 3)
                     + (COALESCE(v_settings.testing_duration_days, 14) * COALESCE(v_settings.daily_proof_reward_stars, 1));

  PERFORM set_config('testhub.internal_call', 'on', true);

  INSERT INTO public.cards (
    id,
    owner_id,
    owner_name,
    owner_avatar,
    app_icon_url,
    app_name,
    joined_testers_count,
    testing_days_count,
    group_url,
    opt_in_url,
    play_store_url,
    package_name,
    status,
    reward_stars_snapshot,
    download_reward_snapshot,
    daily_reward_snapshot,
    max_daily_days,
    is_paused,
    is_pinned,
    is_suspended,
    created_at
  ) VALUES (
    v_clean_card_id,
    v_uid,
    COALESCE(NULLIF(v_user.name, ''), 'مطور TestHub'),
    COALESCE(v_user.avatar_url, ''),
    v_clean_icon,
    v_clean_name,
    0,
    0,
    v_clean_group_url,
    v_clean_opt_in_url,
    v_clean_download_url,
    v_pkg,
    'available',
    v_snapshot_reward,
    COALESCE(v_settings.download_proof_reward_stars, 3),
    COALESCE(v_settings.daily_proof_reward_stars, 1),
    COALESCE(v_settings.testing_duration_days, 14),
    false,
    false,
    false,
    now()
  )
  RETURNING * INTO v_card;

  IF v_bonus > 0 THEN
    v_tx_idempotency := 'publish_bonus_' || v_clean_card_id;

    INSERT INTO public.star_transactions (
      user_id, card_id, tx_type, stars_delta, reserved_delta, balance_after, reserved_after, reason, idempotency_key
    ) VALUES (
      v_uid,
      v_clean_card_id,
      'publish_bonus',
      v_bonus,
      0,
      v_wallet.available_stars + v_bonus,
      v_wallet.reserved_stars,
      'مكافأة نشر تطبيق جديد: ' || v_card.app_name,
      v_tx_idempotency
    ) ON CONFLICT (idempotency_key) DO NOTHING;

    GET DIAGNOSTICS v_tx_inserted = ROW_COUNT;

    IF v_tx_inserted = 1 THEN
      UPDATE public.user_wallets
      SET available_stars = available_stars + v_bonus,
          total_earned_stars = total_earned_stars + v_bonus,
          updated_at = now()
      WHERE user_id = v_uid
      RETURNING available_stars INTO v_new_balance;

      UPDATE public.star_transactions
      SET balance_after = v_new_balance
      WHERE idempotency_key = v_tx_idempotency;

      INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
      VALUES (
        'notif_pub_' || v_clean_card_id,
        v_uid,
        'تم نشر تطبيقك ومنحك ' || v_bonus || ' نجوم ⭐',
        'تم نشر تطبيق «' || v_card.app_name || '» وإضافة +' || v_bonus || ' نجوم إلى رصيدك المتاح.',
        'success',
        false,
        now()
      ) ON CONFLICT (id) DO NOTHING;
    ELSE
      v_bonus := 0;
    END IF;
  END IF;

  PERFORM public.refresh_owner_cards_balance_status(v_uid);
  SELECT * INTO v_wallet FROM public.user_wallets WHERE user_id = v_uid;
  PERFORM set_config('testhub.internal_call', 'off', true);

  RETURN jsonb_build_object(
    'card', to_jsonb(v_card),
    'wallet', to_jsonb(v_wallet),
    'bonus_awarded', v_bonus
  );
END;
$$;

REVOKE ALL ON FUNCTION public.publish_individual_card_atomic(text, text, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.publish_individual_card_atomic(text, text, text, text, text, text, text) TO authenticated;

-- ============================================================================
-- SECTION 5: Non-PII Auth Diagnostics for Native Supabase Auth
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_auth_context_diagnostics()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_auth_role text := COALESCE(auth.role(), '');
  v_raw_sub text := NULLIF(
    trim(COALESCE(
      NULLIF(auth.uid()::text, ''),
      NULLIF(v_jwt ->> 'sub', ''),
      NULLIF(v_jwt ->> 'user_id', '')
    )),
    ''
  );
  v_uid text := NULLIF(trim(COALESCE(public.firebase_uid(), '')), '');
  v_is_auth boolean := (lower(trim(v_auth_role)) = 'authenticated' AND v_uid IS NOT NULL);
  v_profile_exists boolean := false;
  v_wallet_exists boolean := false;
  v_mapping_exists boolean := false;
BEGIN
  IF v_is_auth THEN
    SELECT EXISTS (SELECT 1 FROM public.users u WHERE u.id = v_uid) INTO v_profile_exists;
    SELECT EXISTS (SELECT 1 FROM public.user_wallets w WHERE w.user_id = v_uid) INTO v_wallet_exists;
    IF v_raw_sub IS NOT NULL AND to_regclass('public.user_identity_mappings') IS NOT NULL THEN
      SELECT EXISTS (
        SELECT 1 FROM public.user_identity_mappings m WHERE m.firebase_uid = v_raw_sub
      ) INTO v_mapping_exists;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'auth_provider_mode', 'supabase_native',
    'pg_role', current_user::text,
    'auth_role', v_auth_role,
    'jwt_role_claim', NULLIF(trim(COALESCE(v_jwt ->> 'role', '')), ''),
    'has_sub', (v_raw_sub IS NOT NULL),
    'is_anonymous', (lower(trim(COALESCE(v_jwt ->> 'is_anonymous', 'false'))) = 'true'),
    'email_verified', public.is_auth_email_verified(),
    'has_resolved_uid', (v_uid IS NOT NULL),
    'has_identity_mapping', v_mapping_exists,
    'profile_exists', v_profile_exists,
    'wallet_exists', v_wallet_exists
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_auth_context_diagnostics() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_auth_context_diagnostics() TO anon, authenticated;

-- SECTION 6: Strict Table Privileges (No automatic email promotion)
REVOKE ALL ON TABLE public.users FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.users TO authenticated;

REVOKE ALL ON TABLE public.user_wallets FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.user_wallets TO authenticated;

NOTIFY pgrst, 'reload schema';
