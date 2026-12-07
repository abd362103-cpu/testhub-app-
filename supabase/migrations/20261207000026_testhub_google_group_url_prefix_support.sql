-- ============================================================================
-- TestHub Migration 026: Support Any Safe https://groups.google.com URL
-- ============================================================================
-- Purpose:
--   Relaxes the strict `/g/...` path-only check on `p_group_url` in
--   `public.publish_individual_card_atomic` so any safe HTTPS URL under
--   `https://groups.google.com` (including `/u/0/g/...`, `/forum/#!forum/...`,
--   `/d/forum/...`, `/g/.../join`, or root `https://groups.google.com`) is
--   accepted while preserving exact host matching, control-character blocking,
--   and path-traversal (`..`) protection.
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
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := trim(COALESCE(public.firebase_uid(), ''));
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_jwt_email text := lower(trim(COALESCE(v_jwt ->> 'email', '')));
  v_jwt_verified boolean := (lower(trim(COALESCE(v_jwt ->> 'email_verified', ''))) = 'true');
  v_conflict_uid text;
  v_user public.users%ROWTYPE;
  v_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_card public.cards%ROWTYPE;
  v_clean_card_id text := COALESCE(
    NULLIF(trim(p_card_id), ''),
    'card_' || extract(epoch from now())::bigint::text || '_' || substr(md5(random()::text), 1, 6)
  );
  v_clean_icon text := trim(COALESCE(p_app_icon_url, ''));
  v_clean_name text := left(trim(COALESCE(p_app_name, '')), 150);
  v_clean_group_url text := trim(COALESCE(p_group_url, ''));
  v_clean_opt_in_url text := trim(COALESCE(p_web_opt_in_url, ''));
  v_clean_download_url text := trim(COALESCE(p_download_url, ''));
  v_optin_pkg text;
  v_download_pkg text;
  v_pkg text;
  v_bonus integer;
  v_new_balance integer;
  v_tx_idempotency text;
  v_tx_inserted integer := 0;
  v_snapshot_reward integer;
BEGIN
  IF v_uid = '' THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  -- Guard against email/UID conflict before checking/publishing card
  IF v_jwt_email <> '' AND v_jwt_email <> 'developer@testhub.local' THEN
    SELECT u.id
    INTO v_conflict_uid
    FROM public.users u
    WHERE lower(trim(u.email)) = v_jwt_email
      AND u.id <> v_uid
    LIMIT 1;

    IF v_conflict_uid IS NOT NULL THEN
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مرتبط بمعرف هوية (Firebase UID) مختلف. لا يمكن نشر البطاقة قبل حل تعارض الهوية.', v_jwt_email;
    END IF;
  END IF;

  -- Must exist in public.users under exact Firebase UID (NEVER auto-insert user here)
  SELECT * INTO v_user FROM public.users WHERE id = v_uid;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'User profile not registered in database';
  END IF;

  IF NOT v_jwt_verified AND NOT COALESCE(v_user.is_email_verified, false) THEN
    RAISE EXCEPTION 'EMAIL_VERIFICATION_REQUIRED: يجب تفعيل البريد الإلكتروني أولاً قبل نشر التطبيق.';
  END IF;

  IF COALESCE(v_user.is_banned, false) OR COALESCE(v_user.is_restricted, false) THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  -- Validate all inputs BEFORE acquiring advisory/wallet row locks
  IF v_clean_name = '' THEN
    RAISE EXCEPTION 'App name is required';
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

  -- Consistent lock order: advisory lock + cards row lock BEFORE wallet row lock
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
    required_testers_count,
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
    is_group_only,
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
    14,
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

NOTIFY pgrst, 'reload schema';
