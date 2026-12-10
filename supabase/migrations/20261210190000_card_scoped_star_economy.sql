
-- TestHub777 card-scoped star economy.
-- Applied to project pwrwsqhoqlukglkbpzjx on 2026-12-10.
-- Card funds are isolated per card, spent before the owner's general wallet.
-- Existing publish bonuses are reclassified into their original card wallets.

CREATE TABLE IF NOT EXISTS public.card_star_wallets (
  card_id text PRIMARY KEY,
  owner_id text NOT NULL,
  available_stars integer NOT NULL DEFAULT 0 CHECK (available_stars >= 0),
  reserved_stars integer NOT NULL DEFAULT 0 CHECK (reserved_stars >= 0),
  total_funded_stars integer NOT NULL DEFAULT 0 CHECK (total_funded_stars >= 0),
  total_spent_stars integer NOT NULL DEFAULT 0 CHECK (total_spent_stars >= 0),
  forfeited_stars integer NOT NULL DEFAULT 0 CHECK (forfeited_stars >= 0),
  is_closed boolean NOT NULL DEFAULT false,
  closed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.card_star_transactions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  card_id text NOT NULL,
  owner_id text NOT NULL,
  task_id uuid,
  proof_id uuid,
  tx_type text NOT NULL,
  stars_delta integer NOT NULL DEFAULT 0,
  reserved_delta integer NOT NULL DEFAULT 0,
  available_after integer NOT NULL DEFAULT 0,
  reserved_after integer NOT NULL DEFAULT 0,
  reason text NOT NULL,
  idempotency_key text NOT NULL UNIQUE,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.individual_test_tasks
  ADD COLUMN IF NOT EXISTS card_reserved_stars_remaining integer NOT NULL DEFAULT 0;
ALTER TABLE public.individual_test_tasks
  ADD COLUMN IF NOT EXISTS wallet_reserved_stars_remaining integer NOT NULL DEFAULT 0;

ALTER TABLE public.star_transactions DROP CONSTRAINT IF EXISTS star_transactions_tx_type_check;
ALTER TABLE public.star_transactions ADD CONSTRAINT star_transactions_tx_type_check
  CHECK (tx_type = ANY (ARRAY[
    'signup_bonus','publish_bonus','escrow_reserve','escrow_release',
    'download_reward','daily_reward','missed_day_penalty_out',
    'missed_day_penalty_in','commitment_bonus','admin_adjustment'
  ]::text[]));

ALTER TABLE public.card_star_wallets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.card_star_transactions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.card_star_wallets FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.card_star_transactions FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.card_star_wallets TO service_role;
GRANT ALL ON public.card_star_transactions TO service_role;

UPDATE public.star_system_settings
SET download_proof_reward_stars = 1, daily_proof_reward_stars = 1, updated_at = now()
WHERE id = 1;

CREATE OR REPLACE FUNCTION public.grant_first_registration_stars()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE v_wallet public.user_wallets%ROWTYPE; v_inserted integer := 0;
BEGIN
 v_wallet := public.ensure_user_wallet(NEW.id);
 INSERT INTO public.star_transactions(user_id,tx_type,stars_delta,reserved_delta,balance_after,reserved_after,reason,idempotency_key,metadata)
 VALUES(NEW.id,'signup_bonus',5,0,v_wallet.available_stars+5,v_wallet.reserved_stars,
 'مكافأة التسجيل الأول في TestHub (+5 نجوم)','signup_bonus_'||NEW.id,
 jsonb_build_object('grant_scope','first_account_registration'))
 ON CONFLICT(idempotency_key) DO NOTHING;
 GET DIAGNOSTICS v_inserted = ROW_COUNT;
 IF v_inserted=1 THEN
  UPDATE public.user_wallets SET available_stars=available_stars+5,total_earned_stars=total_earned_stars+5,updated_at=now()
  WHERE user_id=NEW.id RETURNING * INTO v_wallet;
  UPDATE public.star_transactions SET balance_after=v_wallet.available_stars,reserved_after=v_wallet.reserved_stars
  WHERE idempotency_key='signup_bonus_'||NEW.id;
 END IF;
 RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS trg_users_first_registration_stars ON public.users;
CREATE TRIGGER trg_users_first_registration_stars AFTER INSERT ON public.users
FOR EACH ROW EXECUTE FUNCTION public.grant_first_registration_stars();
REVOKE ALL ON FUNCTION public.grant_first_registration_stars() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.get_my_card_star_balances()
 RETURNS TABLE(card_id text, available_stars integer, reserved_stars integer, total_funded_stars integer, total_spent_stars integer, forfeited_stars integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT cw.card_id,cw.available_stars,cw.reserved_stars,
         cw.total_funded_stars,cw.total_spent_stars,cw.forfeited_stars
  FROM public.card_star_wallets cw
  WHERE cw.owner_id = auth.uid()::text
  ORDER BY cw.created_at DESC;
$function$;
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
  v_bonus := COALESCE(v_settings.publish_reward_stars, 5);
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
CREATE OR REPLACE FUNCTION public.start_individual_test_task_atomic(p_card_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_tester_id text := (auth.uid())::text;
  v_card public.cards%ROWTYPE;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_card_wallet public.card_star_wallets%ROWTYPE;
  v_card_fund integer := 0;
  v_wallet_fund integer := 0;
  v_tester_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_existing public.individual_test_tasks%ROWTYPE;
  v_task public.individual_test_tasks%ROWTYPE;
  v_dl_reward integer;
  v_daily_reward integer;
  v_days integer;
  v_required_escrow integer;
  v_new_owner_avail integer;
  v_new_owner_res integer;
  v_card_json jsonb;
  v_hydrated_task jsonb;
BEGIN
  IF v_tester_id IS NULL THEN
    RAISE EXCEPTION 'Supabase authentication required';
  END IF;

  IF p_card_id IS NULL OR trim(p_card_id) = '' THEN
    RAISE EXCEPTION 'Application card ID is required';
  END IF;

  PERFORM set_config('testhub.internal_call', 'on', true);
  PERFORM pg_advisory_xact_lock(hashtext('start_task_' || trim(p_card_id) || '_' || v_tester_id));

  SELECT * INTO v_card FROM public.cards WHERE id = trim(p_card_id) FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Application card not found';
  END IF;

  IF v_card.owner_id = v_tester_id THEN
    RAISE EXCEPTION 'Self-testing forbidden: لا يمكنك اختبار تطبيقك الشخصي';
  END IF;

  IF v_card.status = 'deleted_violations' THEN
    RAISE EXCEPTION 'Card deleted due to violations';
  END IF;

  IF COALESCE(v_card.is_suspended, false) OR v_card.status = 'suspended' THEN
    RAISE EXCEPTION 'Card is currently suspended';
  END IF;

  INSERT INTO public.user_wallets(user_id) VALUES(v_tester_id),(v_card.owner_id) ON CONFLICT(user_id) DO NOTHING;
  PERFORM 1 FROM public.user_wallets WHERE user_id IN(v_tester_id,v_card.owner_id) ORDER BY user_id FOR UPDATE;
  SELECT * INTO v_tester_wallet FROM public.user_wallets WHERE user_id=v_tester_id;
  SELECT * INTO v_owner_wallet FROM public.user_wallets WHERE user_id=v_card.owner_id;
  IF NOT public.is_user_active_account() OR v_tester_wallet.is_frozen THEN
    RAISE EXCEPTION 'Account frozen or restricted: حسابك مجمد أو مقيد ولا يمكنك بدء اختبارات جديدة';
  END IF;

  v_card_json := jsonb_build_object(
    'id', v_card.id,
    'app_name', v_card.app_name,
    'app_icon_url', v_card.app_icon_url,
    'group_url', v_card.group_url,
    'opt_in_url', v_card.opt_in_url,
    'web_opt_in_url', v_card.opt_in_url,
    'play_store_url', v_card.play_store_url,
    'download_url', v_card.play_store_url,
    'package_name', v_card.package_name,
    'owner_id', v_card.owner_id,
    'owner_name', v_card.owner_name,
    'owner_avatar', v_card.owner_avatar,
    'status', v_card.status
  );

  SELECT * INTO v_existing
  FROM public.individual_test_tasks
  WHERE card_id = v_card.id AND tester_id = v_tester_id
  FOR UPDATE;

  IF FOUND THEN
    v_hydrated_task := to_jsonb(v_existing) || jsonb_build_object(
      'app_name', v_card.app_name,
      'app_icon_url', v_card.app_icon_url,
      'group_url', v_card.group_url,
      'web_opt_in_url', v_card.opt_in_url,
      'download_url', v_card.play_store_url,
      'package_name', v_card.package_name,
      'owner_name', v_card.owner_name,
      'owner_avatar', v_card.owner_avatar,
      'card_status', v_card.status
    );

    RETURN jsonb_build_object(
      'started', true,
      'already_exists', true,
      'task', v_hydrated_task,
      'card', v_card_json
    );
  END IF;

  IF COALESCE(v_card.is_paused, false) AND v_card.status <> 'insufficient_balance' THEN
    RETURN jsonb_build_object(
      'started', false,
      'insufficient_balance', false,
      'message', 'أوقف المطور استقبال مختبرين جدد لهذا التطبيق مؤقتاً.'
    );
  END IF;

  INSERT INTO public.star_system_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;
  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  v_dl_reward := 1;
  v_daily_reward := 1;
  v_days := COALESCE(v_settings.testing_duration_days, 14);
  v_required_escrow := v_dl_reward + (v_days * v_daily_reward);

  INSERT INTO public.card_star_wallets(card_id,owner_id) VALUES(v_card.id,v_card.owner_id) ON CONFLICT(card_id) DO NOTHING;
  SELECT * INTO v_card_wallet FROM public.card_star_wallets WHERE card_id=v_card.id FOR UPDATE;
  IF v_owner_wallet.is_frozen THEN
    UPDATE public.cards
    SET status = 'suspended', is_paused = true, updated_at = now()
    WHERE id = v_card.id;
    RETURN jsonb_build_object(
      'started', false,
      'insufficient_balance', true,
      'message', 'حساب صاحب التطبيق مجمد حالياً بسبب المخالفات.'
    );
  END IF;

  IF v_card_wallet.available_stars + v_owner_wallet.available_stars < v_required_escrow THEN
    UPDATE public.cards
    SET status = 'insufficient_balance',
        insufficient_balance_since = COALESCE(insufficient_balance_since, now()),
        is_paused = true,
        updated_at = now()
    WHERE id = v_card.id;

    INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
    VALUES (
      'notif_insuff_' || v_card.id || '_' || to_char(now() AT TIME ZONE 'UTC', 'YYYYMMDDHH24MI'),
      v_card.owner_id,
      'رصيد النجوم غير كافٍ لتشغيل بطاقة «' || v_card.app_name || '»',
      'حاول أحد المختبرين بدء اختبار تطبيقك لكن رصيدك المتاح (' || v_owner_wallet.available_stars || ') أقل من المطلوب (' || v_required_escrow || '). اشحن نجومك باختبار تطبيقات أخرى خلال ' || COALESCE(v_settings.grace_days_before_card_delete, 3) || ' أيام لتجنب حذف البطاقة.',
      'warning',
      false,
      now()
    ) ON CONFLICT (id) DO NOTHING;

    RETURN jsonb_build_object(
      'started', false,
      'insufficient_balance', true,
      'required_stars', v_required_escrow,
      'available_stars', v_card_wallet.available_stars + v_owner_wallet.available_stars,
      'card_available_stars', v_card_wallet.available_stars,
      'wallet_available_stars', v_owner_wallet.available_stars,
      'message', 'تعذر بدء الاختبار لأن رصيد صاحب التطبيق من النجوم غير كافٍ حالياً، وتم إيقاف البطاقة وتعتيمها لحين توفر الرصيد.'
    );
  END IF;

  v_card_fund := LEAST(v_card_wallet.available_stars,v_required_escrow);
  v_wallet_fund := v_required_escrow-v_card_fund;
  UPDATE public.card_star_wallets SET available_stars=available_stars-v_card_fund,reserved_stars=reserved_stars+v_card_fund,updated_at=now()
  WHERE card_id=v_card.id RETURNING * INTO v_card_wallet;
  UPDATE public.user_wallets SET available_stars=available_stars-v_wallet_fund,reserved_stars=reserved_stars+v_wallet_fund,updated_at=now()
  WHERE user_id=v_card.owner_id RETURNING available_stars,reserved_stars INTO v_new_owner_avail,v_new_owner_res;

  INSERT INTO public.individual_test_tasks (
    card_id, app_owner_id, tester_id, status,
    download_reward_stars, daily_reward_stars,
    reserved_stars_total,reserved_stars_remaining,target_days,card_reserved_stars_remaining,wallet_reserved_stars_remaining
  ) VALUES(v_card.id,v_card.owner_id,v_tester_id,'pending_steps',v_dl_reward,v_daily_reward,
    v_required_escrow,v_required_escrow,v_days,v_card_fund,v_wallet_fund)
  RETURNING * INTO v_task;

  INSERT INTO public.star_transactions (
    user_id, counterparty_user_id, card_id, task_id, tx_type,
    stars_delta, reserved_delta, balance_after, reserved_after, reason, idempotency_key
  ) VALUES (
    v_card.owner_id, v_tester_id, v_card.id, v_task.id, 'escrow_reserve',
    -v_wallet_fund, v_wallet_fund, v_new_owner_avail, v_new_owner_res,
    'حجز '||v_wallet_fund||' نجمة من الرصيد العام لاختبار تطبيق «'||v_card.app_name||'»',
    'escrow_reserve_' || v_task.id::text
  ) ON CONFLICT (idempotency_key) DO NOTHING;

  INSERT INTO public.card_star_transactions(card_id,owner_id,task_id,tx_type,stars_delta,reserved_delta,available_after,reserved_after,reason,idempotency_key,metadata)
  VALUES(v_card.id,v_card.owner_id,v_task.id,'card_escrow_reserve',-v_card_fund,v_card_fund,
   v_card_wallet.available_stars,v_card_wallet.reserved_stars,'حجز نجوم البطاقة لاختبار التطبيق',
   'card_escrow_reserve_'||v_task.id::text,jsonb_build_object('task_id',v_task.id,'card_only',true))
  ON CONFLICT(idempotency_key) DO NOTHING;
  UPDATE public.cards
  SET joined_testers_count = COALESCE(joined_testers_count, 0) + 1,
      active_testers_count = COALESCE(active_testers_count, 0) + 1,
      status = CASE
        WHEN status IN ('available', 'completed', 'insufficient_balance') THEN 'testing'
        ELSE status
      END,
      is_paused = false,
      insufficient_balance_since = NULL,
      updated_at = now()
  WHERE id = v_card.id
  RETURNING * INTO v_card;

  PERFORM public.refresh_owner_cards_balance_status(v_card.owner_id);

  v_card_json := jsonb_build_object(
    'id', v_card.id,
    'app_name', v_card.app_name,
    'app_icon_url', v_card.app_icon_url,
    'group_url', v_card.group_url,
    'opt_in_url', v_card.opt_in_url,
    'web_opt_in_url', v_card.opt_in_url,
    'play_store_url', v_card.play_store_url,
    'download_url', v_card.play_store_url,
    'package_name', v_card.package_name,
    'owner_id', v_card.owner_id,
    'owner_name', v_card.owner_name,
    'owner_avatar', v_card.owner_avatar,
    'status', v_card.status
  );

  v_hydrated_task := to_jsonb(v_task) || jsonb_build_object(
    'app_name', v_card.app_name,
    'app_icon_url', v_card.app_icon_url,
    'group_url', v_card.group_url,
    'web_opt_in_url', v_card.opt_in_url,
    'download_url', v_card.play_store_url,
    'package_name', v_card.package_name,
    'owner_name', v_card.owner_name,
    'owner_avatar', v_card.owner_avatar,
    'card_status', v_card.status
  );

  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_task_start_' || v_task.id::text,
    v_card.owner_id,
    'مختبر جديد بدأ اختبار «' || v_card.app_name || '»',
    'تم حجز '||v_required_escrow||' نجمة: '||v_card_fund||' من رصيد البطاقة أولاً و'||v_wallet_fund||' من رصيدك العام، لاختبار التطبيق لمدة '||v_days||' يوماً.',
    'info',
    false,
    now()
  ) ON CONFLICT (id) DO NOTHING;

  RETURN jsonb_build_object(
    'started', true,
    'already_exists', false,
    'task', v_hydrated_task,
    'card', v_card_json
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.review_individual_proof_atomic(p_proof_id uuid, p_decision text, p_rejection_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_reviewer text := (auth.uid())::text;
  v_is_admin boolean := public.is_app_admin();
  v_now timestamptz := now();
  v_proof public.individual_proofs%ROWTYPE;
  v_task public.individual_test_tasks%ROWTYPE;
  v_card public.cards%ROWTYPE;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_tester_wallet public.user_wallets%ROWTYPE;
  v_card_wallet public.card_star_wallets%ROWTYPE;
  v_card_release integer := 0;
  v_wallet_release integer := 0;
  v_settings public.star_system_settings%ROWTYPE;
  v_reason text := NULLIF(trim(COALESCE(p_rejection_reason, '')), '');
  v_reward integer := 0;
  v_actual_escrow_release integer := 0;
  v_new_days_completed integer;
  v_task_completed boolean := false;
  v_remaining_active integer := 0;
  v_comm_bonus integer := 0;
  v_comm_points integer := 0;
BEGIN
  IF v_reviewer IS NULL THEN
    RAISE EXCEPTION 'Supabase authentication required';
  END IF;

  IF p_decision NOT IN ('accepted', 'rejected') THEN
    RAISE EXCEPTION 'Decision must be accepted or rejected';
  END IF;

  SELECT * INTO v_proof FROM public.individual_proofs WHERE id = p_proof_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Proof not found';
  END IF;

  IF v_proof.tester_id = v_reviewer THEN
    RAISE EXCEPTION 'Forbidden: self-review of own proof is not allowed';
  END IF;

  IF NOT v_is_admin AND v_proof.app_owner_id <> v_reviewer THEN
    RAISE EXCEPTION 'Forbidden: only the app owner or admin can review this proof';
  END IF;

  IF v_proof.status <> 'pending' THEN
    RAISE EXCEPTION 'Proof already reviewed (%)', v_proof.status;
  END IF;

  SELECT * INTO v_task FROM public.individual_test_tasks WHERE id = v_proof.task_id FOR UPDATE;
  SELECT * INTO v_card FROM public.cards WHERE id = v_proof.card_id FOR UPDATE;
  INSERT INTO public.star_system_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;
  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;

  IF p_decision = 'rejected' THEN
    IF v_reason IS NULL THEN
      RAISE EXCEPTION 'Rejection reason required: يجب كتابة سبب الرفض عند رفض الإثبات';
    END IF;

    UPDATE public.individual_proofs
    SET status = 'rejected',
        rejection_reason = v_reason,
        reviewed_at = v_now,
        reviewed_by = v_reviewer,
        updated_at = v_now
    WHERE id = v_proof.id
    RETURNING * INTO v_proof;

    UPDATE public.individual_proof_attempts
    SET status = 'rejected',
        rejection_reason = v_reason,
        reviewed_at = v_now,
        reviewed_by = v_reviewer
    WHERE proof_id = v_proof.id AND attempt_number = v_proof.attempt_number;

    IF v_proof.proof_kind = 'download' THEN
      UPDATE public.individual_test_tasks
      SET download_proof_status = 'rejected',
          updated_at = v_now
      WHERE id = v_task.id;
    END IF;

    INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
    VALUES (
      'notif_proof_rej_' || v_proof.id::text || '_a' || v_proof.attempt_number,
      v_proof.tester_id,
      'تم رفض الإثبات — يرجى إعادة الرفع',
      'تم رفض إثبات تطبيق «' || v_card.app_name || '» للسبب: ' || v_reason || '. يمكنك رفع لقطة جديدة الآن.',
      'warning',
      false,
      v_now
    ) ON CONFLICT (id) DO NOTHING;

    RETURN jsonb_build_object(
      'proof', to_jsonb(v_proof),
      'reward_paid', 0,
      'commitment_bonus', 0
    );
  END IF;

  INSERT INTO public.user_wallets(user_id) VALUES(v_proof.app_owner_id),(v_proof.tester_id) ON CONFLICT(user_id) DO NOTHING;
  PERFORM 1 FROM public.user_wallets WHERE user_id IN(v_proof.app_owner_id,v_proof.tester_id) ORDER BY user_id FOR UPDATE;
  SELECT * INTO v_owner_wallet FROM public.user_wallets WHERE user_id=v_proof.app_owner_id;
  SELECT * INTO v_tester_wallet FROM public.user_wallets WHERE user_id=v_proof.tester_id;
  INSERT INTO public.card_star_wallets(card_id,owner_id) VALUES(v_proof.card_id,v_proof.app_owner_id) ON CONFLICT(card_id) DO NOTHING;
  SELECT * INTO v_card_wallet FROM public.card_star_wallets WHERE card_id=v_proof.card_id FOR UPDATE;

  IF v_proof.proof_kind='download' THEN v_reward:=CASE WHEN v_task.download_proof_rewarded THEN 0 ELSE 1 END;
  ELSE v_reward:=1; END IF;
  v_card_release:=LEAST(v_reward,COALESCE(v_task.card_reserved_stars_remaining,0),v_card_wallet.reserved_stars);
  v_wallet_release:=LEAST(GREATEST(0,v_reward-v_card_release),COALESCE(v_task.wallet_reserved_stars_remaining,0),v_owner_wallet.reserved_stars);
  v_actual_escrow_release:=v_card_release+v_wallet_release;

  IF v_actual_escrow_release > 0 THEN
    IF v_card_release>0 THEN
      UPDATE public.card_star_wallets SET reserved_stars=reserved_stars-v_card_release,total_spent_stars=total_spent_stars+v_card_release,updated_at=v_now
      WHERE card_id=v_proof.card_id RETURNING * INTO v_card_wallet;
      INSERT INTO public.card_star_transactions(card_id,owner_id,task_id,proof_id,tx_type,stars_delta,reserved_delta,available_after,reserved_after,reason,idempotency_key,metadata)
      VALUES(v_proof.card_id,v_proof.app_owner_id,v_proof.task_id,v_proof.id,'card_proof_reward',0,-v_card_release,
       v_card_wallet.available_stars,v_card_wallet.reserved_stars,'صرف مكافأة إثبات مقبول من رصيد البطاقة',
       'card_proof_reward_'||v_proof.id::text,jsonb_build_object('proof_kind',v_proof.proof_kind,'tester_id',v_proof.tester_id))
      ON CONFLICT(idempotency_key) DO NOTHING;
    END IF;
    IF v_wallet_release>0 THEN
      UPDATE public.user_wallets SET reserved_stars=reserved_stars-v_wallet_release,total_spent_stars=total_spent_stars+v_wallet_release,updated_at=v_now
      WHERE user_id=v_proof.app_owner_id RETURNING * INTO v_owner_wallet;
    END IF;

    UPDATE public.user_wallets
    SET available_stars = available_stars + v_actual_escrow_release,
        total_earned_stars = total_earned_stars + v_actual_escrow_release,
        updated_at = v_now
    WHERE user_id = v_proof.tester_id
    RETURNING * INTO v_tester_wallet;

    INSERT INTO public.star_transactions (
      user_id, counterparty_user_id, card_id, task_id, proof_id, tx_type,
      stars_delta, reserved_delta, balance_after, reserved_after, reason, idempotency_key
    ) VALUES
    (
      v_proof.tester_id,
      v_proof.app_owner_id,
      v_proof.card_id,
      v_proof.task_id,
      v_proof.id,
      CASE WHEN v_proof.proof_kind = 'download' THEN 'download_reward' ELSE 'daily_reward' END,
      v_actual_escrow_release,
      0,
      v_tester_wallet.available_stars,
      v_tester_wallet.reserved_stars,
      CASE WHEN v_proof.proof_kind = 'download'
           THEN 'مكافأة إثبات التحميل لتطبيق «' || v_card.app_name || '»'
           ELSE 'مكافأة الإثبات اليومي (' || COALESCE(v_proof.day_number, 1) || ') لتطبيق «' || v_card.app_name || '»' END,
      'proof_reward_in_' || v_proof.id::text
    ),
    (
      v_proof.app_owner_id,
      v_proof.tester_id,
      v_proof.card_id,
      v_proof.task_id,
      v_proof.id,
      'escrow_release',
      0,
      -v_wallet_release,
      v_owner_wallet.available_stars,
      v_owner_wallet.reserved_stars,
      'تحرير نجوم مكافأة مقبولة لتطبيق «' || v_card.app_name || '»',
      'proof_escrow_out_' || v_proof.id::text
    )
    ON CONFLICT (idempotency_key) DO NOTHING;

    INSERT INTO public.star_transfers (
      from_user_id, to_user_id, card_id, task_id, proof_id, transfer_type, stars_amount, reason, idempotency_key
    ) VALUES (
      v_proof.app_owner_id,
      v_proof.tester_id,
      v_proof.card_id,
      v_proof.task_id,
      v_proof.id,
      CASE WHEN v_proof.proof_kind = 'download' THEN 'download_reward' ELSE 'daily_reward' END,
      v_actual_escrow_release,
      'قبول إثبات ' || CASE WHEN v_proof.proof_kind = 'download' THEN 'التحميل' ELSE 'الاختبار اليومي' END,
      'transfer_proof_' || v_proof.id::text
    )
    ON CONFLICT (idempotency_key) DO NOTHING;
  END IF;

  UPDATE public.individual_proofs
  SET status = 'accepted',
      reward_stars_paid = v_actual_escrow_release,
      reviewed_at = v_now,
      reviewed_by = v_reviewer,
      updated_at = v_now
  WHERE id = v_proof.id
  RETURNING * INTO v_proof;

  UPDATE public.individual_proof_attempts
  SET status = 'accepted',
      reviewed_at = v_now,
      reviewed_by = v_reviewer
  WHERE proof_id = v_proof.id AND attempt_number = v_proof.attempt_number;

  IF v_proof.proof_kind = 'download' THEN
    UPDATE public.individual_test_tasks
    SET download_proof_status = 'accepted',
        download_proof_rewarded = true,
        status = 'active',
        testing_started_at = COALESCE(testing_started_at, v_now),
        testing_ends_at = COALESCE(testing_ends_at, v_now + make_interval(days => target_days)),
        last_settled_utc_date = COALESCE(last_settled_utc_date, (v_now AT TIME ZONE 'UTC')::date),
        reserved_stars_remaining=GREATEST(0,reserved_stars_remaining-v_actual_escrow_release),
        card_reserved_stars_remaining=GREATEST(0,card_reserved_stars_remaining-v_card_release),
        wallet_reserved_stars_remaining=GREATEST(0,wallet_reserved_stars_remaining-v_wallet_release),
        total_reward_paid=total_reward_paid+v_actual_escrow_release,        updated_at = v_now
    WHERE id = v_task.id
    RETURNING * INTO v_task;

    UPDATE public.cards
    SET status = CASE WHEN status = 'available' THEN 'testing' ELSE status END,
        testing_start_date = COALESCE(testing_start_date, v_now),
        updated_at = v_now
    WHERE id = v_card.id;
  ELSE
    v_new_days_completed := LEAST(v_task.target_days, v_task.days_completed + 1);
    v_task_completed := (v_new_days_completed >= v_task.target_days);

    UPDATE public.individual_test_tasks
    SET days_completed = v_new_days_completed,
        status = CASE WHEN v_task_completed THEN 'completed' ELSE status END,
        reserved_stars_remaining=GREATEST(0,reserved_stars_remaining-v_actual_escrow_release),
        card_reserved_stars_remaining=GREATEST(0,card_reserved_stars_remaining-v_card_release),
        wallet_reserved_stars_remaining=GREATEST(0,wallet_reserved_stars_remaining-v_wallet_release),
        total_reward_paid=total_reward_paid+v_actual_escrow_release,        updated_at = v_now
    WHERE id = v_task.id
    RETURNING * INTO v_task;

    SELECT count(*)::integer
    INTO v_remaining_active
    FROM public.individual_test_tasks
    WHERE card_id = v_card.id
      AND status IN ('pending_steps', 'awaiting_download_proof', 'active', 'paused_insufficient_balance');

    UPDATE public.cards
    SET testing_days_count = GREATEST(COALESCE(testing_days_count, 0), v_new_days_completed),
        completed_testers_count = CASE WHEN v_task_completed THEN COALESCE(completed_testers_count, 0) + 1 ELSE COALESCE(completed_testers_count, 0) END,
        active_testers_count = v_remaining_active,
        status = CASE
          WHEN v_task_completed AND v_remaining_active = 0 AND status NOT IN ('suspended', 'deleted_violations') THEN 'completed'
          ELSE status
        END,
        updated_at = v_now
    WHERE id = v_card.id;

    IF v_task_completed AND NOT v_task.commitment_rewarded THEN
      IF v_task.violations_count = 0 THEN
        v_comm_bonus := COALESCE(v_settings.commitment_bonus_stars, 5);
        v_comm_points := COALESCE(v_settings.commitment_points_per_clean_run, 10);

        UPDATE public.user_wallets
        SET available_stars = available_stars + v_comm_bonus,
            total_earned_stars = total_earned_stars + v_comm_bonus,
            commitment_points = commitment_points + v_comm_points,
            updated_at = v_now
        WHERE user_id = v_proof.tester_id
        RETURNING * INTO v_tester_wallet;

        INSERT INTO public.star_transactions (
          user_id, card_id, task_id, tx_type, stars_delta, reserved_delta,
          balance_after, reserved_after, reason, idempotency_key
        ) VALUES (
          v_proof.tester_id,
          v_proof.card_id,
          v_task.id,
          'commitment_bonus',
          v_comm_bonus,
          0,
          v_tester_wallet.available_stars,
          v_tester_wallet.reserved_stars,
          'مكافأة الالتزام الكامل (14 يوماً بلا مخالفات) لتطبيق «' || v_card.app_name || '»',
          'commitment_bonus_' || v_task.id::text
        ) ON CONFLICT (idempotency_key) DO NOTHING;

        UPDATE public.individual_test_tasks
        SET commitment_rewarded = true,
            updated_at = v_now
        WHERE id = v_task.id;

        PERFORM public.evaluate_user_commitment_badges(v_proof.tester_id);
      END IF;
    END IF;
  END IF;

  IF v_is_admin AND v_proof.app_owner_id <> v_reviewer THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, target_card_id, details)
    VALUES (
      v_reviewer,
      'admin_accept_proof',
      v_proof.tester_id,
      v_proof.card_id,
      jsonb_build_object('proof_id', v_proof.id, 'reward_paid', v_actual_escrow_release)
    );
  END IF;

  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_proof_acc_' || v_proof.id::text,
    v_proof.tester_id,
    'تم قبول إثباتك وإضافة +' || (v_actual_escrow_release + v_comm_bonus) || ' نجوم ⭐',
    'تم اعتماد إثباتك لتطبيق «' || v_card.app_name || '» وتحويل المكافأة إلى محفظتك.' ||
    CASE WHEN v_comm_bonus > 0 THEN ' (+ ' || v_comm_bonus || ' مكافأة التزام كامل!)' ELSE '' END,
    'success',
    false,
    v_now
  ) ON CONFLICT (id) DO NOTHING;

  RETURN jsonb_build_object(
    'proof', to_jsonb(v_proof),
    'reward_paid', v_actual_escrow_release,
    'commitment_bonus', v_comm_bonus
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic(p_card_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid text := NULLIF(trim(COALESCE((auth.uid())::text, '')), '');
  v_is_service boolean := (
    current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(auth.role(), '') = 'service_role'
  );
  v_is_internal boolean := (COALESCE(current_setting('testhub.internal_call', true), '') = 'on');
  v_is_admin boolean := public.is_app_admin();
  v_can_manage_cards boolean := v_is_service OR v_is_internal OR v_is_admin OR public.has_staff_permission('manage_cards');
  v_clean_card_id text := trim(COALESCE(p_card_id, ''));
  v_card public.cards%ROWTYPE;
  v_task RECORD;
  v_released_total integer := 0;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_card_wallet public.card_star_wallets%ROWTYPE;
  v_previous_icon text := '';
  v_proof_paths text[] := ARRAY[]::text[];
  v_attempt_paths text[] := ARRAY[]::text[];
  v_actor_for_log text := COALESCE(v_uid, 'service_role');
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF NOT v_is_service AND NOT v_is_internal AND v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Supabase authentication required';
  END IF;

  IF NOT v_is_service AND NOT v_is_internal AND NOT v_is_admin AND NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: restricted or banned accounts cannot delete applications';
  END IF;

  IF v_clean_card_id = '' THEN
    RAISE EXCEPTION 'Application ID is required';
  END IF;

  SELECT * INTO v_card FROM public.cards WHERE id = v_clean_card_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'deleted', true,
      'already_missing', true,
      'card_id', v_clean_card_id,
      'app_id', v_clean_card_id,
      'released_stars', 0,
      'previous_icon_url', '',
      'proof_storage_paths', '[]'::jsonb
    );
  END IF;

  IF NOT v_can_manage_cards AND v_card.owner_id IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION 'Forbidden: only the card owner, admin, or manage_cards staff can delete this card';
  END IF;

  v_previous_icon := COALESCE(v_card.app_icon_url, '');

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT ip.storage_path
      FROM public.individual_proofs ip
      WHERE ip.card_id = v_card.id
        AND ip.storage_path IS NOT NULL
        AND trim(ip.storage_path) <> ''
    ),
    ARRAY[]::text[]
  ) INTO v_proof_paths;

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT ipa.storage_path
      FROM public.individual_proof_attempts ipa
      JOIN public.individual_proofs ip ON ip.id = ipa.proof_id
      WHERE ip.card_id = v_card.id
        AND ipa.storage_path IS NOT NULL
        AND trim(ipa.storage_path) <> ''
    ),
    ARRAY[]::text[]
  ) INTO v_attempt_paths;

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT p_path
      FROM unnest(v_proof_paths || v_attempt_paths) AS p_path
      WHERE p_path IS NOT NULL AND trim(p_path) <> ''
    ),
    ARRAY[]::text[]
  ) INTO v_proof_paths;

  FOR v_task IN
    SELECT * FROM public.individual_test_tasks
    WHERE card_id = v_clean_card_id AND reserved_stars_remaining > 0
    FOR UPDATE
  LOOP
    v_released_total := v_released_total + COALESCE(v_task.wallet_reserved_stars_remaining,v_task.reserved_stars_remaining);
  END LOOP;

  IF v_released_total > 0 THEN
    v_owner_wallet := public.ensure_user_wallet(v_card.owner_id);
    UPDATE public.user_wallets
    SET reserved_stars = GREATEST(0, reserved_stars - v_released_total),
        available_stars = available_stars + LEAST(v_released_total, v_owner_wallet.reserved_stars),
        updated_at = now()
    WHERE user_id = v_card.owner_id
    RETURNING * INTO v_owner_wallet;

    INSERT INTO public.star_transactions (
      user_id, card_id, tx_type, stars_delta, reserved_delta,
      balance_after, reserved_after, reason
    ) VALUES (
      v_card.owner_id, NULL, 'escrow_release', v_released_total, -v_released_total,
      v_owner_wallet.available_stars, v_owner_wallet.reserved_stars,
      'استرداد نجوم الضمان المحجوزة عند حذف بطاقة «' || v_card.app_name || '»'
    );
  END IF;

  INSERT INTO public.card_star_wallets(card_id,owner_id) VALUES(v_card.id,v_card.owner_id) ON CONFLICT(card_id) DO NOTHING;
  SELECT * INTO v_card_wallet FROM public.card_star_wallets WHERE card_id=v_card.id FOR UPDATE;
  UPDATE public.card_star_wallets SET forfeited_stars=forfeited_stars+available_stars+reserved_stars,
   available_stars=0,reserved_stars=0,is_closed=true,closed_at=now(),updated_at=now()
  WHERE card_id=v_card.id AND is_closed=false RETURNING * INTO v_card_wallet;
  INSERT INTO public.card_star_transactions(card_id,owner_id,tx_type,available_after,reserved_after,reason,idempotency_key,metadata)
  VALUES(v_card.id,v_card.owner_id,'card_balance_forfeited',0,0,'إلغاء الرصيد المتبقي نهائياً بسبب حذف البطاقة',
   'card_balance_forfeited_'||v_card.id,jsonb_build_object('forfeited_stars',COALESCE(v_card_wallet.forfeited_stars,0)))
  ON CONFLICT(idempotency_key) DO NOTHING;
  UPDATE public.individual_test_tasks SET status='deleted_card',reserved_stars_remaining=0,
   card_reserved_stars_remaining=0,wallet_reserved_stars_remaining=0,updated_at=now() WHERE card_id=v_card.id;
  IF to_regclass('public.reviews') IS NOT NULL THEN
    DELETE FROM public.reviews WHERE card_id = v_card.id OR target_card_id = v_card.id;
  END IF;

  DELETE FROM public.individual_proof_attempts
  WHERE proof_id IN (SELECT id FROM public.individual_proofs WHERE card_id = v_card.id);

  DELETE FROM public.individual_proofs WHERE card_id = v_card.id;
  DELETE FROM public.individual_test_tasks WHERE card_id = v_card.id;
  DELETE FROM public.user_violations WHERE card_id = v_card.id;
  DELETE FROM public.star_transfers WHERE card_id = v_card.id;
  DELETE FROM public.star_transactions WHERE card_id = v_card.id;
  DELETE FROM public.cards WHERE id = v_card.id;

  IF NOT v_is_internal
     AND (v_is_service OR v_is_admin OR public.has_staff_permission('manage_cards'))
     AND to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, target_card_id, details)
    VALUES (
      v_actor_for_log,
      CASE WHEN v_is_admin OR v_is_service THEN 'admin_delete_card' ELSE 'staff_delete_card' END,
      v_card.owner_id,
      v_card.id,
      jsonb_build_object(
        'app_name', v_card.app_name,
        'released_stars', v_released_total,
        'proof_paths_count', COALESCE(array_length(v_proof_paths, 1), 0)
      )
    );
  END IF;

  RETURN jsonb_build_object(
    'deleted', true,
    'already_missing', false,
    'card_id', v_card.id,
    'app_id', v_card.id,
    'owner_id', v_card.owner_id,
    'previous_icon_url', v_previous_icon,
    'proof_storage_paths', to_jsonb(v_proof_paths),
    'released_stars', v_released_total
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.settle_missed_testing_days_and_grace_atomic(p_target_user_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_caller text := (auth.uid())::text;
  v_is_admin boolean := public.is_app_admin();
  v_uid text := COALESCE(p_target_user_id, v_caller);
  v_utc_today date := (now() AT TIME ZONE 'UTC')::date;
  v_now timestamptz := now();
  v_settings public.star_system_settings%ROWTYPE;
  v_task RECORD;
  v_check_date date;
  v_start_date date;
  v_has_accepted_or_pending boolean;
  v_violation_id uuid;
  v_tester_wallet public.user_wallets%ROWTYPE;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_deducted integer;
  v_penalty_amt integer;
  v_violations_logged integer := 0;
  v_cards_deleted integer := 0;
  v_accounts_frozen integer := 0;
  v_grace_card RECORD;
  v_freeze_user RECORD;
  v_released_total integer;
  v_task_rel RECORD;
BEGIN
  IF v_uid IS NULL AND NOT v_is_admin THEN
    RETURN jsonb_build_object('settled', false);
  END IF;

  IF p_target_user_id IS NOT NULL
     AND p_target_user_id IS DISTINCT FROM v_caller
     AND NOT v_is_admin THEN
    RAISE EXCEPTION 'Forbidden: cannot settle missed days for another user';
  END IF;

  INSERT INTO public.star_system_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;
  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  v_penalty_amt := COALESCE(v_settings.missed_day_penalty_stars, 2);

  FOR v_task IN
    SELECT t.*, c.app_name
    FROM public.individual_test_tasks t
    JOIN public.cards c ON c.id = t.card_id
    WHERE t.status = 'active'
      AND t.testing_started_at IS NOT NULL
      AND c.status <> 'deleted_violations'
      AND (
        (p_target_user_id IS NULL AND v_is_admin)
        OR t.tester_id = v_uid
        OR t.app_owner_id = v_uid
      )
    FOR UPDATE OF t
  LOOP
    v_start_date := (v_task.testing_started_at AT TIME ZONE 'UTC')::date;
    v_check_date := GREATEST(v_start_date, COALESCE(v_task.last_settled_utc_date + 1, v_start_date));

    WHILE v_check_date < v_utc_today AND v_task.days_completed < v_task.target_days LOOP
      SELECT EXISTS (
        SELECT 1 FROM public.individual_proofs p
        WHERE p.task_id = v_task.id
          AND p.proof_kind = 'daily'
          AND p.proof_utc_date = v_check_date
          AND p.status IN ('accepted', 'pending')
      ) INTO v_has_accepted_or_pending;

      IF NOT v_has_accepted_or_pending THEN
        v_violation_id := NULL;
        INSERT INTO public.user_violations (
          user_id, beneficiary_owner_id, card_id, task_id, violation_date, violation_type, reason
        ) VALUES (
          v_task.tester_id,
          v_task.app_owner_id,
          v_task.card_id,
          v_task.id,
          v_check_date,
          'missed_daily_proof',
          'التغيب عن رفع الإثبات اليومي لتاريخ ' || v_check_date::text || ' في تطبيق «' || v_task.app_name || '»'
        )
        ON CONFLICT (task_id, violation_date, violation_type) DO NOTHING
        RETURNING id INTO v_violation_id;

        IF v_violation_id IS NOT NULL THEN
          v_violations_logged := v_violations_logged + 1;
          v_tester_wallet := public.ensure_user_wallet(v_task.tester_id);
          v_owner_wallet := public.ensure_user_wallet(v_task.app_owner_id);

          v_deducted := LEAST(v_penalty_amt, v_tester_wallet.available_stars);

          UPDATE public.user_wallets
          SET available_stars = available_stars - v_deducted,
              total_penalties_paid = total_penalties_paid + v_deducted,
              violations_count = violations_count + 1,
              updated_at = v_now
          WHERE user_id = v_task.tester_id
          RETURNING * INTO v_tester_wallet;

          IF v_deducted > 0 THEN
            UPDATE public.user_wallets
            SET available_stars = available_stars + v_deducted,
                total_penalties_received = total_penalties_received + v_deducted,
                total_earned_stars = total_earned_stars + v_deducted,
                updated_at = v_now
            WHERE user_id = v_task.app_owner_id
            RETURNING * INTO v_owner_wallet;

            INSERT INTO public.star_transactions (
              user_id, counterparty_user_id, card_id, task_id, tx_type,
              stars_delta, reserved_delta, balance_after, reserved_after, reason, idempotency_key
            ) VALUES
            (
              v_task.tester_id, v_task.app_owner_id, v_task.card_id, v_task.id, 'missed_day_penalty_out',
              -v_deducted, 0, v_tester_wallet.available_stars, v_tester_wallet.reserved_stars,
              'خصم مخالفة يوم مفقود (' || v_check_date::text || ') - ' || v_task.app_name,
              'penalty_out_' || v_violation_id::text
            ),
            (
              v_task.app_owner_id, v_task.tester_id, v_task.card_id, v_task.id, 'missed_day_penalty_in',
              v_deducted, 0, v_owner_wallet.available_stars, v_owner_wallet.reserved_stars,
              'تعويض مخالفة مختبر ليوم (' || v_check_date::text || ') - ' || v_task.app_name,
              'penalty_in_' || v_violation_id::text
            ) ON CONFLICT (idempotency_key) DO NOTHING;

            INSERT INTO public.star_transfers (
              from_user_id, to_user_id, card_id, task_id, transfer_type, stars_amount, reason, idempotency_key
            ) VALUES (
              v_task.tester_id, v_task.app_owner_id, v_task.card_id, v_task.id, 'missed_day_penalty',
              v_deducted, 'تحويل مخالفة التغيب عن الإثبات اليومي (' || v_check_date::text || ')',
              'penalty_xfer_' || v_violation_id::text
            ) ON CONFLICT (idempotency_key) DO NOTHING;
          END IF;

          UPDATE public.user_violations
          SET penalty_stars_deducted = v_deducted,
              penalty_stars_transferred = v_deducted
          WHERE id = v_violation_id;

          UPDATE public.individual_test_tasks
          SET violations_count = violations_count + 1
          WHERE id = v_task.id;

          PERFORM public.refresh_owner_cards_balance_status(v_task.app_owner_id);

          INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
          VALUES
          (
            'notif_viol_tester_' || v_violation_id::text,
            v_task.tester_id,
            'تم تسجيل مخالفة تغيّب يومي (' || v_deducted || ' نجمة)',
            'تغيبت عن رفع الإثبات اليومي لتاريخ ' || v_check_date::text || ' في تطبيق «' || v_task.app_name || '». إجمالي مخالفاتك الآن: ' || v_tester_wallet.violations_count || '.',
            'error',
            false,
            v_now
          ),
          (
            'notif_viol_owner_' || v_violation_id::text,
            v_task.app_owner_id,
            'تعويض مخالفة مختبر (+' || v_deducted || ' نجمة)',
            'تم تحويل ' || v_deducted || ' نجمة إلى رصيدك تعويضاً عن تغيب أحد المختبرين بتاريخ ' || v_check_date::text || ' عن تطبيق «' || v_task.app_name || '».',
            'info',
            false,
            v_now
          ) ON CONFLICT (id) DO NOTHING;
        END IF;
      END IF;

      v_check_date := v_check_date + 1;
    END LOOP;

    UPDATE public.individual_test_tasks
    SET last_settled_utc_date = GREATEST(COALESCE(last_settled_utc_date, v_start_date - 1), v_utc_today - 1),
        updated_at = v_now
    WHERE id = v_task.id;
  END LOOP;

  FOR v_grace_card IN
    SELECT *
    FROM public.cards
    WHERE status = 'insufficient_balance'
      AND insufficient_balance_since IS NOT NULL
      AND insufficient_balance_since <= (v_now - make_interval(days => COALESCE(v_settings.grace_days_before_card_delete, 3)))
      AND (
        (p_target_user_id IS NULL AND v_is_admin)
        OR owner_id = v_uid
      )
    FOR UPDATE
  LOOP
    v_released_total := 0;
    FOR v_task_rel IN
      SELECT * FROM public.individual_test_tasks
      WHERE card_id = v_grace_card.id AND reserved_stars_remaining > 0
      FOR UPDATE
    LOOP
      v_released_total := v_released_total + COALESCE(v_task_rel.wallet_reserved_stars_remaining,v_task_rel.reserved_stars_remaining);
      UPDATE public.individual_test_tasks
      SET status = 'deleted_card',
          reserved_stars_remaining = 0,
          card_reserved_stars_remaining = 0,
          wallet_reserved_stars_remaining = 0,
          updated_at = v_now
      WHERE id = v_task_rel.id;
    END LOOP;

    IF v_released_total > 0 THEN
      v_owner_wallet := public.ensure_user_wallet(v_grace_card.owner_id);
      UPDATE public.user_wallets
      SET reserved_stars = GREATEST(0, reserved_stars - v_released_total),
          available_stars = available_stars + LEAST(v_released_total, v_owner_wallet.reserved_stars),
          updated_at = v_now
      WHERE user_id = v_grace_card.owner_id
      RETURNING * INTO v_owner_wallet;

      INSERT INTO public.star_transactions (
        user_id, card_id, tx_type, stars_delta, reserved_delta,
        balance_after, reserved_after, reason, idempotency_key
      ) VALUES (
        v_grace_card.owner_id,
        v_grace_card.id,
        'escrow_release',
        LEAST(v_released_total, v_owner_wallet.reserved_stars + v_released_total),
        -LEAST(v_released_total, v_owner_wallet.reserved_stars + v_released_total),
        v_owner_wallet.available_stars,
        v_owner_wallet.reserved_stars,
        'تحرير ضمانات مهام بطاقة محذوفة بعد انتهاء مهلة الرصيد',
        'grace_release_' || v_grace_card.id
      ) ON CONFLICT (idempotency_key) DO NOTHING;
    END IF;

    INSERT INTO public.card_star_wallets(card_id,owner_id) VALUES(v_grace_card.id,v_grace_card.owner_id) ON CONFLICT(card_id) DO NOTHING;
    UPDATE public.card_star_wallets SET forfeited_stars=forfeited_stars+available_stars+reserved_stars,
      available_stars=0,reserved_stars=0,is_closed=true,closed_at=v_now,updated_at=v_now
    WHERE card_id=v_grace_card.id AND is_closed=false;
    INSERT INTO public.card_star_transactions(card_id,owner_id,tx_type,available_after,reserved_after,reason,idempotency_key,metadata)
    VALUES(v_grace_card.id,v_grace_card.owner_id,'card_balance_forfeited',0,0,'إلغاء رصيد البطاقة نهائياً بعد الحذف التلقائي',
      'card_balance_forfeited_'||v_grace_card.id,jsonb_build_object('automatic_grace_deletion',true))
    ON CONFLICT(idempotency_key) DO NOTHING;
    UPDATE public.cards
    SET status = 'deleted_violations',
        deleted_reason = 'استمرار نقص رصيد النجوم وعدم تسوية المخالفة لأكثر من ' || COALESCE(v_settings.grace_days_before_card_delete, 3) || ' أيام',
        deleted_at = v_now,
        deleted_by = 'system_auto_grace',
        is_paused = true,
        active_testers_count = 0
    WHERE id = v_grace_card.id;

    UPDATE public.user_wallets
    SET negative_notes_count = negative_notes_count + 1,
        violations_count = violations_count + 1,
        updated_at = v_now
    WHERE user_id = v_grace_card.owner_id;

    UPDATE public.users
    SET negative_notes_count = COALESCE(negative_notes_count, 0) + 1
    WHERE id = v_grace_card.owner_id;

    INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
    VALUES (
      'notif_card_del_grace_' || v_grace_card.id,
      v_grace_card.owner_id,
      'تم حذف بطاقة «' || v_grace_card.app_name || '» تلقائياً',
      'تم نقل بطاقتك إلى حالة الحذف بسبب استمرار نقص رصيد النجوم لأكثر من ' || COALESCE(v_settings.grace_days_before_card_delete, 3) || ' أيام، وسُجلت ملاحظة سلبية على حسابك.',
      'error',
      false,
      v_now
    ) ON CONFLICT (id) DO NOTHING;

    v_cards_deleted := v_cards_deleted + 1;
  END LOOP;

  FOR v_freeze_user IN
    SELECT *
    FROM public.user_wallets
    WHERE is_frozen = false
      AND violations_count > COALESCE(v_settings.max_violations_before_freeze, 3)
      AND (
        (p_target_user_id IS NULL AND v_is_admin)
        OR user_id = v_uid
      )
    FOR UPDATE
  LOOP
    UPDATE public.user_wallets
    SET is_frozen = true,
        freeze_reason = 'تجاوز الحد المسموح للمخالفات (' || v_freeze_user.violations_count || ' / ' || COALESCE(v_settings.max_violations_before_freeze, 3) || ')',
        frozen_at = v_now,
        frozen_by = 'system_auto_freeze',
        updated_at = v_now
    WHERE user_id = v_freeze_user.user_id;

    INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
    VALUES (
      'notif_acct_freeze_' || v_freeze_user.user_id || '_' || extract(epoch from v_now)::bigint,
      v_freeze_user.user_id,
      'تم تجميد حسابك مؤقتاً بسبب المخالفات',
      'تجاوز حسابك الحد الأقصى المسموح به للمخالفات (' || v_freeze_user.violations_count || ' مخالفات). تواصل مع الإدارة لمراجعة حسابك وفك التجميد.',
      'error',
      false,
      v_now
    ) ON CONFLICT (id) DO NOTHING;

    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
    VALUES (
      'system_auto_freeze',
      'auto_freeze_account',
      v_freeze_user.user_id,
      jsonb_build_object('violations_count', v_freeze_user.violations_count, 'limit', v_settings.max_violations_before_freeze)
    );

    v_accounts_frozen := v_accounts_frozen + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'settled', true,
    'violations_logged', v_violations_logged,
    'cards_deleted', v_cards_deleted,
    'accounts_frozen', v_accounts_frozen
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.refresh_owner_cards_balance_status(p_owner_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE v_settings public.star_system_settings%ROWTYPE; v_required integer;
BEGIN
 IF p_owner_id IS NULL THEN RETURN; END IF;
 SELECT * INTO v_settings FROM public.star_system_settings WHERE id=1;
 v_required:=1+COALESCE(v_settings.testing_duration_days,14);
 UPDATE public.cards c SET status=CASE WHEN COALESCE(c.active_testers_count,0)>0 THEN 'testing' ELSE 'available' END,
  insufficient_balance_since=NULL,is_paused=false,updated_at=now()
 FROM public.card_star_wallets cw JOIN public.user_wallets uw ON uw.user_id=cw.owner_id
 WHERE c.id=cw.card_id AND c.owner_id=p_owner_id AND cw.owner_id=p_owner_id
  AND c.status='insufficient_balance' AND COALESCE(c.is_suspended,false)=false
  AND cw.is_closed=false AND NOT uw.is_frozen AND cw.available_stars+uw.available_stars>=v_required;
END;
$function$;
CREATE OR REPLACE FUNCTION public.admin_delete_user_atomic(p_target_user_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_caller text := NULLIF(trim(COALESCE((auth.uid())::text, '')), '');
  v_is_service boolean := (
    current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(auth.role(), '') = 'service_role'
  );
  v_is_admin boolean := public.is_app_admin();
  v_clean_target text := trim(COALESCE(p_target_user_id, ''));
  v_target public.users%ROWTYPE;
  v_identity_ids text[] := ARRAY[]::text[];
  v_public_asset_urls text[] := ARRAY[]::text[];
  v_proof_paths text[] := ARRAY[]::text[];
  v_attempt_paths text[] := ARRAY[]::text[];
  v_card RECORD;
  v_task RECORD;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_card_wallet public.card_star_wallets%ROWTYPE;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF NOT v_is_service AND NOT v_is_admin THEN
    RAISE EXCEPTION 'Forbidden: platform admin access required to delete user accounts';
  END IF;

  IF v_clean_target = '' THEN
    RAISE EXCEPTION 'Target user ID is required';
  END IF;

  IF v_caller IS NOT NULL AND v_clean_target = v_caller THEN
    RAISE EXCEPTION 'Forbidden: cannot delete active admin account';
  END IF;

  SELECT * INTO v_target
  FROM public.users
  WHERE id = v_clean_target
  FOR UPDATE;

  IF NOT FOUND THEN
    DELETE FROM auth.users WHERE id::text = v_clean_target;
    RETURN jsonb_build_object(
      'deleted', true,
      'already_missing', true,
      'user_id', v_clean_target,
      'email', '',
      'identity_ids', jsonb_build_array(v_clean_target),
      'public_asset_urls', '[]'::jsonb,
      'public_asset_paths', '[]'::jsonb,
      'proof_storage_paths', '[]'::jsonb
    );
  END IF;

  IF lower(trim(COALESCE(v_target.email, ''))) = 'lgzal2027@gmail.com' THEN
    RAISE EXCEPTION 'Forbidden: primary platform admin account cannot be deleted';
  END IF;

  v_identity_ids := ARRAY[v_clean_target];

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT asset_val
      FROM (
        SELECT NULLIF(trim(COALESCE(v_target.avatar_url, '')), '') AS asset_val
        UNION ALL
        SELECT NULLIF(trim(COALESCE(c.app_icon_url, '')), '') AS asset_val
        FROM public.cards c
        WHERE c.owner_id = v_clean_target
      ) a
      WHERE asset_val IS NOT NULL
    ),
    ARRAY[]::text[]
  ) INTO v_public_asset_urls;

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT ip.storage_path
      FROM public.individual_proofs ip
      WHERE (
        ip.tester_id = v_clean_target
        OR ip.app_owner_id = v_clean_target
        OR ip.card_id IN (SELECT id FROM public.cards WHERE owner_id = v_clean_target)
      )
        AND ip.storage_path IS NOT NULL
        AND trim(ip.storage_path) <> ''
    ),
    ARRAY[]::text[]
  ) INTO v_proof_paths;

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT ipa.storage_path
      FROM public.individual_proof_attempts ipa
      JOIN public.individual_proofs ip ON ip.id = ipa.proof_id
      WHERE (
        ip.tester_id = v_clean_target
        OR ip.app_owner_id = v_clean_target
        OR ip.card_id IN (SELECT id FROM public.cards WHERE owner_id = v_clean_target)
      )
        AND ipa.storage_path IS NOT NULL
        AND trim(ipa.storage_path) <> ''
    ),
    ARRAY[]::text[]
  ) INTO v_attempt_paths;

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT p_path
      FROM unnest(v_proof_paths || v_attempt_paths) AS p_path
      WHERE p_path IS NOT NULL AND trim(p_path) <> ''
    ),
    ARRAY[]::text[]
  ) INTO v_proof_paths;

  FOR v_task IN
    SELECT * FROM public.individual_test_tasks
    WHERE tester_id = v_clean_target AND app_owner_id <> v_clean_target
      AND reserved_stars_remaining > 0
    FOR UPDATE
  LOOP
    v_owner_wallet := public.ensure_user_wallet(v_task.app_owner_id);

    IF COALESCE(v_task.wallet_reserved_stars_remaining, 0) > 0 THEN
      UPDATE public.user_wallets
      SET reserved_stars = GREATEST(0, reserved_stars - v_task.wallet_reserved_stars_remaining),
          available_stars = available_stars + LEAST(v_task.wallet_reserved_stars_remaining, v_owner_wallet.reserved_stars),
          updated_at = now()
      WHERE user_id = v_task.app_owner_id RETURNING * INTO v_owner_wallet;

      INSERT INTO public.star_transactions (
        user_id, card_id, task_id, tx_type, stars_delta, reserved_delta,
        balance_after, reserved_after, reason, idempotency_key
      ) VALUES (
        v_task.app_owner_id, v_task.card_id, v_task.id, 'escrow_release',
        v_task.wallet_reserved_stars_remaining, -v_task.wallet_reserved_stars_remaining,
        v_owner_wallet.available_stars, v_owner_wallet.reserved_stars,
        'استرداد الجزء العام من ضمان المهمة عند حذف حساب المختبر',
        'admin_delete_tester_wallet_release_' || v_task.id::text
      ) ON CONFLICT (idempotency_key) DO NOTHING;
    END IF;

    IF COALESCE(v_task.card_reserved_stars_remaining, 0) > 0 THEN
      UPDATE public.card_star_wallets
      SET reserved_stars = GREATEST(0, reserved_stars - v_task.card_reserved_stars_remaining),
          available_stars = available_stars + LEAST(v_task.card_reserved_stars_remaining, reserved_stars),
          updated_at = now()
      WHERE card_id = v_task.card_id RETURNING * INTO v_card_wallet;

      INSERT INTO public.card_star_transactions (
        card_id, owner_id, task_id, tx_type, stars_delta, reserved_delta,
        available_after, reserved_after, reason, idempotency_key, metadata
      ) VALUES (
        v_task.card_id, v_task.app_owner_id, v_task.id, 'card_escrow_release',
        v_task.card_reserved_stars_remaining, -v_task.card_reserved_stars_remaining,
        v_card_wallet.available_stars, v_card_wallet.reserved_stars,
        'إعادة رصيد البطاقة المحجوز إلى البطاقة نفسها بعد حذف حساب المختبر',
        'admin_delete_tester_card_release_' || v_task.id::text,
        jsonb_build_object('card_only', true)
      ) ON CONFLICT (idempotency_key) DO NOTHING;
    END IF;
  END LOOP;

  FOR v_card IN
    SELECT id FROM public.cards WHERE owner_id = v_clean_target FOR UPDATE
  LOOP
    PERFORM public.delete_card_with_cascade_atomic(v_card.id);
  END LOOP;

  IF to_regclass('public.reviews') IS NOT NULL THEN
    DELETE FROM public.reviews
    WHERE reviewer_id = v_clean_target OR reviewed_user_id = v_clean_target;
  END IF;

  IF to_regclass('public.notifications') IS NOT NULL THEN
    DELETE FROM public.notifications WHERE user_id = v_clean_target;
  END IF;

  DELETE FROM public.individual_proof_attempts
  WHERE proof_id IN (
    SELECT id FROM public.individual_proofs
    WHERE tester_id = v_clean_target OR app_owner_id = v_clean_target
  );
  DELETE FROM public.individual_proofs
  WHERE tester_id = v_clean_target OR app_owner_id = v_clean_target;
  DELETE FROM public.individual_test_tasks
  WHERE tester_id = v_clean_target OR app_owner_id = v_clean_target;
  DELETE FROM public.user_violations
  WHERE user_id = v_clean_target OR beneficiary_owner_id = v_clean_target;
  DELETE FROM public.star_transfers
  WHERE from_user_id = v_clean_target OR to_user_id = v_clean_target;
  DELETE FROM public.star_transactions
  WHERE user_id = v_clean_target OR counterparty_user_id = v_clean_target;
  DELETE FROM public.user_wallets WHERE user_id = v_clean_target;



  DELETE FROM public.users WHERE id = v_clean_target;
  DELETE FROM auth.users WHERE id::text = v_clean_target;

  IF v_caller IS NOT NULL AND to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
    VALUES (
      v_caller,
      'admin_delete_user',
      v_clean_target,
      jsonb_build_object(
        'email', v_target.email,
        'name', v_target.name,
        'identity_ids_count', COALESCE(array_length(v_identity_ids, 1), 0),
        'public_asset_urls_count', COALESCE(array_length(v_public_asset_urls, 1), 0),
        'proof_paths_count', COALESCE(array_length(v_proof_paths, 1), 0)
      )
    );
  END IF;

  RETURN jsonb_build_object(
    'deleted', true,
    'already_missing', false,
    'user_id', v_clean_target,
    'email', COALESCE(v_target.email, ''),
    'identity_ids', to_jsonb(v_identity_ids),
    'public_asset_urls', to_jsonb(v_public_asset_urls),
    'public_asset_paths', to_jsonb(v_public_asset_urls),
    'proof_storage_paths', to_jsonb(v_proof_paths)
  );
END;
$function$;

DO $migration$
DECLARE v_tx record; v_wallet public.user_wallets%ROWTYPE;
BEGIN
  FOR v_tx IN
    SELECT st.user_id,st.card_id,st.stars_delta
    FROM public.star_transactions st
    JOIN public.cards c ON c.id=st.card_id AND c.owner_id=st.user_id
    WHERE st.tx_type='publish_bonus' AND st.stars_delta>0
      AND NOT EXISTS (SELECT 1 FROM public.card_star_transactions cst
                      WHERE cst.idempotency_key='card_publish_fund_'||st.card_id)
    ORDER BY st.created_at,st.card_id
  LOOP
    IF EXISTS(SELECT 1 FROM public.card_star_wallets WHERE card_id=v_tx.card_id) THEN CONTINUE; END IF;
    UPDATE public.user_wallets SET available_stars=available_stars-v_tx.stars_delta,updated_at=now()
    WHERE user_id=v_tx.user_id AND available_stars>=v_tx.stars_delta RETURNING * INTO v_wallet;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Cannot reclassify legacy publish bonus for card %: insufficient available stars',v_tx.card_id;
    END IF;
    INSERT INTO public.card_star_wallets(card_id,owner_id,available_stars,total_funded_stars)
    VALUES(v_tx.card_id,v_tx.user_id,v_tx.stars_delta,v_tx.stars_delta);
    INSERT INTO public.star_transactions(user_id,card_id,tx_type,stars_delta,reserved_delta,balance_after,reserved_after,reason,idempotency_key,metadata)
    VALUES(v_tx.user_id,v_tx.card_id,'admin_adjustment',-v_tx.stars_delta,0,v_wallet.available_stars,v_wallet.reserved_stars,
      'إعادة تصنيف مكافأة النشر القديمة إلى رصيد خاص ببطاقتها فقط',
      'card_bonus_reclassify_'||v_tx.card_id,jsonb_build_object('card_scoped_migration',true,'card_id',v_tx.card_id))
    ON CONFLICT(idempotency_key) DO NOTHING;
    INSERT INTO public.card_star_transactions(card_id,owner_id,tx_type,stars_delta,reserved_delta,available_after,reserved_after,reason,idempotency_key,metadata)
    VALUES(v_tx.card_id,v_tx.user_id,'card_publish_fund',v_tx.stars_delta,0,v_tx.stars_delta,0,
      'ترحيل مكافأة النشر السابقة إلى رصيد البطاقة المخصص',
      'card_publish_fund_'||v_tx.card_id,jsonb_build_object('migrated_from_legacy_publish_bonus',true))
    ON CONFLICT(idempotency_key) DO NOTHING;
  END LOOP;
END;
$migration$;

NOTIFY pgrst, 'reload schema';
