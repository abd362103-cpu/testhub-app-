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


-- Shared row-lock order: card -> task -> proof, aligned with cascade deletion.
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

  -- Lock order is card -> task -> proof, matching card deletion and avoiding deadlocks.
  -- Read identifiers first without a row lock, then acquire all locks in the shared order.
  SELECT * INTO v_proof FROM public.individual_proofs WHERE id = p_proof_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Proof not found';
  END IF;

  SELECT * INTO v_card FROM public.cards WHERE id = v_proof.card_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Application card not found';
  END IF;

  SELECT * INTO v_task FROM public.individual_test_tasks WHERE id = v_proof.task_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Testing task not found';
  END IF;

  SELECT * INTO v_proof FROM public.individual_proofs WHERE id = p_proof_id FOR UPDATE;
  IF NOT FOUND OR v_proof.card_id IS DISTINCT FROM v_card.id OR v_proof.task_id IS DISTINCT FROM v_task.id THEN
    RAISE EXCEPTION 'Proof changed or was removed during review';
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


-- Keep schema defaults aligned for any future inserts that omit snapshots.
ALTER TABLE public.individual_test_tasks
  ALTER COLUMN download_reward_stars SET DEFAULT 1,
  ALTER COLUMN daily_reward_stars SET DEFAULT 1,
  ALTER COLUMN reserved_stars_total SET DEFAULT 15,
  ALTER COLUMN reserved_stars_remaining SET DEFAULT 15;

ALTER TABLE public.star_system_settings
  ALTER COLUMN publish_reward_stars SET DEFAULT 5,
  ALTER COLUMN download_proof_reward_stars SET DEFAULT 1,
  ALTER COLUMN daily_proof_reward_stars SET DEFAULT 1;
