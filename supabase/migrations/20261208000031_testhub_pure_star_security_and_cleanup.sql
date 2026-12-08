-- ============================================================================
-- TestHub Migration 031: Pure Individual Star System Security & Legacy Cleanup
-- ============================================================================
-- Executes strictly in order:
--   1. Completely purges all legacy group & exchange triggers, functions,
--      storage policies, and tables.
--   2. Hardens schema access & core SECURITY DEFINER identity/access helpers
--      WITHOUT dropping RLS-referenced helpers.
--   3. Guarantees SECURITY DEFINER + `SET search_path = public, pg_temp` +
--      `GRANT EXECUTE ... TO authenticated` for all Individual Star System and
--      Admin Dashboard RPCs, returning hydrated card/link data on task start.
--   4. Rebuilds pure Individual Star RLS policies on tables & `storage.objects`
--      with zero legacy group or `individual_proof_attempts` policy references.
--   5. Reloads PostgREST schema cache (`NOTIFY pgrst, 'reload schema';`).
-- ============================================================================

-- ============================================================================
-- SECTION 1: Purge Legacy Group & Exchange System Completely
-- ============================================================================

DROP TRIGGER IF EXISTS trg_cards_enforce_fixed_15 ON public.cards;
DROP TRIGGER IF EXISTS trg_cards_guard_group_lifecycle ON public.cards;
ALTER TABLE public.cards DROP CONSTRAINT IF EXISTS chk_cards_required_testers_range;

DROP POLICY IF EXISTS "testhub_chat_uploads_select_authorized" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_select_authorized" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_insert_member" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_admin_update" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_admin_delete" ON storage.objects;

DO $$
DECLARE
  v_sig text;
  v_legacy_funcs text[] := ARRAY[
    'accept_exchange_atomic',
    'create_shared_session_atomic',
    'append_shared_note_atomic',
    'exit_shared_session_atomic',
    'extract_android_package_name',
    'normalize_app_url',
    'compute_app_fingerprint',
    'is_group_member',
    'is_group_member_text',
    'is_group_active',
    'is_group_active_text',
    'is_group_before_cleanup',
    'get_group_counts',
    'calculate_group_elapsed_days',
    'check_app_duplicate',
    'can_access_group_private_data',
    'can_access_group_card',
    'trg_test_groups_lifecycle_guard',
    'trg_group_members_before_insert',
    'trg_group_apps_before_insert',
    'trg_group_member_uid_integrity',
    'trg_group_members_after_delete_cleanup',
    'trg_group_app_tasks_guard',
    'trg_group_daily_proofs_guard',
    'trg_cards_enforce_fixed_15',
    'trg_cards_guard_group_lifecycle',
    'activate_test_group_internal',
    'activate_test_group',
    'create_waiting_test_group',
    'join_test_group_atomic',
    'create_card_and_assign_group_atomic',
    'get_public_waiting_group_summary',
    'get_public_active_groups',
    'get_group_private_details',
    'get_my_test_groups',
    'get_server_test_day_info',
    'record_group_task_step_atomic',
    'credit_expired_pending_group_proofs_atomic',
    'submit_group_daily_proof_atomic',
    'review_group_daily_proof_atomic',
    'send_group_private_message_atomic',
    'mark_group_private_messages_read_atomic',
    'get_tester_group_stats',
    'get_group_workspace_state',
    'get_public_group_apps_preview',
    'update_waiting_group_app_atomic',
    'delete_waiting_group_app_atomic',
    'can_read_chat_upload_object',
    'can_read_group_proof_object'
  ];
BEGIN
  FOR v_sig IN
    SELECT p.oid::regprocedure::text
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = ANY(v_legacy_funcs)
  LOOP
    EXECUTE format('DROP FUNCTION IF EXISTS %s CASCADE', v_sig);
  END LOOP;
END $$;

DROP TABLE IF EXISTS
  public.group_private_messages,
  public.group_daily_proof_attempts,
  public.group_daily_proofs,
  public.group_app_tasks,
  public.group_apps,
  public.group_members,
  public.app_fingerprints,
  public.test_groups,
  public.daily_proofs,
  public.shared_sessions,
  public.exchange_requests
CASCADE;

-- ============================================================================
-- SECTION 2: Core Schema Usage & SECURITY DEFINER Identity / Access Helpers
-- ============================================================================

GRANT USAGE ON SCHEMA public TO anon, authenticated;

-- Never DROP RLS-referenced helpers (firebase_uid, is_app_admin,
-- is_user_active_account, has_staff_permission, is_user_unfrozen_and_active).
CREATE OR REPLACE FUNCTION public.firebase_uid()
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_raw_sub text := left(
    trim(COALESCE(
      NULLIF(auth.jwt() ->> 'sub', ''),
      NULLIF(auth.jwt() ->> 'user_id', '')
    )),
    128
  );
  v_mapped_id text;
BEGIN
  IF v_raw_sub IS NULL OR v_raw_sub = '' THEN
    RETURN NULL;
  END IF;

  IF to_regclass('public.user_identity_mappings') IS NOT NULL THEN
    SELECT user_id
    INTO v_mapped_id
    FROM public.user_identity_mappings
    WHERE firebase_uid = v_raw_sub;

    IF v_mapped_id IS NOT NULL THEN
      RETURN v_mapped_id;
    END IF;
  END IF;

  RETURN v_raw_sub;
END;
$$;

CREATE OR REPLACE FUNCTION public.is_app_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = public.firebase_uid()
      AND COALESCE(u.is_admin, false) = true
      AND COALESCE(u.is_banned, false) = false
  );
$$;

CREATE OR REPLACE FUNCTION public.is_user_active_account()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.firebase_uid() IS NOT NULL
    AND NOT EXISTS (
      SELECT 1
      FROM public.users u
      WHERE u.id = public.firebase_uid()
        AND (COALESCE(u.is_banned, false) = true OR COALESCE(u.is_restricted, false) = true)
    );
$$;

CREATE OR REPLACE FUNCTION public.has_staff_permission(p_permission text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = public.firebase_uid()
      AND COALESCE(u.is_banned, false) = false
      AND COALESCE(u.is_restricted, false) = false
      AND COALESCE(u.staff_role, 'user') IN ('supervisor', 'moderator')
      AND COALESCE((u.staff_permissions ->> p_permission)::boolean, false) = true
  );
$$;

CREATE OR REPLACE FUNCTION public.is_user_unfrozen_and_active(
  p_user_id text DEFAULT public.firebase_uid()
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ok boolean := false;
BEGIN
  IF p_user_id IS NULL OR trim(p_user_id) = '' THEN
    RETURN false;
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    LEFT JOIN public.user_wallets w ON w.user_id = u.id
    WHERE u.id = p_user_id
      AND COALESCE(u.is_banned, false) = false
      AND COALESCE(u.is_restricted, false) = false
      AND COALESCE(w.is_frozen, false) = false
  ) INTO v_ok;

  RETURN v_ok;
END;
$$;

CREATE OR REPLACE FUNCTION public.ensure_user_wallet(p_user_id text)
RETURNS public.user_wallets
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_wallet public.user_wallets%ROWTYPE;
BEGIN
  IF p_user_id IS NULL OR trim(p_user_id) = '' THEN
    RAISE EXCEPTION 'Invalid user id for wallet';
  END IF;

  INSERT INTO public.user_wallets (user_id)
  VALUES (p_user_id)
  ON CONFLICT (user_id) DO NOTHING;

  SELECT *
  INTO v_wallet
  FROM public.user_wallets
  WHERE user_id = p_user_id
  FOR UPDATE;

  RETURN v_wallet;
END;
$$;

-- ============================================================================
-- SECTION 3: Pure Individual Star RPCs (Hydrated URLs & Atomic Cascade Delete)
-- ============================================================================

DO $$
DECLARE
  v_sig text;
  v_rpcs text[] := ARRAY[
    'start_individual_test_task_atomic',
    'get_my_individual_testing_state',
    'delete_card_with_cascade_atomic',
    'admin_delete_user_atomic'
  ];
BEGIN
  FOR v_sig IN
    SELECT p.oid::regprocedure::text
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = ANY(v_rpcs)
  LOOP
    EXECUTE format('DROP FUNCTION IF EXISTS %s', v_sig);
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.start_individual_test_task_atomic(p_card_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_tester_id text := public.firebase_uid();
  v_card public.cards%ROWTYPE;
  v_owner_wallet public.user_wallets%ROWTYPE;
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
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  IF p_card_id IS NULL OR trim(p_card_id) = '' THEN
    RAISE EXCEPTION 'Application card ID is required';
  END IF;

  SELECT * INTO v_card FROM public.cards WHERE id = p_card_id FOR UPDATE;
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

  v_tester_wallet := public.ensure_user_wallet(v_tester_id);
  IF NOT public.is_user_active_account() OR v_tester_wallet.is_frozen THEN
    RAISE EXCEPTION 'Account frozen or restricted: حسابك مجمد أو مقيد ولا يمكنك بدء اختبارات جديدة';
  END IF;

  SELECT * INTO v_existing
  FROM public.individual_test_tasks
  WHERE card_id = p_card_id AND tester_id = v_tester_id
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

  INSERT INTO public.star_system_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;
  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  v_dl_reward := COALESCE(v_settings.download_proof_reward_stars, 3);
  v_daily_reward := COALESCE(v_settings.daily_proof_reward_stars, 1);
  v_days := COALESCE(v_settings.testing_duration_days, 14);
  v_required_escrow := v_dl_reward + (v_days * v_daily_reward);

  v_owner_wallet := public.ensure_user_wallet(v_card.owner_id);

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

  IF v_owner_wallet.available_stars < v_required_escrow THEN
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
      'available_stars', v_owner_wallet.available_stars,
      'message', 'تعذر بدء الاختبار لأن رصيد صاحب التطبيق من النجوم غير كافٍ حالياً، وتم إيقاف البطاقة وتعتيمها لحين توفر الرصيد.'
    );
  END IF;

  UPDATE public.user_wallets
  SET available_stars = available_stars - v_required_escrow,
      reserved_stars = reserved_stars + v_required_escrow,
      updated_at = now()
  WHERE user_id = v_card.owner_id
  RETURNING available_stars, reserved_stars INTO v_new_owner_avail, v_new_owner_res;

  INSERT INTO public.individual_test_tasks (
    card_id, app_owner_id, tester_id, status,
    download_reward_stars, daily_reward_stars,
    reserved_stars_total, reserved_stars_remaining, target_days
  ) VALUES (
    v_card.id, v_card.owner_id, v_tester_id, 'pending_steps',
    v_dl_reward, v_daily_reward,
    v_required_escrow, v_required_escrow, v_days
  )
  RETURNING * INTO v_task;

  INSERT INTO public.star_transactions (
    user_id, counterparty_user_id, card_id, task_id, tx_type,
    stars_delta, reserved_delta, balance_after, reserved_after, reason, idempotency_key
  ) VALUES (
    v_card.owner_id, v_tester_id, v_card.id, v_task.id, 'escrow_reserve',
    -v_required_escrow, v_required_escrow, v_new_owner_avail, v_new_owner_res,
    'حجز نجوم ضمان لاختبار تطبيق «' || v_card.app_name || '»',
    'escrow_reserve_' || v_task.id::text
  ) ON CONFLICT (idempotency_key) DO NOTHING;

  UPDATE public.cards
  SET joined_testers_count = COALESCE(joined_testers_count, 0) + 1,
      active_testers_count = COALESCE(active_testers_count, 0) + 1,
      status = CASE WHEN status IN ('available', 'completed') THEN 'testing' ELSE status END,
      insufficient_balance_since = NULL,
      updated_at = now()
  WHERE id = v_card.id
  RETURNING * INTO v_card;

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
    'تم حجز ' || v_required_escrow || ' نجمة كضمان لاختبار تطبيقك لمدة ' || v_days || ' يوماً.',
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
$$;

CREATE OR REPLACE FUNCTION public.get_my_individual_testing_state()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := public.firebase_uid();
  v_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_tasks jsonb := '[]'::jsonb;
  v_my_proofs jsonb := '[]'::jsonb;
  v_incoming_proofs jsonb := '[]'::jsonb;
  v_transactions jsonb := '[]'::jsonb;
  v_transfers jsonb := '[]'::jsonb;
  v_violations jsonb := '[]'::jsonb;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('authenticated', false);
  END IF;

  INSERT INTO public.star_system_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;
  PERFORM public.ensure_user_wallet(v_uid);
  PERFORM public.settle_missed_testing_days_and_grace_atomic(v_uid);

  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  SELECT * INTO v_wallet FROM public.user_wallets WHERE user_id = v_uid;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.updated_at DESC), '[]'::jsonb)
  INTO v_tasks
  FROM (
    SELECT t.*,
           c.app_name,
           c.app_icon_url,
           c.group_url,
           c.opt_in_url AS web_opt_in_url,
           c.play_store_url AS download_url,
           c.package_name,
           c.owner_name,
           c.owner_avatar,
           c.status AS card_status
    FROM public.individual_test_tasks t
    JOIN public.cards c ON c.id = t.card_id
    WHERE t.tester_id = v_uid
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.submitted_at DESC), '[]'::jsonb)
  INTO v_my_proofs
  FROM (
    SELECT p.*,
           c.app_name,
           c.app_icon_url,
           COALESCE((
             SELECT jsonb_agg(row_to_json(a) ORDER BY a.attempt_number DESC)
             FROM public.individual_proof_attempts a
             WHERE a.proof_id = p.id
           ), '[]'::jsonb) AS attempts
    FROM public.individual_proofs p
    JOIN public.cards c ON c.id = p.card_id
    WHERE p.tester_id = v_uid
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.submitted_at DESC), '[]'::jsonb)
  INTO v_incoming_proofs
  FROM (
    SELECT p.*,
           c.app_name,
           c.app_icon_url,
           u.name AS tester_name,
           u.avatar_url AS tester_avatar,
           COALESCE((
             SELECT jsonb_agg(row_to_json(a) ORDER BY a.attempt_number DESC)
             FROM public.individual_proof_attempts a
             WHERE a.proof_id = p.id
           ), '[]'::jsonb) AS attempts
    FROM public.individual_proofs p
    JOIN public.cards c ON c.id = p.card_id
    LEFT JOIN public.users u ON u.id = p.tester_id
    WHERE p.app_owner_id = v_uid
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC), '[]'::jsonb)
  INTO v_transactions
  FROM (
    SELECT * FROM public.star_transactions
    WHERE user_id = v_uid OR counterparty_user_id = v_uid
    ORDER BY created_at DESC
    LIMIT 100
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC), '[]'::jsonb)
  INTO v_transfers
  FROM (
    SELECT t.*,
           fu.name AS from_user_name,
           tu.name AS to_user_name,
           c.app_name
    FROM public.star_transfers t
    LEFT JOIN public.users fu ON fu.id = t.from_user_id
    LEFT JOIN public.users tu ON tu.id = t.to_user_id
    LEFT JOIN public.cards c ON c.id = t.card_id
    WHERE t.from_user_id = v_uid OR t.to_user_id = v_uid
    ORDER BY t.created_at DESC
    LIMIT 100
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC), '[]'::jsonb)
  INTO v_violations
  FROM (
    SELECT v.*, c.app_name, ou.name AS beneficiary_owner_name
    FROM public.user_violations v
    LEFT JOIN public.cards c ON c.id = v.card_id
    LEFT JOIN public.users ou ON ou.id = v.beneficiary_owner_id
    WHERE v.user_id = v_uid
    ORDER BY v.created_at DESC
    LIMIT 100
  ) q;

  RETURN jsonb_build_object(
    'authenticated', true,
    'server_now', now(),
    'server_utc_date', (now() AT TIME ZONE 'UTC')::date,
    'settings', to_jsonb(v_settings),
    'wallet', to_jsonb(v_wallet),
    'tasks', v_tasks,
    'my_proofs', v_my_proofs,
    'incoming_proofs', v_incoming_proofs,
    'transactions', v_transactions,
    'transfers', v_transfers,
    'violations', v_violations
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic(p_card_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := NULLIF(trim(COALESCE(public.firebase_uid(), '')), '');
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
  v_previous_icon text := '';
  v_proof_paths text[] := ARRAY[]::text[];
  v_attempt_paths text[] := ARRAY[]::text[];
  v_actor_for_log text := COALESCE(v_uid, 'service_role');
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF NOT v_is_service AND NOT v_is_internal AND v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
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
    v_released_total := v_released_total + v_task.reserved_stars_remaining;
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
$$;

CREATE OR REPLACE FUNCTION public.admin_delete_user_atomic(p_target_user_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := NULLIF(trim(COALESCE(public.firebase_uid(), '')), '');
  v_is_service boolean := (
    current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(auth.role(), '') = 'service_role'
  );
  v_is_admin boolean := public.is_app_admin();
  v_clean_target text := trim(COALESCE(p_target_user_id, ''));
  v_target public.users%ROWTYPE;
  v_firebase_uids text[] := ARRAY[]::text[];
  v_public_asset_urls text[] := ARRAY[]::text[];
  v_proof_paths text[] := ARRAY[]::text[];
  v_attempt_paths text[] := ARRAY[]::text[];
  v_card RECORD;
  v_task RECORD;
  v_owner_wallet public.user_wallets%ROWTYPE;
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
    RETURN jsonb_build_object(
      'deleted', true,
      'already_missing', true,
      'user_id', v_clean_target,
      'email', '',
      'firebase_uids', jsonb_build_array(v_clean_target),
      'public_asset_urls', '[]'::jsonb,
      'public_asset_paths', '[]'::jsonb,
      'proof_storage_paths', '[]'::jsonb
    );
  END IF;

  IF lower(trim(COALESCE(v_target.email, ''))) = 'abd362103@gmail.com' THEN
    RAISE EXCEPTION 'Forbidden: primary platform admin account cannot be deleted';
  END IF;

  IF to_regclass('public.user_identity_mappings') IS NOT NULL THEN
    SELECT COALESCE(
      ARRAY(
        SELECT DISTINCT uid_val
        FROM (
          SELECT v_clean_target AS uid_val
          UNION ALL
          SELECT m.firebase_uid AS uid_val
          FROM public.user_identity_mappings m
          WHERE m.user_id = v_clean_target
        ) s
        WHERE uid_val IS NOT NULL AND trim(uid_val) <> ''
      ),
      ARRAY[v_clean_target]
    ) INTO v_firebase_uids;
  ELSE
    v_firebase_uids := ARRAY[v_clean_target];
  END IF;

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
    SELECT *
    FROM public.individual_test_tasks
    WHERE tester_id = v_clean_target
      AND app_owner_id <> v_clean_target
      AND reserved_stars_remaining > 0
    FOR UPDATE
  LOOP
    v_owner_wallet := public.ensure_user_wallet(v_task.app_owner_id);
    UPDATE public.user_wallets
    SET reserved_stars = GREATEST(0, reserved_stars - v_task.reserved_stars_remaining),
        available_stars = available_stars + LEAST(v_task.reserved_stars_remaining, v_owner_wallet.reserved_stars),
        updated_at = now()
    WHERE user_id = v_task.app_owner_id
    RETURNING * INTO v_owner_wallet;

    INSERT INTO public.star_transactions (
      user_id, card_id, tx_type, stars_delta, reserved_delta,
      balance_after, reserved_after, reason
    ) VALUES (
      v_task.app_owner_id, v_task.card_id, 'escrow_release',
      v_task.reserved_stars_remaining, -v_task.reserved_stars_remaining,
      v_owner_wallet.available_stars, v_owner_wallet.reserved_stars,
      'استرداد نجوم الضمان المحجوزة عند حذف حساب مختبر'
    );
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

  IF to_regclass('public.user_identity_mappings') IS NOT NULL THEN
    DELETE FROM public.user_identity_mappings
    WHERE user_id = v_clean_target OR firebase_uid = v_clean_target;
  END IF;

  DELETE FROM public.users WHERE id = v_clean_target;

  IF v_caller IS NOT NULL AND to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
    VALUES (
      v_caller,
      'admin_delete_user',
      v_clean_target,
      jsonb_build_object(
        'email', v_target.email,
        'name', v_target.name,
        'firebase_uids_count', COALESCE(array_length(v_firebase_uids, 1), 0),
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
    'firebase_uids', to_jsonb(v_firebase_uids),
    'public_asset_urls', to_jsonb(v_public_asset_urls),
    'public_asset_paths', to_jsonb(v_public_asset_urls),
    'proof_storage_paths', to_jsonb(v_proof_paths)
  );
END;
$$;

-- Guarantee SECURITY DEFINER, locked search_path, and strict EXECUTE grants
-- across all Individual Star System & Admin Dashboard RPCs.
ALTER FUNCTION public.start_individual_test_task_atomic(text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.get_my_individual_testing_state() SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.record_individual_task_step_atomic(uuid, text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.submit_individual_proof_atomic(uuid, text, text, text, text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.review_individual_proof_atomic(uuid, text, text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.settle_missed_testing_days_and_grace_atomic(text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.admin_get_star_dashboard_state() SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.admin_update_star_system_settings(integer, integer, integer, integer, integer, integer, integer, integer, integer, jsonb) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.admin_unfreeze_user_atomic(text, text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.admin_restore_card_atomic(text, text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.admin_adjust_user_stars_atomic(text, integer, text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.publish_individual_card_atomic(text, text, text, text, text, text, text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.delete_card_with_cascade_atomic(text) SECURITY DEFINER SET search_path = public, pg_temp;
ALTER FUNCTION public.admin_delete_user_atomic(text) SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.firebase_uid() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.firebase_uid() TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.is_app_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_app_admin() TO anon, authenticated;

REVOKE ALL ON FUNCTION public.is_user_active_account() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_user_active_account() TO anon, authenticated;

REVOKE ALL ON FUNCTION public.has_staff_permission(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.has_staff_permission(text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.is_user_unfrozen_and_active(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_user_unfrozen_and_active(text) TO authenticated;

REVOKE ALL ON FUNCTION public.ensure_user_wallet(text) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.start_individual_test_task_atomic(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_individual_test_task_atomic(text) TO authenticated;

REVOKE ALL ON FUNCTION public.get_my_individual_testing_state() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_individual_testing_state() TO authenticated;

REVOKE ALL ON FUNCTION public.record_individual_task_step_atomic(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_individual_task_step_atomic(uuid, text) TO authenticated;

REVOKE ALL ON FUNCTION public.submit_individual_proof_atomic(uuid, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_individual_proof_atomic(uuid, text, text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.review_individual_proof_atomic(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.review_individual_proof_atomic(uuid, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.settle_missed_testing_days_and_grace_atomic(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_missed_testing_days_and_grace_atomic(text) TO authenticated;

REVOKE ALL ON FUNCTION public.admin_get_star_dashboard_state() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_get_star_dashboard_state() TO authenticated;

REVOKE ALL ON FUNCTION public.admin_update_star_system_settings(integer, integer, integer, integer, integer, integer, integer, integer, integer, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_star_system_settings(integer, integer, integer, integer, integer, integer, integer, integer, integer, jsonb) TO authenticated;

REVOKE ALL ON FUNCTION public.admin_unfreeze_user_atomic(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_unfreeze_user_atomic(text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.admin_restore_card_atomic(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_restore_card_atomic(text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.admin_adjust_user_stars_atomic(text, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_adjust_user_stars_atomic(text, integer, text) TO authenticated;

REVOKE ALL ON FUNCTION public.publish_individual_card_atomic(text, text, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.publish_individual_card_atomic(text, text, text, text, text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.delete_card_with_cascade_atomic(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_card_with_cascade_atomic(text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.admin_delete_user_atomic(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_delete_user_atomic(text) TO authenticated, service_role;

-- ============================================================================
-- SECTION 4: Pure Individual Star RLS Policies & Storage Policies
-- ============================================================================

-- public.cards (Pure Individual Star Policies)
ALTER TABLE public.cards ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS cards_select_public_or_owner ON public.cards;
CREATE POLICY cards_select_public_or_owner ON public.cards
  FOR SELECT
  TO anon, authenticated
  USING (
    public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
    OR owner_id = public.firebase_uid()
    OR (
      COALESCE(status, 'available') <> 'deleted_violations'
      AND COALESCE(is_suspended, false) = false
    )
  );

DROP POLICY IF EXISTS cards_insert_owner ON public.cards;
CREATE POLICY cards_insert_owner ON public.cards
  FOR INSERT
  TO authenticated
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

DROP POLICY IF EXISTS cards_update_owner_or_admin ON public.cards;
CREATE POLICY cards_update_owner_or_admin ON public.cards
  FOR UPDATE
  TO authenticated
  USING (
    owner_id = public.firebase_uid()
    OR public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
  )
  WITH CHECK (
    owner_id = public.firebase_uid()
    OR public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
  );

DROP POLICY IF EXISTS cards_delete_owner_or_admin ON public.cards;
CREATE POLICY cards_delete_owner_or_admin ON public.cards
  FOR DELETE
  TO authenticated
  USING (
    owner_id = public.firebase_uid()
    OR public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
  );

REVOKE ALL ON TABLE public.cards FROM PUBLIC;
GRANT SELECT ON TABLE public.cards TO anon, authenticated;
GRANT INSERT, UPDATE, DELETE ON TABLE public.cards TO authenticated;

-- public.user_wallets
ALTER TABLE public.user_wallets ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS user_wallets_select_own_or_admin ON public.user_wallets;
CREATE POLICY user_wallets_select_own_or_admin ON public.user_wallets
  FOR SELECT
  TO authenticated
  USING (
    user_id = public.firebase_uid()
    OR public.is_app_admin()
  );
REVOKE ALL ON TABLE public.user_wallets FROM PUBLIC;
GRANT SELECT ON TABLE public.user_wallets TO authenticated;

-- public.individual_test_tasks
ALTER TABLE public.individual_test_tasks ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS ind_tasks_select_participant_or_admin ON public.individual_test_tasks;
CREATE POLICY ind_tasks_select_participant_or_admin ON public.individual_test_tasks
  FOR SELECT
  TO authenticated
  USING (
    tester_id = public.firebase_uid()
    OR app_owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );
REVOKE ALL ON TABLE public.individual_test_tasks FROM PUBLIC;
GRANT SELECT ON TABLE public.individual_test_tasks TO authenticated;

-- public.individual_proofs
ALTER TABLE public.individual_proofs ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS ind_proofs_select_participant_or_admin ON public.individual_proofs;
CREATE POLICY ind_proofs_select_participant_or_admin ON public.individual_proofs
  FOR SELECT
  TO authenticated
  USING (
    tester_id = public.firebase_uid()
    OR app_owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );
REVOKE ALL ON TABLE public.individual_proofs FROM PUBLIC;
GRANT SELECT ON TABLE public.individual_proofs TO authenticated;

-- public.star_transactions
ALTER TABLE public.star_transactions ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS star_transactions_select_own_or_admin ON public.star_transactions;
CREATE POLICY star_transactions_select_own_or_admin ON public.star_transactions
  FOR SELECT
  TO authenticated
  USING (
    user_id = public.firebase_uid()
    OR counterparty_user_id = public.firebase_uid()
    OR public.is_app_admin()
  );
REVOKE ALL ON TABLE public.star_transactions FROM PUBLIC;
GRANT SELECT ON TABLE public.star_transactions TO authenticated;

-- public.star_transfers
ALTER TABLE public.star_transfers ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS star_transfers_select_participant_or_admin ON public.star_transfers;
CREATE POLICY star_transfers_select_participant_or_admin ON public.star_transfers
  FOR SELECT
  TO authenticated
  USING (
    from_user_id = public.firebase_uid()
    OR to_user_id = public.firebase_uid()
    OR public.is_app_admin()
  );
REVOKE ALL ON TABLE public.star_transfers FROM PUBLIC;
GRANT SELECT ON TABLE public.star_transfers TO authenticated;

-- public.user_violations
ALTER TABLE public.user_violations ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS user_violations_select_participant_or_admin ON public.user_violations;
CREATE POLICY user_violations_select_participant_or_admin ON public.user_violations
  FOR SELECT
  TO authenticated
  USING (
    user_id = public.firebase_uid()
    OR beneficiary_owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );
REVOKE ALL ON TABLE public.user_violations FROM PUBLIC;
GRANT SELECT ON TABLE public.user_violations TO authenticated;

-- Storage Buckets & Pure Individual Star Storage Policies
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES
  ('public-assets', 'public-assets', true, 5242880, ARRAY['image/png', 'image/jpeg', 'image/webp']),
  ('proofs', 'proofs', false, 5242880, ARRAY['image/png', 'image/jpeg', 'image/webp'])
ON CONFLICT (id) DO UPDATE SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "testhub_storage_public_read" ON storage.objects;
DROP POLICY IF EXISTS testhub_storage_public_read ON storage.objects;
CREATE POLICY testhub_storage_public_read ON storage.objects
  FOR SELECT
  TO anon, authenticated
  USING (bucket_id = 'public-assets');

DROP POLICY IF EXISTS "testhub_storage_auth_upload" ON storage.objects;
DROP POLICY IF EXISTS testhub_storage_auth_upload ON storage.objects;
CREATE POLICY testhub_storage_auth_upload ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'public-assets'
    AND public.firebase_uid() IS NOT NULL
    AND (
      (storage.foldername(name))[1] = public.firebase_uid()
      OR (
        (storage.foldername(name))[1] = 'frame-templates'
        AND (storage.foldername(name))[2] = public.firebase_uid()
        AND (public.is_app_admin() OR public.has_staff_permission('manage_ui'))
      )
    )
  );

DROP POLICY IF EXISTS "testhub_storage_owner_update" ON storage.objects;
DROP POLICY IF EXISTS testhub_storage_owner_update ON storage.objects;
CREATE POLICY testhub_storage_owner_update ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'public-assets'
    AND (
      public.is_app_admin()
      OR (storage.foldername(name))[1] = public.firebase_uid()
      OR (
        (storage.foldername(name))[1] = 'frame-templates'
        AND (storage.foldername(name))[2] = public.firebase_uid()
        AND (public.is_app_admin() OR public.has_staff_permission('manage_ui'))
      )
    )
  );

DROP POLICY IF EXISTS "testhub_storage_owner_delete" ON storage.objects;
DROP POLICY IF EXISTS testhub_storage_owner_delete ON storage.objects;
CREATE POLICY testhub_storage_owner_delete ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'public-assets'
    AND (
      public.is_app_admin()
      OR public.has_staff_permission('manage_cards')
      OR (storage.foldername(name))[1] = public.firebase_uid()
      OR (
        (storage.foldername(name))[1] = 'frame-templates'
        AND (storage.foldername(name))[2] = public.firebase_uid()
        AND public.has_staff_permission('manage_ui')
      )
    )
  );

DROP POLICY IF EXISTS testhub_storage_admin_select_all ON storage.objects;
CREATE POLICY testhub_storage_admin_select_all ON storage.objects
  FOR SELECT
  TO authenticated
  USING (
    bucket_id IN ('public-assets', 'proofs')
    AND public.is_app_admin()
  );

DROP POLICY IF EXISTS testhub_storage_admin_delete_all ON storage.objects;
CREATE POLICY testhub_storage_admin_delete_all ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id IN ('public-assets', 'proofs')
    AND public.is_app_admin()
  );

DROP POLICY IF EXISTS testhub_proofs_private_select ON storage.objects;
CREATE POLICY testhub_proofs_private_select ON storage.objects
  FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'proofs'
    AND (
      public.is_app_admin()
      OR (storage.foldername(name))[1] = public.firebase_uid()
      OR EXISTS (
        SELECT 1
        FROM public.individual_proofs ip
        WHERE ip.storage_path = name
          AND (ip.tester_id = public.firebase_uid() OR ip.app_owner_id = public.firebase_uid())
      )
    )
  );

DROP POLICY IF EXISTS testhub_proofs_private_insert ON storage.objects;
CREATE POLICY testhub_proofs_private_insert ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'proofs'
    AND public.firebase_uid() IS NOT NULL
    AND public.is_user_unfrozen_and_active(public.firebase_uid())
    AND (storage.foldername(name))[1] = public.firebase_uid()
  );

DROP POLICY IF EXISTS testhub_proofs_private_delete ON storage.objects;
CREATE POLICY testhub_proofs_private_delete ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'proofs'
    AND (
      public.is_app_admin()
      OR public.has_staff_permission('manage_cards')
      OR (storage.foldername(name))[1] = public.firebase_uid()
    )
  );

-- ============================================================================
-- SECTION 5: PostgREST Schema Cache Reload
-- ============================================================================

NOTIFY pgrst, 'reload schema';
