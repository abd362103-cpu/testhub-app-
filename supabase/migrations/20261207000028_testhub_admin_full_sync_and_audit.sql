-- ============================================================================
-- TestHub Migration 028: Full Admin Sync, Cascade Storage Paths & Audit Logging
-- ============================================================================
-- Strictly Additive & Non-Destructive to Historical Migrations (001..027):
--   1. Updates public.delete_card_with_cascade_atomic(p_card_id text) to collect
--      proof_storage_paths (array_agg(DISTINCT storage_path)) alongside
--      previous_icon_url, support testhub.internal_call / service_role, and
--      grant EXECUTE to authenticated, service_role.
--   2. Adds public.admin_delete_user_atomic(p_target_user_id text, p_actor_id text DEFAULT NULL)
--      to atomically delete a non-protected user, release external escrow,
--      delete all owned cards via public.delete_card_with_cascade_atomic,
--      delete dependent records (notifications, reviews, mappings, etc.),
--      log to admin_audit_logs, and return email, firebase_uids,
--      public_asset_urls, public_asset_paths, and proof_storage_paths.
--   3. Adds public.admin_update_user_moderation_atomic(...) and
--      public.admin_update_card_status_atomic(...) so every ban, restriction,
--      admin promotion/demotion, pin, suspension, and pause is logged in
--      public.admin_audit_logs and returns linked firebase_uids.
--   4. Adds testhub_storage_admin_select_all on storage.objects (public-assets &
--      proofs) and updates testhub_proofs_private_delete so admins can read
--      and delete files in both public-assets and proofs buckets.
-- ============================================================================

-- 1. Update delete_card_with_cascade_atomic to return proof_storage_paths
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

  -- Collect distinct proof screenshot storage paths before CASCADE delete
  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT p_path
      FROM (
        SELECT ip.storage_path AS p_path
        FROM public.individual_proofs ip
        WHERE ip.card_id = v_card.id
        UNION ALL
        SELECT ipa.storage_path AS p_path
        FROM public.individual_proof_attempts ipa
        JOIN public.individual_proofs ip ON ip.id = ipa.proof_id
        WHERE ip.card_id = v_card.id
      ) ps
      WHERE p_path IS NOT NULL AND trim(p_path) <> ''
    ),
    ARRAY[]::text[]
  )
  INTO v_proof_paths;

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

REVOKE ALL ON FUNCTION public.delete_card_with_cascade_atomic(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_card_with_cascade_atomic(text) TO authenticated, service_role;

-- 2. Atomic Admin User Deletion RPC (DB + Cascade Cards + Audit + Storage/UID Manifest)
CREATE OR REPLACE FUNCTION public.admin_delete_user_atomic(
  p_target_user_id text,
  p_actor_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := COALESCE(NULLIF(trim(COALESCE(public.firebase_uid(), '')), ''), NULLIF(trim(COALESCE(p_actor_id, '')), ''));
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

  -- Collect all linked Firebase UIDs (primary ID + any mapped firebase_uids)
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
  )
  INTO v_firebase_uids;

  -- Collect public-assets URLs/paths (avatar + owned card icons)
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
  )
  INTO v_public_asset_urls;

  -- Collect all proofs storage paths associated with this user or their cards
  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT p_path
      FROM (
        SELECT ip.storage_path AS p_path
        FROM public.individual_proofs ip
        WHERE ip.tester_id = v_clean_target
           OR ip.app_owner_id = v_clean_target
           OR ip.card_id IN (SELECT id FROM public.cards WHERE owner_id = v_clean_target)
        UNION ALL
        SELECT ipa.storage_path AS p_path
        FROM public.individual_proof_attempts ipa
        JOIN public.individual_proofs ip ON ip.id = ipa.proof_id
        WHERE ip.tester_id = v_clean_target
           OR ip.app_owner_id = v_clean_target
           OR ip.card_id IN (SELECT id FROM public.cards WHERE owner_id = v_clean_target)
      ) ps
      WHERE p_path IS NOT NULL AND trim(p_path) <> ''
    ),
    ARRAY[]::text[]
  )
  INTO v_proof_paths;

  -- Release reserved escrow back to external app owners for tasks where target was tester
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

  -- Delete all owned cards via public.delete_card_with_cascade_atomic
  FOR v_card IN
    SELECT id FROM public.cards WHERE owner_id = v_clean_target FOR UPDATE
  LOOP
    PERFORM public.delete_card_with_cascade_atomic(v_card.id);
  END LOOP;

  -- Delete remaining dependent rows cleanly
  IF to_regclass('public.reviews') IS NOT NULL THEN
    DELETE FROM public.reviews
    WHERE reviewer_id = v_clean_target
       OR reviewed_user_id = v_clean_target;
  END IF;

  IF to_regclass('public.notifications') IS NOT NULL THEN
    DELETE FROM public.notifications WHERE user_id = v_clean_target;
  END IF;

  DELETE FROM public.individual_proof_attempts
  WHERE proof_id IN (
    SELECT id FROM public.individual_proofs
    WHERE tester_id = v_clean_target
       OR app_owner_id = v_clean_target
  );

  DELETE FROM public.individual_proofs
  WHERE tester_id = v_clean_target
     OR app_owner_id = v_clean_target;

  DELETE FROM public.individual_test_tasks
  WHERE tester_id = v_clean_target
     OR app_owner_id = v_clean_target;

  DELETE FROM public.user_violations
  WHERE user_id = v_clean_target OR beneficiary_owner_id = v_clean_target;

  DELETE FROM public.star_transfers
  WHERE from_user_id = v_clean_target OR to_user_id = v_clean_target;

  DELETE FROM public.star_transactions
  WHERE user_id = v_clean_target OR counterparty_user_id = v_clean_target;

  DELETE FROM public.user_wallets WHERE user_id = v_clean_target;

  DELETE FROM public.user_identity_mappings
  WHERE user_id = v_clean_target OR firebase_uid = v_clean_target;

  DELETE FROM public.users WHERE id = v_clean_target;

  IF to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
    VALUES (
      COALESCE(v_caller, 'service_role'),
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

REVOKE ALL ON FUNCTION public.admin_delete_user_atomic(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_delete_user_atomic(text, text) TO authenticated, service_role;

-- 3. Atomic User Moderation & Admin Role Update RPC with Audit Logging
CREATE OR REPLACE FUNCTION public.admin_update_user_moderation_atomic(
  p_target_user_id text,
  p_is_admin boolean DEFAULT NULL,
  p_is_banned boolean DEFAULT NULL,
  p_is_restricted boolean DEFAULT NULL,
  p_actor_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := COALESCE(NULLIF(trim(COALESCE(public.firebase_uid(), '')), ''), NULLIF(trim(COALESCE(p_actor_id, '')), ''));
  v_is_service boolean := (
    current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(auth.role(), '') = 'service_role'
  );
  v_is_admin boolean := public.is_app_admin();
  v_can_moderate boolean := v_is_service OR v_is_admin OR public.has_staff_permission('moderate_users');
  v_clean_target text := trim(COALESCE(p_target_user_id, ''));
  v_target public.users%ROWTYPE;
  v_updated public.users%ROWTYPE;
  v_firebase_uids text[] := ARRAY[]::text[];
BEGIN
  IF NOT v_can_moderate THEN
    RAISE EXCEPTION 'Forbidden: admin or moderate_users staff permission required';
  END IF;

  IF v_clean_target = '' THEN
    RAISE EXCEPTION 'Target user ID is required';
  END IF;

  IF p_is_admin IS NOT NULL AND NOT v_is_admin AND NOT v_is_service THEN
    RAISE EXCEPTION 'Forbidden: only platform admin can promote or demote admin privileges';
  END IF;

  IF v_caller IS NOT NULL AND v_clean_target = v_caller THEN
    RAISE EXCEPTION 'Forbidden: cannot modify own moderation or admin status';
  END IF;

  SELECT * INTO v_target
  FROM public.users
  WHERE id = v_clean_target
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Target user not found';
  END IF;

  IF NOT v_is_admin AND NOT v_is_service AND COALESCE(v_target.is_admin, false) = true THEN
    RAISE EXCEPTION 'Forbidden: staff members cannot moderate platform admin accounts';
  END IF;

  IF p_is_admin = false AND lower(trim(COALESCE(v_target.email, ''))) = 'abd362103@gmail.com' THEN
    RAISE EXCEPTION 'Forbidden: cannot remove admin privileges from primary platform owner';
  END IF;

  UPDATE public.users
  SET is_admin = COALESCE(p_is_admin, is_admin),
      is_banned = COALESCE(p_is_banned, is_banned),
      is_restricted = COALESCE(p_is_restricted, is_restricted),
      updated_at = now()
  WHERE id = v_clean_target
  RETURNING * INTO v_updated;

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT uid_val
      FROM (
        SELECT v_clean_target AS uid_val
        UNION ALL
        SELECT m.firebase_uid AS uid_val
        FROM public.user_identity_mappings m
        WHERE m.user_id = v_clean_target
      ) u
      WHERE uid_val IS NOT NULL AND trim(uid_val) <> ''
    ),
    ARRAY[v_clean_target]
  )
  INTO v_firebase_uids;

  IF to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
    VALUES (
      COALESCE(v_caller, 'service_role'),
      CASE WHEN v_is_admin OR v_is_service THEN 'admin_update_user_moderation' ELSE 'staff_update_user_moderation' END,
      v_clean_target,
      jsonb_build_object(
        'previous_is_admin', v_target.is_admin,
        'next_is_admin', v_updated.is_admin,
        'previous_is_banned', v_target.is_banned,
        'next_is_banned', v_updated.is_banned,
        'previous_is_restricted', v_target.is_restricted,
        'next_is_restricted', v_updated.is_restricted
      )
    );
  END IF;

  RETURN jsonb_build_object(
    'user', to_jsonb(v_updated),
    'email', COALESCE(v_updated.email, ''),
    'firebase_uids', to_jsonb(v_firebase_uids)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_update_user_moderation_atomic(text, boolean, boolean, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_user_moderation_atomic(text, boolean, boolean, boolean, text) TO authenticated, service_role;

-- 4. Atomic Card Status Update RPC (Pin, Suspend, Pause) with Audit Logging
CREATE OR REPLACE FUNCTION public.admin_update_card_status_atomic(
  p_card_id text,
  p_is_pinned boolean DEFAULT NULL,
  p_is_suspended boolean DEFAULT NULL,
  p_is_paused boolean DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_is_admin boolean := public.is_app_admin();
  v_can_manage_cards boolean := v_is_admin OR public.has_staff_permission('manage_cards');
  v_clean_card_id text := trim(COALESCE(p_card_id, ''));
  v_card public.cards%ROWTYPE;
  v_updated public.cards%ROWTYPE;
  v_next_status text;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF v_clean_card_id = '' THEN
    RAISE EXCEPTION 'Application ID is required';
  END IF;

  SELECT * INTO v_card
  FROM public.cards
  WHERE id = v_clean_card_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Card not found';
  END IF;

  IF (p_is_pinned IS NOT NULL OR p_is_suspended IS NOT NULL) AND NOT v_can_manage_cards THEN
    RAISE EXCEPTION 'Forbidden: admin or manage_cards permission required';
  END IF;

  IF NOT v_can_manage_cards AND v_card.owner_id IS DISTINCT FROM v_caller THEN
    RAISE EXCEPTION 'Forbidden: only card owner or authorized staff can modify this card';
  END IF;

  v_next_status := CASE
    WHEN p_is_suspended IS TRUE THEN 'suspended'
    WHEN p_is_suspended IS FALSE AND v_card.status = 'suspended' THEN 'available'
    WHEN p_is_suspended IS FALSE THEN COALESCE(NULLIF(v_card.status, ''), 'available')
    ELSE v_card.status
  END;

  UPDATE public.cards
  SET is_pinned = COALESCE(p_is_pinned, is_pinned),
      is_suspended = COALESCE(p_is_suspended, is_suspended),
      is_paused = COALESCE(p_is_paused, is_paused),
      status = v_next_status,
      updated_at = now()
  WHERE id = v_clean_card_id
  RETURNING * INTO v_updated;

  IF v_can_manage_cards
     AND (p_is_pinned IS NOT NULL OR p_is_suspended IS NOT NULL OR p_is_paused IS NOT NULL)
     AND to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, target_card_id, details)
    VALUES (
      v_caller,
      CASE WHEN v_is_admin THEN 'admin_update_card_status' ELSE 'staff_update_card_status' END,
      v_card.owner_id,
      v_card.id,
      jsonb_build_object(
        'app_name', v_card.app_name,
        'is_pinned', v_updated.is_pinned,
        'is_suspended', v_updated.is_suspended,
        'is_paused', v_updated.is_paused,
        'status', v_updated.status
      )
    );
  END IF;

  RETURN to_jsonb(v_updated);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_update_card_status_atomic(text, boolean, boolean, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_card_status_atomic(text, boolean, boolean, boolean) TO authenticated, service_role;

-- 5. Storage Objects Policies: Admin Select All & Delete Access on public-assets & proofs
DROP POLICY IF EXISTS testhub_storage_admin_select_all ON storage.objects;
CREATE POLICY testhub_storage_admin_select_all ON storage.objects
  FOR SELECT
  TO authenticated
  USING (
    bucket_id IN ('public-assets', 'proofs')
    AND public.is_app_admin()
  );

DROP POLICY IF EXISTS testhub_storage_public_read ON storage.objects;
CREATE POLICY testhub_storage_public_read ON storage.objects
  FOR SELECT
  TO anon, authenticated
  USING (bucket_id = 'public-assets');

DROP POLICY IF EXISTS testhub_storage_owner_delete ON storage.objects;
CREATE POLICY testhub_storage_owner_delete ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'public-assets'
    AND (
      (storage.foldername(name))[1] = public.firebase_uid()
      OR (
        (storage.foldername(name))[1] = 'frame-templates'
        AND (storage.foldername(name))[2] = public.firebase_uid()
        AND (public.is_app_admin() OR public.has_staff_permission('manage_ui'))
      )
      OR public.is_app_admin()
      OR public.has_staff_permission('manage_cards')
    )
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
      OR EXISTS (
        SELECT 1
        FROM public.individual_proof_attempts ipa
        JOIN public.individual_proofs ip ON ip.id = ipa.proof_id
        WHERE ipa.storage_path = name
          AND (ip.tester_id = public.firebase_uid() OR ip.app_owner_id = public.firebase_uid())
      )
    )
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

NOTIFY pgrst, 'reload schema';
