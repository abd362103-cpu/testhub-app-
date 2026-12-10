-- Pay proof rewards incrementally so a new card can start with its one-star
-- installation-proof reserve. Every accepted daily proof then charges one star.
-- Card-scoped available funds are always consumed before the owner's general wallet.
-- If the owner cannot pay, the proof remains pending because the review transaction rolls back.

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
  v_required_escrow := 1; -- reserve one star for the first installation proof only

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
    'تم حجز نجمة واحدة للإثبات الأول من رصيد البطاقة أولاً ثم الرصيد العام. بعد ذلك تُخصم نجمة عند قبول كل إثبات يومي من رصيد البطاقة ثم الرصيد العام، لمدة '||v_days||' يوماً.',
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
  v_reserved_release integer := 0;
  v_card_extra integer := 0;
  v_wallet_extra integer := 0;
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
  v_reserved_release:=v_card_release+v_wallet_release;
  -- Consume the task's first-proof reservation, then charge each later proof from
  -- this card's available bucket before the owner's general available wallet.
  v_card_extra:=LEAST(GREATEST(0,v_reward-v_reserved_release),v_card_wallet.available_stars);
  v_wallet_extra:=LEAST(GREATEST(0,v_reward-v_reserved_release-v_card_extra),v_owner_wallet.available_stars);
  v_actual_escrow_release:=v_reserved_release+v_card_extra+v_wallet_extra;
  IF v_actual_escrow_release < v_reward THEN
    RAISE EXCEPTION 'Insufficient owner stars to pay this proof. Earn stars by testing other applications, then accept this proof.';
  END IF;

  IF v_actual_escrow_release > 0 THEN
    IF v_card_release>0 OR v_card_extra>0 THEN
      UPDATE public.card_star_wallets SET available_stars=available_stars-v_card_extra,reserved_stars=reserved_stars-v_card_release,total_spent_stars=total_spent_stars+v_card_release+v_card_extra,updated_at=v_now
      WHERE card_id=v_proof.card_id RETURNING * INTO v_card_wallet;
      INSERT INTO public.card_star_transactions(card_id,owner_id,task_id,proof_id,tx_type,stars_delta,reserved_delta,available_after,reserved_after,reason,idempotency_key,metadata)
      VALUES(v_proof.card_id,v_proof.app_owner_id,v_proof.task_id,v_proof.id,'card_proof_reward',-v_card_extra,-v_card_release,
       v_card_wallet.available_stars,v_card_wallet.reserved_stars,'صرف مكافأة إثبات مقبول من رصيد البطاقة',
       'card_proof_reward_'||v_proof.id::text,jsonb_build_object('proof_kind',v_proof.proof_kind,'tester_id',v_proof.tester_id))
      ON CONFLICT(idempotency_key) DO NOTHING;
    END IF;
    IF v_wallet_release>0 OR v_wallet_extra>0 THEN
      UPDATE public.user_wallets
      SET available_stars=available_stars-v_wallet_extra,
          reserved_stars=reserved_stars-v_wallet_release,
          total_spent_stars=total_spent_stars+v_wallet_release+v_wallet_extra,
          updated_at=v_now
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
      -v_wallet_extra,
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
        reserved_stars_remaining=GREATEST(0,reserved_stars_remaining-v_reserved_release),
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
        reserved_stars_remaining=GREATEST(0,reserved_stars_remaining-v_reserved_release),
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

  PERFORM public.refresh_owner_cards_balance_status(v_proof.tester_id);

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
 v_required:=1;
 UPDATE public.cards c SET status=CASE WHEN COALESCE(c.active_testers_count,0)>0 THEN 'testing' ELSE 'available' END,
  insufficient_balance_since=NULL,is_paused=false,updated_at=now()
 FROM public.card_star_wallets cw JOIN public.user_wallets uw ON uw.user_id=cw.owner_id
 WHERE c.id=cw.card_id AND c.owner_id=p_owner_id AND cw.owner_id=p_owner_id
  AND c.status='insufficient_balance' AND COALESCE(c.is_suspended,false)=false
  AND cw.is_closed=false AND NOT uw.is_frozen AND cw.available_stars+uw.available_stars>=v_required;
END;
$function$;

ALTER TABLE public.individual_test_tasks
  ALTER COLUMN reserved_stars_total SET DEFAULT 1,
  ALTER COLUMN reserved_stars_remaining SET DEFAULT 1;
