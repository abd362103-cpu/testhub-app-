-- Keep the TestHub777 star economy's fixed values enforced server-side.
-- Signup grant: 5 stars once per newly inserted public.users profile (trigger defined in card_scoped_star_economy).
-- New card funding: exactly 5 card-scoped stars.
-- Each accepted installation proof and each accepted daily proof: exactly 1 star.
-- The card's own bucket is consumed first; the owner's general wallet is the fallback.

CREATE OR REPLACE FUNCTION public.publish_individual_card_atomic(p_card_id text, p_app_icon_url text, p_app_name text, p_group_url text, p_web_opt_in_url text, p_download_url text, p_package_name text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_uid text := (auth.uid())::text;
  v_jwt_email text := lower(trim(COALESCE((SELECT au.email FROM auth.users au WHERE au.id=auth.uid()), v_jwt ->> 'email', '')));
  v_jwt_verified boolean := EXISTS (SELECT 1 FROM auth.users au WHERE au.id=auth.uid() AND au.email_confirmed_at IS NOT NULL);
  v_user public.users%ROWTYPE;
  v_wallet public.user_wallets%ROWTYPE;
  v_card_wallet public.card_star_wallets%ROWTYPE;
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
    RAISE EXCEPTION 'Supabase authentication required';
  END IF;

  IF NOT v_jwt_verified THEN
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
  v_bonus := 5;
  v_snapshot_reward := 1 + COALESCE(v_settings.testing_duration_days, 14);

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
    1,
    1,
    COALESCE(v_settings.testing_duration_days, 14),
    false,
    false,
    false,
    now()
  )
  RETURNING * INTO v_card;

  INSERT INTO public.card_star_wallets(card_id,owner_id,available_stars,reserved_stars,total_funded_stars)
  VALUES(v_card.id,v_uid,v_bonus,0,v_bonus) ON CONFLICT(card_id) DO NOTHING RETURNING * INTO v_card_wallet;
  INSERT INTO public.card_star_transactions(card_id,owner_id,tx_type,stars_delta,reserved_delta,available_after,reserved_after,reason,idempotency_key,metadata)
  VALUES(v_card.id,v_uid,'card_publish_fund',v_bonus,0,v_bonus,0,'رصيد مخصص لتمويل اختبارات هذا التطبيق فقط',
   'card_publish_fund_'||v_card.id,jsonb_build_object('grant_scope','single_card_only'))
  ON CONFLICT(idempotency_key) DO NOTHING;
  INSERT INTO public.notifications(id,user_id,title,body,type,is_read,created_at)
  VALUES('notif_pub_'||v_clean_card_id,v_uid,'تم نشر تطبيقك وإضافة '||v_bonus||' نجوم مخصصة له ⭐',
   'أضيفت +'||v_bonus||' نجوم إلى رصيد بطاقة «'||v_card.app_name||'» فقط. بعد نفادها يُستخدم رصيدك العام.',
   'success',false,now()) ON CONFLICT(id) DO NOTHING;
  PERFORM public.refresh_owner_cards_balance_status(v_uid);
  SELECT * INTO v_wallet FROM public.user_wallets WHERE user_id = v_uid;
  PERFORM set_config('testhub.internal_call', 'off', true);

  RETURN jsonb_build_object(
    'card', to_jsonb(v_card),
    'wallet', to_jsonb(v_wallet),
    'bonus_awarded', v_bonus
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.admin_update_star_system_settings(p_publish_reward_stars integer, p_download_proof_reward_stars integer, p_daily_proof_reward_stars integer, p_missed_day_penalty_stars integer, p_commitment_bonus_stars integer, p_commitment_points_per_clean_run integer, p_grace_days_before_card_delete integer, p_max_violations_before_freeze integer, p_testing_duration_days integer, p_badge_rules jsonb DEFAULT NULL::jsonb)
 RETURNS star_system_settings
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_caller text := (auth.uid())::text;
  v_updated public.star_system_settings%ROWTYPE;
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  INSERT INTO public.star_system_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;

  UPDATE public.star_system_settings
  SET publish_reward_stars = 5,
      download_proof_reward_stars = 1,
      daily_proof_reward_stars = 1,
      missed_day_penalty_stars = GREATEST(0, LEAST(1000, p_missed_day_penalty_stars)),
      commitment_bonus_stars = GREATEST(0, LEAST(1000, p_commitment_bonus_stars)),
      commitment_points_per_clean_run = GREATEST(1, LEAST(1000, p_commitment_points_per_clean_run)),
      grace_days_before_card_delete = GREATEST(1, LEAST(30, p_grace_days_before_card_delete)),
      max_violations_before_freeze = GREATEST(1, LEAST(50, p_max_violations_before_freeze)),
      testing_duration_days = GREATEST(1, LEAST(60, p_testing_duration_days)),
      badge_rules = COALESCE(p_badge_rules, badge_rules),
      updated_at = now(),
      updated_by = v_caller
  WHERE id = 1
  RETURNING * INTO v_updated;

  INSERT INTO public.admin_audit_logs (actor_id, action_type, details)
  VALUES (
    COALESCE(v_caller, 'admin'),
    'update_star_settings',
    to_jsonb(v_updated)
  );

  RETURN v_updated;
END;
$function$;

UPDATE public.star_system_settings
SET publish_reward_stars = 5,
    download_proof_reward_stars = 1,
    daily_proof_reward_stars = 1,
    updated_at = now()
WHERE id = 1;
