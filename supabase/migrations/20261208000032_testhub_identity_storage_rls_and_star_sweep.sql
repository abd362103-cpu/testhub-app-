-- ============================================================================
-- TestHub Migration 032: Standalone Identity, Storage, RLS & Pure Star Sweep
-- ============================================================================
-- Guarantees:
--   1. 100% standalone & idempotent (safe whether migration 031 already ran or not).
--   2. Purges any residual legacy 15-member group/exchange triggers, policies,
--      functions, tables, UI settings, and `cards.is_group_only` in safe
--      dependency order without reckless CASCADE.
--   3. Preserves Google Play Testing Group URL (`group_url`) & sequential
--      `google_group` step strictly inside Individual Star Testing tasks.
--   4. Reaffirms core SECURITY DEFINER identity & RBAC helpers WITHOUT dropping
--      RLS-referenced functions (`firebase_uid`, `is_app_admin`,
--      `is_user_active_account`, `has_staff_permission`, `is_user_unfrozen_and_active`).
--   5. Hardens Individual Star & Cascade Delete RPCs (`publish_individual_card_atomic`,
--      `start_individual_test_task_atomic`, `record_individual_task_step_atomic`,
--      `submit_individual_proof_atomic`, `review_individual_proof_atomic`,
--      `delete_card_with_cascade_atomic`, `admin_delete_user_atomic`) with:
--        - Advisory locking against double-spend / double-submit races
--        - Owner-paused card guard + atomic recovery when insufficient_balance
--          owner tops up stars
--        - Explicit self-review block even for privileged callers
--        - Hydrated card & testing links on task start
--        - Exact remaining active tester calculation on task completion
--        - Zero legacy group table references anywhere
--   6. Audits and enforces RLS + table privileges across all 11 core/star/audit
--      tables + Storage buckets (`public-assets`, private `proofs`), including
--      privilege-escalation guards and tight `testhub_proofs_private_delete`
--      preventing deletion of pending/accepted proof evidence by non-admins.
--   7. Reloads PostgREST schema cache (`NOTIFY pgrst, 'reload schema';`).
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ============================================================================
-- SECTION 1: Safe Standalone Legacy Group & Exchange Sweep (No Reckless CASCADE)
-- ============================================================================

DROP TRIGGER IF EXISTS trg_cards_enforce_fixed_15 ON public.cards;
DROP TRIGGER IF EXISTS trg_cards_guard_group_lifecycle ON public.cards;
ALTER TABLE public.cards DROP CONSTRAINT IF EXISTS chk_cards_required_testers_range;

-- Remove old cards RLS policies before dropping `is_group_only`
DROP POLICY IF EXISTS cards_select_public_or_owner ON public.cards;
DROP POLICY IF EXISTS cards_insert_owner ON public.cards;
DROP POLICY IF EXISTS cards_update_owner_or_admin ON public.cards;
DROP POLICY IF EXISTS cards_delete_owner_or_admin ON public.cards;

DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'cards'
      AND column_name = 'is_group_only'
  ) THEN
    ALTER TABLE public.cards DROP COLUMN is_group_only;
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'cards'
      AND column_name = 'required_testers_count'
      AND is_nullable = 'NO'
  ) THEN
    ALTER TABLE public.cards ALTER COLUMN required_testers_count DROP NOT NULL;
  END IF;
END $$;

-- Drop legacy group/chat storage policies if any remain
DROP POLICY IF EXISTS "testhub_chat_uploads_select_authorized" ON storage.objects;
DROP POLICY IF EXISTS testhub_chat_uploads_select_authorized ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_select_authorized" ON storage.objects;
DROP POLICY IF EXISTS testhub_group_proofs_select_authorized ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_insert_member" ON storage.objects;
DROP POLICY IF EXISTS testhub_group_proofs_insert_member ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_admin_update" ON storage.objects;
DROP POLICY IF EXISTS testhub_group_proofs_admin_update ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_admin_delete" ON storage.objects;
DROP POLICY IF EXISTS testhub_group_proofs_admin_delete ON storage.objects;

-- Drop legacy tables in strict leaf-to-root order (without CASCADE)
DROP TABLE IF EXISTS public.group_private_messages;
DROP TABLE IF EXISTS public.group_daily_proof_attempts;
DROP TABLE IF EXISTS public.group_daily_proofs;
DROP TABLE IF EXISTS public.group_app_tasks;
DROP TABLE IF EXISTS public.group_apps;
DROP TABLE IF EXISTS public.group_members;
DROP TABLE IF EXISTS public.app_fingerprints;
DROP TABLE IF EXISTS public.test_groups;
DROP TABLE IF EXISTS public.daily_proofs;
DROP TABLE IF EXISTS public.shared_sessions;
DROP TABLE IF EXISTS public.exchange_requests;

-- Clean up legacy group/exchange helper & RPC functions (safe without CASCADE now that tables & triggers are gone)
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
    EXECUTE format('DROP FUNCTION IF EXISTS %s', v_sig);
  END LOOP;
END $$;

DO $$
BEGIN
  IF to_regclass('public.app_ui_settings') IS NOT NULL THEN
    DELETE FROM public.app_ui_settings
    WHERE id IN ('group_card_frame', 'group_name_badge');
  END IF;
END $$;

-- Ensure valid cards status constraint
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_cards_individual_status'
      AND conrelid = 'public.cards'::regclass
  ) THEN
    ALTER TABLE public.cards
      ADD CONSTRAINT chk_cards_individual_status
      CHECK (status IN ('available', 'testing', 'completed', 'insufficient_balance', 'suspended', 'deleted_violations')) NOT VALID;
  END IF;
END $$;

-- ============================================================================
-- SECTION 2: Core Schema Grants & SECURITY DEFINER Identity / Access Helpers
-- ============================================================================

GRANT USAGE ON SCHEMA public TO anon, authenticated;

-- Reaffirm RLS-referenced helpers via CREATE OR REPLACE ONLY (never DROP FUNCTION)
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

-- Guarantee sole platform admin row remains protected and privileged
UPDATE public.users
SET is_admin = true,
    is_banned = false,
    is_restricted = false,
    staff_role = 'user',
    updated_at = now()
WHERE lower(trim(email)) = 'abd362103@gmail.com'
  AND (
    COALESCE(is_admin, false) = false
    OR COALESCE(is_banned, false) = true
    OR COALESCE(is_restricted, false) = true
  );

-- ============================================================================
-- SECTION 3: Hardened Pure-Star & Atomic Cascade RPCs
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
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_uid text := public.firebase_uid();
  v_jwt_email text := lower(trim(COALESCE(v_jwt ->> 'email', '')));
  v_jwt_verified boolean := (lower(trim(COALESCE(v_jwt ->> 'email_verified', ''))) = 'true');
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
    RAISE EXCEPTION 'Firebase authentication required';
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

  v_tester_wallet := public.ensure_user_wallet(v_tester_id);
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

CREATE OR REPLACE FUNCTION public.record_individual_task_step_atomic(
  p_task_id uuid,
  p_step text
)
RETURNS public.individual_test_tasks
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := public.firebase_uid();
  v_task public.individual_test_tasks%ROWTYPE;
  v_card public.cards%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  SELECT * INTO v_task
  FROM public.individual_test_tasks
  WHERE id = p_task_id AND tester_id = v_uid
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Task not found for current tester';
  END IF;

  IF NOT public.is_user_unfrozen_and_active(v_uid) THEN
    RAISE EXCEPTION 'Account frozen or restricted';
  END IF;

  SELECT * INTO v_card FROM public.cards WHERE id = v_task.card_id;
  IF NOT FOUND OR v_card.status = 'deleted_violations' OR COALESCE(v_card.is_suspended, false) OR v_card.status = 'suspended' THEN
    RAISE EXCEPTION 'Application card is currently unavailable or suspended';
  END IF;

  IF v_task.status IN ('cancelled', 'deleted_card', 'completed', 'paused_insufficient_balance') THEN
    RAISE EXCEPTION 'Task is closed or paused and cannot be modified';
  END IF;

  IF p_step = 'google_group' THEN
    UPDATE public.individual_test_tasks
    SET google_group_joined = true,
        google_group_joined_at = COALESCE(google_group_joined_at, now()),
        updated_at = now()
    WHERE id = p_task_id
    RETURNING * INTO v_task;
  ELSIF p_step = 'web_opt_in' THEN
    IF NOT v_task.google_group_joined THEN
      RAISE EXCEPTION 'Sequential guard: يجب الانضمام إلى Google Group أولاً';
    END IF;
    UPDATE public.individual_test_tasks
    SET web_opt_in_completed = true,
        web_opt_in_completed_at = COALESCE(web_opt_in_completed_at, now()),
        updated_at = now()
    WHERE id = p_task_id
    RETURNING * INTO v_task;
  ELSIF p_step = 'play_store_click' THEN
    IF NOT v_task.google_group_joined OR NOT v_task.web_opt_in_completed THEN
      RAISE EXCEPTION 'Sequential guard: يجب إكمال الانضمام للمجموعة والتسجيل كمختبر على الويب قبل فتح رابط المتجر';
    END IF;
    UPDATE public.individual_test_tasks
    SET download_link_clicked = true,
        download_link_clicked_at = COALESCE(download_link_clicked_at, now()),
        status = CASE WHEN status = 'pending_steps' THEN 'awaiting_download_proof' ELSE status END,
        updated_at = now()
    WHERE id = p_task_id
    RETURNING * INTO v_task;
  ELSE
    RAISE EXCEPTION 'Unknown step type: %', p_step;
  END IF;

  RETURN v_task;
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_individual_proof_atomic(
  p_task_id uuid,
  p_proof_kind text,
  p_storage_path text,
  p_file_hash text,
  p_note text DEFAULT NULL
)
RETURNS public.individual_proofs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := public.firebase_uid();
  v_now timestamptz := now();
  v_utc_date date := (v_now AT TIME ZONE 'UTC')::date;
  v_task public.individual_test_tasks%ROWTYPE;
  v_card public.cards%ROWTYPE;
  v_existing public.individual_proofs%ROWTYPE;
  v_proof public.individual_proofs%ROWTYPE;
  v_clean_path text := regexp_replace(trim(COALESCE(p_storage_path, '')), '^proofs/', '');
  v_hash text := lower(trim(COALESCE(p_file_hash, '')));
  v_storage_ok boolean := false;
  v_dup_hash boolean := false;
  v_day_num integer;
  v_next_attempt integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  IF NOT public.is_user_unfrozen_and_active(v_uid) THEN
    RAISE EXCEPTION 'Account frozen or restricted: حسابك مجمد أو مقيد ولا يمكنك رفع إثباتات';
  END IF;

  IF p_proof_kind NOT IN ('download', 'daily') THEN
    RAISE EXCEPTION 'Invalid proof_kind';
  END IF;

  IF v_hash !~ '^[a-f0-9]{64}$' THEN
    RAISE EXCEPTION 'Invalid SHA-256 file hash';
  END IF;

  IF v_clean_path = ''
     OR v_clean_path ~* '^(data:|blob:|https?://)'
     OR v_clean_path ~ '\.\.'
     OR array_length(string_to_array(v_clean_path, '/'), 1) < 3
     OR split_part(v_clean_path, '/', 1) <> v_uid
     OR split_part(v_clean_path, '/', 2) <> p_task_id::text THEN
    RAISE EXCEPTION 'Invalid storage_path: must reside in private proofs bucket under <uid>/<task_id>/';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('submit_proof_' || p_task_id::text || '_' || p_proof_kind));

  SELECT EXISTS (
    SELECT 1 FROM storage.objects o
    WHERE o.bucket_id = 'proofs'
      AND o.name = v_clean_path
  ) INTO v_storage_ok;

  IF NOT v_storage_ok THEN
    RAISE EXCEPTION 'Storage file missing: ملف الإثبات غير موجود في حاوية proofs الخاصة';
  END IF;

  SELECT * INTO v_task
  FROM public.individual_test_tasks
  WHERE id = p_task_id AND tester_id = v_uid
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Task not found';
  END IF;

  SELECT * INTO v_card FROM public.cards WHERE id = v_task.card_id;
  IF NOT FOUND OR v_card.status = 'deleted_violations' OR COALESCE(v_card.is_suspended, false) OR v_card.status = 'suspended' THEN
    RAISE EXCEPTION 'Application card is currently unavailable or suspended';
  END IF;

  IF v_task.status IN ('cancelled', 'deleted_card', 'completed', 'paused_insufficient_balance') THEN
    RAISE EXCEPTION 'Task status (%) does not accept new proofs', v_task.status;
  END IF;

  IF NOT (v_task.google_group_joined AND v_task.web_opt_in_completed AND v_task.download_link_clicked) THEN
    RAISE EXCEPTION 'Sequential guard: يجب إكمال خطوات Google Group و Opt-in وفتح رابط Google Play أولاً';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.individual_proofs
    WHERE task_id = p_task_id
      AND file_hash = v_hash
      AND status <> 'rejected'
  ) INTO v_dup_hash;

  IF v_dup_hash THEN
    RAISE EXCEPTION 'Duplicate screenshot rejected: لا يمكن إعادة استخدام نفس صورة الإثبات أكثر من مرة في نفس المهمة';
  END IF;

  IF p_proof_kind = 'download' THEN
    IF v_task.download_proof_status = 'accepted' THEN
      RAISE EXCEPTION 'Download proof already accepted';
    END IF;

    SELECT * INTO v_existing
    FROM public.individual_proofs
    WHERE task_id = p_task_id AND proof_kind = 'download'
    FOR UPDATE;

    IF FOUND THEN
      IF v_existing.status <> 'rejected' THEN
        RAISE EXCEPTION 'Download proof is currently pending review';
      END IF;
      v_next_attempt := v_existing.attempt_number + 1;
      UPDATE public.individual_proofs
      SET storage_path = v_clean_path,
          file_hash = v_hash,
          tester_note = NULLIF(trim(COALESCE(p_note, '')), ''),
          status = 'pending',
          attempt_number = v_next_attempt,
          rejection_reason = NULL,
          submitted_at = v_now,
          reviewed_at = NULL,
          reviewed_by = NULL,
          updated_at = v_now
      WHERE id = v_existing.id
      RETURNING * INTO v_proof;
    ELSE
      v_next_attempt := 1;
      INSERT INTO public.individual_proofs (
        task_id, card_id, app_owner_id, tester_id, proof_kind, proof_utc_date,
        day_number, storage_path, file_hash, tester_note, status, attempt_number, submitted_at
      ) VALUES (
        p_task_id, v_task.card_id, v_task.app_owner_id, v_uid, 'download', v_utc_date,
        0, v_clean_path, v_hash, NULLIF(trim(COALESCE(p_note, '')), ''), 'pending', 1, v_now
      )
      RETURNING * INTO v_proof;
    END IF;

    UPDATE public.individual_test_tasks
    SET download_proof_status = 'pending',
        status = 'awaiting_download_proof',
        updated_at = v_now
    WHERE id = p_task_id;
  ELSE
    IF v_task.download_proof_status <> 'accepted' OR v_task.testing_started_at IS NULL THEN
      RAISE EXCEPTION 'Download proof required: يجب قبول إثبات التحميل الأول أولاً قبل رفع الإثبات اليومي';
    END IF;

    IF v_task.days_completed >= v_task.target_days THEN
      RAISE EXCEPTION 'All testing days already completed';
    END IF;

    v_day_num := LEAST(
      v_task.target_days,
      GREATEST(1, (v_utc_date - (v_task.testing_started_at AT TIME ZONE 'UTC')::date) + 1)
    );

    SELECT * INTO v_existing
    FROM public.individual_proofs
    WHERE task_id = p_task_id
      AND proof_kind = 'daily'
      AND proof_utc_date = v_utc_date
    FOR UPDATE;

    IF FOUND THEN
      IF v_existing.status <> 'rejected' THEN
        RAISE EXCEPTION 'Daily proof already submitted for today (UTC)';
      END IF;
      v_next_attempt := v_existing.attempt_number + 1;
      UPDATE public.individual_proofs
      SET storage_path = v_clean_path,
          file_hash = v_hash,
          tester_note = NULLIF(trim(COALESCE(p_note, '')), ''),
          status = 'pending',
          attempt_number = v_next_attempt,
          rejection_reason = NULL,
          submitted_at = v_now,
          reviewed_at = NULL,
          reviewed_by = NULL,
          updated_at = v_now
      WHERE id = v_existing.id
      RETURNING * INTO v_proof;
    ELSE
      v_next_attempt := 1;
      INSERT INTO public.individual_proofs (
        task_id, card_id, app_owner_id, tester_id, proof_kind, proof_utc_date,
        day_number, storage_path, file_hash, tester_note, status, attempt_number, submitted_at
      ) VALUES (
        p_task_id, v_task.card_id, v_task.app_owner_id, v_uid, 'daily', v_utc_date,
        v_day_num, v_clean_path, v_hash, NULLIF(trim(COALESCE(p_note, '')), ''), 'pending', 1, v_now
      )
      RETURNING * INTO v_proof;
    END IF;
  END IF;

  INSERT INTO public.individual_proof_attempts (
    proof_id, task_id, attempt_number, proof_kind, storage_path, file_hash, tester_note, status, submitted_at
  ) VALUES (
    v_proof.id, p_task_id, v_proof.attempt_number, p_proof_kind, v_clean_path, v_hash, v_proof.tester_note, 'pending', v_now
  );

  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_proof_sub_' || v_proof.id::text || '_a' || v_proof.attempt_number,
    v_task.app_owner_id,
    CASE WHEN p_proof_kind = 'download' THEN 'إثبات تحميل جديد بانتظار المراجعة' ELSE 'إثبات يومي جديد بانتظار المراجعة' END,
    'قام أحد المختبرين برفع ' || CASE WHEN p_proof_kind = 'download' THEN 'إثبات التحميل الأول' ELSE 'إثبات اليوم ' || COALESCE(v_proof.day_number, 1) END || ' لتطبيقك.',
    'info',
    false,
    v_now
  ) ON CONFLICT (id) DO NOTHING;

  RETURN v_proof;
END;
$$;

CREATE OR REPLACE FUNCTION public.review_individual_proof_atomic(
  p_proof_id uuid,
  p_decision text,
  p_rejection_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_reviewer text := public.firebase_uid();
  v_is_admin boolean := public.is_app_admin();
  v_now timestamptz := now();
  v_proof public.individual_proofs%ROWTYPE;
  v_task public.individual_test_tasks%ROWTYPE;
  v_card public.cards%ROWTYPE;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_tester_wallet public.user_wallets%ROWTYPE;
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
    RAISE EXCEPTION 'Firebase authentication required';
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

  v_owner_wallet := public.ensure_user_wallet(v_proof.app_owner_id);
  v_tester_wallet := public.ensure_user_wallet(v_proof.tester_id);

  IF v_proof.proof_kind = 'download' THEN
    v_reward := CASE WHEN v_task.download_proof_rewarded THEN 0 ELSE v_task.download_reward_stars END;
  ELSE
    v_reward := v_task.daily_reward_stars;
  END IF;

  v_actual_escrow_release := LEAST(v_reward, v_task.reserved_stars_remaining, v_owner_wallet.reserved_stars);

  IF v_actual_escrow_release > 0 THEN
    UPDATE public.user_wallets
    SET reserved_stars = reserved_stars - v_actual_escrow_release,
        total_spent_stars = total_spent_stars + v_actual_escrow_release,
        updated_at = v_now
    WHERE user_id = v_proof.app_owner_id
    RETURNING * INTO v_owner_wallet;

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
      -v_actual_escrow_release,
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
        reserved_stars_remaining = GREATEST(0, reserved_stars_remaining - v_actual_escrow_release),
        total_reward_paid = total_reward_paid + v_actual_escrow_release,
        updated_at = v_now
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
        reserved_stars_remaining = GREATEST(0, reserved_stars_remaining - v_actual_escrow_release),
        total_reward_paid = total_reward_paid + v_actual_escrow_release,
        updated_at = v_now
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

-- Hardened search_path & strict EXECUTE grants on all Individual Star & Admin RPCs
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
-- SECTION 4: Column Protection Triggers + Comprehensive RLS & Storage Audit
-- ============================================================================

-- Guard sensitive privilege/moderation fields on public.users
CREATE OR REPLACE FUNCTION public.trg_users_prevent_privilege_escalation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_is_service boolean := (
    current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(auth.role(), '') = 'service_role'
  );
  v_is_internal boolean := (COALESCE(current_setting('testhub.internal_call', true), '') = 'on');
  v_is_admin boolean := public.is_app_admin();
BEGIN
  IF v_is_service OR v_is_internal OR v_is_admin THEN
    RETURN NEW;
  END IF;

  IF NEW.is_admin IS DISTINCT FROM OLD.is_admin
     OR NEW.staff_role IS DISTINCT FROM OLD.staff_role
     OR NEW.staff_permissions IS DISTINCT FROM OLD.staff_permissions
     OR NEW.is_verified_badge IS DISTINCT FROM OLD.is_verified_badge
     OR NEW.user_badges IS DISTINCT FROM OLD.user_badges
     OR NEW.trust_score IS DISTINCT FROM OLD.trust_score
     OR NEW.negative_notes_count IS DISTINCT FROM OLD.negative_notes_count THEN
    RAISE EXCEPTION 'Forbidden: privilege and badge fields cannot be modified directly';
  END IF;

  IF (NEW.is_banned IS DISTINCT FROM OLD.is_banned OR NEW.is_restricted IS DISTINCT FROM OLD.is_restricted)
     AND NOT (public.has_staff_permission('moderate_users') AND NEW.id <> public.firebase_uid() AND COALESCE(OLD.is_admin, false) = false) THEN
    RAISE EXCEPTION 'Forbidden: account moderation flags cannot be modified directly';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_users_prevent_privilege_escalation ON public.users;
CREATE TRIGGER trg_users_prevent_privilege_escalation
  BEFORE UPDATE ON public.users
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_users_prevent_privilege_escalation();

-- Guard escrow/counter/moderation fields on public.cards from direct owner tampering
CREATE OR REPLACE FUNCTION public.trg_cards_protect_star_fields()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_is_service boolean := (
    current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(auth.role(), '') = 'service_role'
  );
  v_is_internal boolean := (COALESCE(current_setting('testhub.internal_call', true), '') = 'on');
  v_can_admin boolean := public.is_app_admin() OR public.has_staff_permission('manage_cards');
BEGIN
  IF v_is_service OR v_is_internal OR v_can_admin THEN
    RETURN NEW;
  END IF;

  IF NEW.owner_id IS DISTINCT FROM OLD.owner_id
     OR NEW.reward_stars_snapshot IS DISTINCT FROM OLD.reward_stars_snapshot
     OR NEW.download_reward_snapshot IS DISTINCT FROM OLD.download_reward_snapshot
     OR NEW.daily_reward_snapshot IS DISTINCT FROM OLD.daily_reward_snapshot
     OR NEW.max_daily_days IS DISTINCT FROM OLD.max_daily_days
     OR NEW.joined_testers_count IS DISTINCT FROM OLD.joined_testers_count
     OR NEW.active_testers_count IS DISTINCT FROM OLD.active_testers_count
     OR NEW.completed_testers_count IS DISTINCT FROM OLD.completed_testers_count
     OR NEW.testing_days_count IS DISTINCT FROM OLD.testing_days_count
     OR NEW.insufficient_balance_since IS DISTINCT FROM OLD.insufficient_balance_since
     OR NEW.deleted_reason IS DISTINCT FROM OLD.deleted_reason
     OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at
     OR NEW.deleted_by IS DISTINCT FROM OLD.deleted_by
     OR NEW.is_pinned IS DISTINCT FROM OLD.is_pinned
     OR NEW.is_suspended IS DISTINCT FROM OLD.is_suspended
     OR NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION 'Forbidden: star economy counters, snapshots, and moderation states cannot be altered directly';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_cards_protect_star_fields ON public.cards;
CREATE TRIGGER trg_cards_protect_star_fields
  BEFORE UPDATE ON public.cards
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_cards_protect_star_fields();

-- 1) public.users
ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS users_select_authenticated ON public.users;
CREATE POLICY users_select_authenticated ON public.users
  FOR SELECT TO authenticated
  USING (public.firebase_uid() IS NOT NULL);

DROP POLICY IF EXISTS users_insert_self ON public.users;
CREATE POLICY users_insert_self ON public.users
  FOR INSERT TO authenticated
  WITH CHECK (
    id = public.firebase_uid()
    AND (
      public.is_app_admin()
      OR (
        COALESCE(is_admin, false) = false
        AND COALESCE(is_banned, false) = false
        AND COALESCE(is_restricted, false) = false
        AND COALESCE(is_verified_badge, false) = false
        AND COALESCE(user_badges, '[]'::jsonb) = '[]'::jsonb
        AND COALESCE(staff_role, 'user') = 'user'
        AND COALESCE(staff_permissions, '{}'::jsonb) = '{}'::jsonb
      )
    )
  );

DROP POLICY IF EXISTS users_update_self_or_admin ON public.users;
CREATE POLICY users_update_self_or_admin ON public.users
  FOR UPDATE TO authenticated
  USING (
    id = public.firebase_uid()
    OR public.is_app_admin()
    OR (
      public.has_staff_permission('moderate_users')
      AND id <> public.firebase_uid()
      AND COALESCE(is_admin, false) = false
    )
  )
  WITH CHECK (
    public.is_app_admin()
    OR (
      id = public.firebase_uid()
      AND is_admin IS NOT DISTINCT FROM (SELECT u.is_admin FROM public.users u WHERE u.id = users.id)
      AND is_banned IS NOT DISTINCT FROM (SELECT u.is_banned FROM public.users u WHERE u.id = users.id)
      AND is_restricted IS NOT DISTINCT FROM (SELECT u.is_restricted FROM public.users u WHERE u.id = users.id)
      AND is_verified_badge IS NOT DISTINCT FROM (SELECT u.is_verified_badge FROM public.users u WHERE u.id = users.id)
      AND user_badges IS NOT DISTINCT FROM (SELECT u.user_badges FROM public.users u WHERE u.id = users.id)
      AND staff_role IS NOT DISTINCT FROM (SELECT u.staff_role FROM public.users u WHERE u.id = users.id)
      AND staff_permissions IS NOT DISTINCT FROM (SELECT u.staff_permissions FROM public.users u WHERE u.id = users.id)
      AND trust_score IS NOT DISTINCT FROM (SELECT u.trust_score FROM public.users u WHERE u.id = users.id)
      AND negative_notes_count IS NOT DISTINCT FROM (SELECT u.negative_notes_count FROM public.users u WHERE u.id = users.id)
    )
    OR (
      public.has_staff_permission('moderate_users')
      AND id <> public.firebase_uid()
      AND COALESCE((SELECT u.is_admin FROM public.users u WHERE u.id = users.id), false) = false
      AND is_admin IS NOT DISTINCT FROM (SELECT u.is_admin FROM public.users u WHERE u.id = users.id)
      AND is_verified_badge IS NOT DISTINCT FROM (SELECT u.is_verified_badge FROM public.users u WHERE u.id = users.id)
      AND user_badges IS NOT DISTINCT FROM (SELECT u.user_badges FROM public.users u WHERE u.id = users.id)
      AND staff_role IS NOT DISTINCT FROM (SELECT u.staff_role FROM public.users u WHERE u.id = users.id)
      AND staff_permissions IS NOT DISTINCT FROM (SELECT u.staff_permissions FROM public.users u WHERE u.id = users.id)
      AND trust_score IS NOT DISTINCT FROM (SELECT u.trust_score FROM public.users u WHERE u.id = users.id)
      AND negative_notes_count IS NOT DISTINCT FROM (SELECT u.negative_notes_count FROM public.users u WHERE u.id = users.id)
    )
  );

DROP POLICY IF EXISTS users_delete_admin_only ON public.users;
CREATE POLICY users_delete_admin_only ON public.users
  FOR DELETE TO authenticated
  USING (public.is_app_admin());

REVOKE ALL ON TABLE public.users FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.users TO authenticated;

-- 2) public.cards (Pure Individual Star Policies — Zero `is_group_only`)
ALTER TABLE public.cards ENABLE ROW LEVEL SECURITY;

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

CREATE POLICY cards_insert_owner ON public.cards
  FOR INSERT
  TO authenticated
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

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

-- 3) public.user_wallets
ALTER TABLE public.user_wallets ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS user_wallets_select_own_or_admin ON public.user_wallets;
CREATE POLICY user_wallets_select_own_or_admin ON public.user_wallets
  FOR SELECT
  TO authenticated
  USING (
    user_id = public.firebase_uid()
    OR public.is_app_admin()
  );
REVOKE ALL ON TABLE public.user_wallets FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.user_wallets TO authenticated;

-- 4) public.individual_test_tasks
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
REVOKE ALL ON TABLE public.individual_test_tasks FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.individual_test_tasks TO authenticated;

-- 5) public.individual_proofs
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
REVOKE ALL ON TABLE public.individual_proofs FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.individual_proofs TO authenticated;

-- 6) public.individual_proof_attempts
ALTER TABLE public.individual_proof_attempts ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS ind_proof_attempts_select_participant_or_admin ON public.individual_proof_attempts;
CREATE POLICY ind_proof_attempts_select_participant_or_admin ON public.individual_proof_attempts
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.individual_proofs p
      WHERE p.id = individual_proof_attempts.proof_id
        AND (
          p.tester_id = public.firebase_uid()
          OR p.app_owner_id = public.firebase_uid()
          OR public.is_app_admin()
        )
    )
  );
REVOKE ALL ON TABLE public.individual_proof_attempts FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.individual_proof_attempts TO authenticated;

-- 7) public.star_transactions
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
REVOKE ALL ON TABLE public.star_transactions FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.star_transactions TO authenticated;

-- 8) public.star_transfers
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
REVOKE ALL ON TABLE public.star_transfers FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.star_transfers TO authenticated;

-- 9) public.user_violations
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
REVOKE ALL ON TABLE public.user_violations FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.user_violations TO authenticated;

-- 10) public.notifications
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS notifications_select_recipient ON public.notifications;
CREATE POLICY notifications_select_recipient ON public.notifications
  FOR SELECT TO authenticated
  USING (user_id = public.firebase_uid() OR public.is_app_admin());

DROP POLICY IF EXISTS notifications_insert_authenticated ON public.notifications;
DROP POLICY IF EXISTS notifications_insert_self_or_admin ON public.notifications;
CREATE POLICY notifications_insert_self_or_admin ON public.notifications
  FOR INSERT TO authenticated
  WITH CHECK (
    user_id = public.firebase_uid()
    OR public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
    OR public.has_staff_permission('moderate_users')
  );

DROP POLICY IF EXISTS notifications_update_recipient ON public.notifications;
CREATE POLICY notifications_update_recipient ON public.notifications
  FOR UPDATE TO authenticated
  USING (user_id = public.firebase_uid() OR public.is_app_admin())
  WITH CHECK (user_id = public.firebase_uid() OR public.is_app_admin());

DROP POLICY IF EXISTS notifications_delete_recipient ON public.notifications;
CREATE POLICY notifications_delete_recipient ON public.notifications
  FOR DELETE TO authenticated
  USING (user_id = public.firebase_uid() OR public.is_app_admin());

REVOKE ALL ON TABLE public.notifications FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.notifications TO authenticated;

-- public.admin_audit_logs (admin read-only)
ALTER TABLE public.admin_audit_logs ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS admin_audit_logs_select_admin ON public.admin_audit_logs;
CREATE POLICY admin_audit_logs_select_admin ON public.admin_audit_logs
  FOR SELECT TO authenticated
  USING (public.is_app_admin());
REVOKE ALL ON TABLE public.admin_audit_logs FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.admin_audit_logs TO authenticated;

-- 11) storage.objects (`public-assets` & private `proofs`)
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

-- Non-admins may delete from `proofs` ONLY for unreferenced/rejected orphan cleanup (never pending/accepted evidence)
DROP POLICY IF EXISTS testhub_proofs_private_delete ON storage.objects;
CREATE POLICY testhub_proofs_private_delete ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'proofs'
    AND (
      public.is_app_admin()
      OR public.has_staff_permission('manage_cards')
      OR (
        (storage.foldername(name))[1] = public.firebase_uid()
        AND NOT EXISTS (
          SELECT 1
          FROM public.individual_proofs ip
          WHERE ip.storage_path = name
            AND ip.status IN ('pending', 'accepted')
        )
      )
    )
  );

-- ============================================================================
-- SECTION 5: PostgREST Schema Cache Reload
-- ============================================================================

NOTIFY pgrst, 'reload schema';
