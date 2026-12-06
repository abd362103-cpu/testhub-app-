-- ============================================================================
-- TestHub Migration 025: Clean Individual Star System Rebuild
-- ============================================================================
-- Purpose:
--   1. Permanently removes the legacy 15-member group testing system, old
--      exchange/shared-session system, frame/badge group UI rows, legacy
--      snapshot schemas, and group storage policies.
--   2. Redefines delete_card_with_cascade_atomic, reconcile_firebase_uid_by_verified_email,
--      and admin_audit_identity_and_storage_summary without any legacy table references.
--   3. Preserves the complete Individual Star System (017-020), Identity Mapping &
--      Hardening (021-024), public.star_system_settings, public.app_ui_settings
--      ('announcement_marquee'), and all active user/card/wallet/proof structures.
--   4. Installs service_role-only RPC:
--      public.admin_purge_legacy_trial_data_for_clean_rebuild(p_keep_admin_email text)
--      which strictly preserves ONLY 'abd362103@gmail.com' (with exact same PK ID
--      & admin privileges, aborting on missing/conflicting admin records) while
--      purging old trial users, cards, tasks, proofs, logs, reviews, and notifications.
--   5. Never edits 001..024, never touches supabase_migrations.schema_migrations,
--      and never deletes storage.objects rows directly via SQL (use Storage API).
-- ============================================================================

-- ============================================================================
-- SECTION 1: Redefine Shared Functions Without Legacy Group/Exchange References
-- ============================================================================

CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic(p_card_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := public.firebase_uid();
  v_is_admin boolean := public.is_app_admin();
  v_can_manage_cards boolean := v_is_admin OR public.has_staff_permission('manage_cards');
  v_clean_card_id text := trim(COALESCE(p_card_id, ''));
  v_card public.cards%ROWTYPE;
  v_task RECORD;
  v_released_total integer := 0;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_previous_icon text := '';
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT v_is_admin AND NOT public.is_user_active_account() THEN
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
      'previous_icon_url', ''
    );
  END IF;

  IF NOT v_can_manage_cards AND v_card.owner_id IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION 'Forbidden: only the card owner, admin, or manage_cards staff can delete this card';
  END IF;

  v_previous_icon := COALESCE(v_card.app_icon_url, '');

  -- Release unspent reserved escrow back to card owner wallet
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

  DELETE FROM public.cards WHERE id = v_card.id;

  IF v_can_manage_cards AND to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, target_card_id, details)
    VALUES (
      v_uid,
      CASE WHEN v_is_admin THEN 'admin_delete_card' ELSE 'staff_delete_card' END,
      v_card.owner_id,
      v_card.id,
      jsonb_build_object('app_name', v_card.app_name, 'released_stars', v_released_total)
    );
  END IF;

  RETURN jsonb_build_object(
    'deleted', true,
    'already_missing', false,
    'card_id', v_card.id,
    'app_id', v_card.id,
    'previous_icon_url', v_previous_icon,
    'released_stars', v_released_total
  );
END;
$$;

REVOKE ALL ON FUNCTION public.delete_card_with_cascade_atomic(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_card_with_cascade_atomic(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.reconcile_firebase_uid_by_verified_email()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := trim(COALESCE(public.firebase_uid(), ''));
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_jwt_email text := lower(trim(COALESCE(v_jwt ->> 'email', '')));
  v_jwt_verified boolean := (lower(trim(COALESCE(v_jwt ->> 'email_verified', ''))) = 'true');
  v_caller_row public.users%ROWTYPE;
  v_conflict_uid text;
BEGIN
  IF v_caller = '' THEN
    RETURN NULL;
  END IF;

  IF v_jwt_email <> '' AND v_jwt_email <> 'developer@testhub.local' THEN
    SELECT u.id
    INTO v_conflict_uid
    FROM public.users u
    WHERE lower(trim(u.email)) = v_jwt_email
      AND u.id <> v_caller
    LIMIT 1;

    IF v_conflict_uid IS NOT NULL THEN
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مسجل مسبقاً بمعرف هوية (Firebase UID) مختلف. تم إيقاف المزامنة وعدم نقل الملكية تلقائياً.', v_jwt_email;
    END IF;
  END IF;

  IF NOT v_jwt_verified THEN
    RETURN NULL;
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

CREATE OR REPLACE FUNCTION public.admin_audit_identity_and_storage_summary()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, storage, pg_temp
AS $$
DECLARE
  v_duplicate_emails jsonb;
  v_admins jsonb;
  v_mappings_count bigint := 0;
  v_recovery_keys_summary jsonb;
  v_orphan_records jsonb;
  v_storage_buckets jsonb;
  v_storage_objects_summary jsonb;
  v_unreferenced_storage jsonb;
BEGIN
  IF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
     AND COALESCE(auth.role(), '') <> 'service_role'
     AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin or service_role access required';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'normalized_email', grp.norm_email,
    'count', grp.cnt,
    'user_ids', grp.ids
  )), '[]'::jsonb)
  INTO v_duplicate_emails
  FROM (
    SELECT
      lower(trim(u.email)) AS norm_email,
      count(*) AS cnt,
      array_agg(u.id ORDER BY u.created_at ASC) AS ids
    FROM public.users u
    WHERE u.email IS NOT NULL AND trim(u.email) <> ''
    GROUP BY lower(trim(u.email))
    HAVING count(*) > 1
  ) grp;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', u.id,
    'email', u.email,
    'is_email_verified', u.is_email_verified,
    'is_banned', u.is_banned,
    'created_at', u.created_at
  ) ORDER BY u.created_at ASC), '[]'::jsonb)
  INTO v_admins
  FROM public.users u
  WHERE u.is_admin = true;

  SELECT count(*) INTO v_mappings_count
  FROM public.user_identity_mappings;

  SELECT jsonb_build_object(
    'total', count(*),
    'active_unconsumed', count(*) FILTER (WHERE is_consumed = false AND expires_at > now()),
    'consumed', count(*) FILTER (WHERE is_consumed = true),
    'expired_unconsumed', count(*) FILTER (WHERE is_consumed = false AND expires_at <= now())
  )
  INTO v_recovery_keys_summary
  FROM public.admin_recovery_keys;

  SELECT jsonb_build_object(
    'cards_without_owner', (
      SELECT count(*) FROM public.cards c
      WHERE NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = c.owner_id)
    ),
    'wallets_without_user', (
      SELECT count(*) FROM public.user_wallets w
      WHERE NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = w.user_id)
    ),
    'tasks_without_card_or_users', (
      SELECT count(*) FROM public.individual_test_tasks t
      WHERE NOT EXISTS (SELECT 1 FROM public.cards c WHERE c.id = t.card_id)
         OR NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = t.tester_id)
         OR NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = t.app_owner_id)
    ),
    'proofs_without_task', (
      SELECT count(*) FROM public.individual_proofs p
      WHERE NOT EXISTS (SELECT 1 FROM public.individual_test_tasks t WHERE t.id = p.task_id)
    ),
    'notifications_without_user', (
      SELECT count(*) FROM public.notifications n
      WHERE NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = n.user_id)
    )
  )
  INTO v_orphan_records;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', b.id,
    'name', b.name,
    'public', b.public,
    'file_size_limit', b.file_size_limit,
    'allowed_mime_types', b.allowed_mime_types
  ) ORDER BY b.id), '[]'::jsonb)
  INTO v_storage_buckets
  FROM storage.buckets b;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'bucket_id', s.bucket_id,
    'object_count', s.obj_count,
    'total_bytes', s.total_bytes
  ) ORDER BY s.bucket_id), '[]'::jsonb)
  INTO v_storage_objects_summary
  FROM (
    SELECT
      o.bucket_id,
      count(*) AS obj_count,
      COALESCE(sum(COALESCE((o.metadata ->> 'size')::bigint, 0)), 0) AS total_bytes
    FROM storage.objects o
    GROUP BY o.bucket_id
  ) s;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'bucket_id', uo.bucket_id,
    'unreferenced_count', uo.unreferenced_count
  ) ORDER BY uo.bucket_id), '[]'::jsonb)
  INTO v_unreferenced_storage
  FROM (
    SELECT
      o.bucket_id,
      count(*) AS unreferenced_count
    FROM storage.objects o
    WHERE o.bucket_id IN ('public-assets', 'proofs')
      AND NOT EXISTS (
        SELECT 1 FROM public.users u
        WHERE u.avatar_url LIKE '%' || o.name || '%'
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.cards c
        WHERE c.app_icon_url LIKE '%' || o.name || '%'
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.individual_proofs ip
        WHERE ip.storage_path = o.name OR ip.storage_path = o.bucket_id || '/' || o.name
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.individual_proof_attempts ipa
        WHERE ipa.storage_path = o.name OR ipa.storage_path = o.bucket_id || '/' || o.name
      )
    GROUP BY o.bucket_id
  ) uo;

  RETURN jsonb_build_object(
    'audited_at', now(),
    'duplicate_emails', v_duplicate_emails,
    'admin_accounts', v_admins,
    'identity_mappings_count', v_mappings_count,
    'recovery_keys_summary', v_recovery_keys_summary,
    'orphan_records', v_orphan_records,
    'storage_buckets', v_storage_buckets,
    'storage_objects_summary', v_storage_objects_summary,
    'unreferenced_storage_summary', v_unreferenced_storage
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_audit_identity_and_storage_summary() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_audit_identity_and_storage_summary() TO authenticated, service_role;

-- ============================================================================
-- SECTION 2: Remove Legacy Tables from Realtime Publication
-- ============================================================================

DO $$
DECLARE
  v_legacy_tbl text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    FOR v_legacy_tbl IN SELECT unnest(ARRAY[
      'test_groups',
      'group_members',
      'group_apps',
      'group_app_tasks',
      'group_daily_proofs',
      'group_daily_proof_attempts',
      'group_private_messages',
      'exchange_requests',
      'shared_sessions',
      'daily_proofs',
      'app_fingerprints'
    ]) LOOP
      IF EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = v_legacy_tbl
      ) THEN
        EXECUTE format('ALTER PUBLICATION supabase_realtime DROP TABLE public.%I', v_legacy_tbl);
      END IF;
    END LOOP;
  END IF;
END $$;

-- ============================================================================
-- SECTION 3: Clean Storage Policies (Keep public-assets & proofs ONLY)
-- ============================================================================

DROP POLICY IF EXISTS "testhub_chat_uploads_select_authorized" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_select_authorized" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_insert_member" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_admin_update" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_admin_delete" ON storage.objects;

DROP POLICY IF EXISTS "testhub_storage_auth_upload" ON storage.objects;
DROP POLICY IF EXISTS testhub_storage_auth_upload ON storage.objects;
CREATE POLICY testhub_storage_auth_upload ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'public-assets'
    AND public.firebase_uid() IS NOT NULL
    AND (storage.foldername(name))[1] = public.firebase_uid()
  );

DROP POLICY IF EXISTS "testhub_storage_owner_update" ON storage.objects;
DROP POLICY IF EXISTS testhub_storage_owner_update ON storage.objects;
CREATE POLICY testhub_storage_owner_update ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'public-assets'
    AND (
      (storage.foldername(name))[1] = public.firebase_uid()
      OR public.is_app_admin()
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
      (storage.foldername(name))[1] = public.firebase_uid()
      OR public.is_app_admin()
      OR public.has_staff_permission('manage_cards')
    )
  );

-- ============================================================================
-- SECTION 4: Drop All Legacy Group, Exchange, Shared Session & Snapshot Objects
-- ============================================================================

DROP TRIGGER IF EXISTS trg_cards_enforce_fixed_15 ON public.cards;
DROP TRIGGER IF EXISTS trg_cards_guard_group_lifecycle ON public.cards;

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
    'can_read_group_proof_object',
    'get_legacy_cleanup_preview',
    'restore_legacy_testhub_snapshot',
    'admin_inspect_identity_conflicts',
    'admin_restore_identity_snapshot_20261205'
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

-- Remove obsolete legacy group UI rows while keeping announcement_marquee intact
DELETE FROM public.app_ui_settings
WHERE id IN ('group_card_frame', 'group_name_badge');

-- Remove obsolete legacy backup schemas from trial era
DROP SCHEMA IF EXISTS backup_legacy_20261204 CASCADE;
DROP SCHEMA IF EXISTS backup_identity_hardening_20261205 CASCADE;

-- ============================================================================
-- SECTION 5: Guarded Service-Role-Only Clean Rebuild Purge RPC
-- ============================================================================
-- Purpose:
--   Called AFTER Storage API cleanup to remove all non-admin trial accounts,
--   legacy cards, individual tasks/proofs, transactions, transfers, violations,
--   reviews, notifications, and audit logs while strictly preserving:
--     - Sole Admin Account ('abd362103@gmail.com') & exact public.users.id PK
--     - Admin identity mapping (user_identity_mappings) & admin recovery keys
--     - Admin wallet (user_wallets, resetting stale reserved_stars to 0)
--     - Platform Star System configuration (public.star_system_settings)
--     - Announcement marquee settings (public.app_ui_settings)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.admin_purge_legacy_trial_data_for_clean_rebuild(
  p_keep_admin_email text DEFAULT 'abd362103@gmail.com'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_target_email text := lower(trim(COALESCE(p_keep_admin_email, '')));
  v_email_match_count integer := 0;
  v_admin_row public.users%ROWTYPE;
  v_deleted_attempts bigint := 0;
  v_deleted_proofs bigint := 0;
  v_deleted_tasks bigint := 0;
  v_deleted_tx bigint := 0;
  v_deleted_transfers bigint := 0;
  v_deleted_violations bigint := 0;
  v_deleted_audit bigint := 0;
  v_deleted_reviews bigint := 0;
  v_deleted_notifications bigint := 0;
  v_deleted_cards bigint := 0;
  v_deleted_recovery_keys bigint := 0;
  v_deleted_wallets bigint := 0;
  v_deleted_mappings bigint := 0;
  v_deleted_users bigint := 0;
BEGIN
  IF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
     AND COALESCE(auth.role(), '') <> 'service_role' THEN
    RAISE EXCEPTION 'Forbidden: service_role or postgres privileges required';
  END IF;

  IF v_target_email <> 'abd362103@gmail.com' THEN
    RAISE EXCEPTION 'ADMIN_IDENTITY_CONFLICT_ABORT: Only abd362103@gmail.com may be preserved as sole admin.';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('testhub_clean_rebuild_purge_' || v_target_email));

  -- Strict conflict & sole-admin verification before touching ANY row
  SELECT count(*)
  INTO v_email_match_count
  FROM public.users u
  WHERE lower(trim(u.email)) = v_target_email;

  IF v_email_match_count <> 1 THEN
    RAISE EXCEPTION 'ADMIN_IDENTITY_CONFLICT_ABORT: Expected exactly 1 record for %, found %.', v_target_email, v_email_match_count;
  END IF;

  SELECT *
  INTO v_admin_row
  FROM public.users u
  WHERE lower(trim(u.email)) = v_target_email
  FOR UPDATE;

  IF NOT COALESCE(v_admin_row.is_admin, false) OR COALESCE(v_admin_row.is_banned, false) THEN
    RAISE EXCEPTION 'ADMIN_IDENTITY_CONFLICT_ABORT: Account % is missing is_admin=true or is banned.', v_target_email;
  END IF;

  PERFORM set_config('testhub.internal_call', 'on', true);

  DELETE FROM public.individual_proof_attempts;
  GET DIAGNOSTICS v_deleted_attempts = ROW_COUNT;

  DELETE FROM public.individual_proofs;
  GET DIAGNOSTICS v_deleted_proofs = ROW_COUNT;

  DELETE FROM public.individual_test_tasks;
  GET DIAGNOSTICS v_deleted_tasks = ROW_COUNT;

  DELETE FROM public.star_transactions
  WHERE user_id IS DISTINCT FROM v_admin_row.id;
  GET DIAGNOSTICS v_deleted_tx = ROW_COUNT;

  DELETE FROM public.star_transfers;
  GET DIAGNOSTICS v_deleted_transfers = ROW_COUNT;

  DELETE FROM public.user_violations;
  GET DIAGNOSTICS v_deleted_violations = ROW_COUNT;

  DELETE FROM public.admin_audit_logs;
  GET DIAGNOSTICS v_deleted_audit = ROW_COUNT;

  DELETE FROM public.reviews;
  GET DIAGNOSTICS v_deleted_reviews = ROW_COUNT;

  DELETE FROM public.notifications;
  GET DIAGNOSTICS v_deleted_notifications = ROW_COUNT;

  DELETE FROM public.cards;
  GET DIAGNOSTICS v_deleted_cards = ROW_COUNT;

  DELETE FROM public.admin_recovery_keys
  WHERE target_user_id IS DISTINCT FROM v_admin_row.id;
  GET DIAGNOSTICS v_deleted_recovery_keys = ROW_COUNT;

  DELETE FROM public.user_wallets
  WHERE user_id IS DISTINCT FROM v_admin_row.id;
  GET DIAGNOSTICS v_deleted_wallets = ROW_COUNT;

  -- Keep admin wallet clean with zero phantom escrow after all cards/tasks are purged
  PERFORM public.ensure_user_wallet(v_admin_row.id);
  UPDATE public.user_wallets
  SET reserved_stars = 0,
      violations_count = 0,
      negative_notes_count = 0,
      is_frozen = false,
      freeze_reason = NULL,
      updated_at = now()
  WHERE user_id = v_admin_row.id;

  DELETE FROM public.user_identity_mappings
  WHERE user_id IS DISTINCT FROM v_admin_row.id;
  GET DIAGNOSTICS v_deleted_mappings = ROW_COUNT;

  DELETE FROM public.users
  WHERE id IS DISTINCT FROM v_admin_row.id;
  GET DIAGNOSTICS v_deleted_users = ROW_COUNT;

  -- Ensure default star_system_settings row exists
  INSERT INTO public.star_system_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;

  RETURN jsonb_build_object(
    'status', 'clean_rebuild_purged',
    'preserved_admin_id', v_admin_row.id,
    'preserved_admin_email', v_admin_row.email,
    'deleted_counts', jsonb_build_object(
      'individual_proof_attempts', v_deleted_attempts,
      'individual_proofs', v_deleted_proofs,
      'individual_test_tasks', v_deleted_tasks,
      'star_transactions_non_admin', v_deleted_tx,
      'star_transfers', v_deleted_transfers,
      'user_violations', v_deleted_violations,
      'admin_audit_logs', v_deleted_audit,
      'reviews', v_deleted_reviews,
      'notifications', v_deleted_notifications,
      'cards', v_deleted_cards,
      'admin_recovery_keys_non_admin', v_deleted_recovery_keys,
      'user_wallets_non_admin', v_deleted_wallets,
      'user_identity_mappings_non_admin', v_deleted_mappings,
      'users_non_admin', v_deleted_users
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_purge_legacy_trial_data_for_clean_rebuild(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_purge_legacy_trial_data_for_clean_rebuild(text) TO service_role;

NOTIFY pgrst, 'reload schema';
