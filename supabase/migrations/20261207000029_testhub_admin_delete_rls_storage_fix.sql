-- ============================================================================
-- TestHub Migration 029: Hardened Admin Delete RPC Grants & Storage Policies
-- ============================================================================
-- Strictly Additive & Non-Destructive to Historical Migrations (001..028):
--   1. Standardizes public.admin_delete_user_atomic(p_target_user_id text) and
--      public.delete_card_with_cascade_atomic(p_card_id text) without overload
--      ambiguity, guarding optional tables (e.g., individual_proof_attempts) via
--      to_regclass() + dynamic EXECUTE so missing tables never break deletes.
--   2. Grants EXECUTE on both functions to authenticated, service_role.
--   3. Guarantees storage.objects allows public.is_app_admin() to SELECT and
--      DELETE objects in both public-assets and proofs buckets without any
--      reference to non-existent tables.
-- ============================================================================

DROP FUNCTION IF EXISTS public.admin_delete_user_atomic(text, text);
DROP FUNCTION IF EXISTS public.admin_delete_user_atomic(text);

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
  v_affected_group_ids uuid[];
  v_fingerprint_ids uuid[];
  v_gid uuid;
  v_remaining integer;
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

  IF to_regclass('public.individual_proofs') IS NOT NULL THEN
    SELECT COALESCE(
      ARRAY(
        SELECT DISTINCT ip.storage_path
        FROM public.individual_proofs ip
        WHERE ip.card_id = v_card.id
          AND ip.storage_path IS NOT NULL
          AND trim(ip.storage_path) <> ''
      ),
      ARRAY[]::text[]
    )
    INTO v_proof_paths;

    IF to_regclass('public.individual_proof_attempts') IS NOT NULL THEN
      EXECUTE $sql$
        SELECT COALESCE(
          ARRAY(
            SELECT DISTINCT ipa.storage_path
            FROM public.individual_proof_attempts ipa
            JOIN public.individual_proofs ip ON ip.id = ipa.proof_id
            WHERE ip.card_id = $1
              AND ipa.storage_path IS NOT NULL
              AND trim(ipa.storage_path) <> ''
          ),
          ARRAY[]::text[]
        )
      $sql$
      INTO v_attempt_paths
      USING v_card.id;

      SELECT COALESCE(
        ARRAY(
          SELECT DISTINCT p_path
          FROM unnest(v_proof_paths || v_attempt_paths) AS p_path
          WHERE p_path IS NOT NULL AND trim(p_path) <> ''
        ),
        ARRAY[]::text[]
      )
      INTO v_proof_paths;
    END IF;
  END IF;

  IF to_regclass('public.individual_test_tasks') IS NOT NULL THEN
    FOR v_task IN
      SELECT * FROM public.individual_test_tasks
      WHERE card_id = v_clean_card_id AND reserved_stars_remaining > 0
      FOR UPDATE
    LOOP
      v_released_total := v_released_total + v_task.reserved_stars_remaining;
    END LOOP;
  END IF;

  IF v_released_total > 0 AND to_regclass('public.user_wallets') IS NOT NULL THEN
    v_owner_wallet := public.ensure_user_wallet(v_card.owner_id);
    UPDATE public.user_wallets
    SET reserved_stars = GREATEST(0, reserved_stars - v_released_total),
        available_stars = available_stars + LEAST(v_released_total, v_owner_wallet.reserved_stars),
        updated_at = now()
    WHERE user_id = v_card.owner_id
    RETURNING * INTO v_owner_wallet;

    IF to_regclass('public.star_transactions') IS NOT NULL THEN
      INSERT INTO public.star_transactions (
        user_id, card_id, tx_type, stars_delta, reserved_delta,
        balance_after, reserved_after, reason
      ) VALUES (
        v_card.owner_id, NULL, 'escrow_release', v_released_total, -v_released_total,
        v_owner_wallet.available_stars, v_owner_wallet.reserved_stars,
        'استرداد نجوم الضمان المحجوزة عند حذف بطاقة «' || v_card.app_name || '»'
      );
    END IF;
  END IF;

  -- Clean up legacy group & exchange links safely (releases group_members_app_id_fkey ON DELETE RESTRICT)
  IF to_regclass('public.group_members') IS NOT NULL THEN
    EXECUTE $sql$
      SELECT
        ARRAY_AGG(DISTINCT gm.group_id),
        ARRAY_AGG(DISTINCT gm.fingerprint_id) FILTER (WHERE gm.fingerprint_id IS NOT NULL)
      FROM public.group_members gm
      WHERE gm.app_id = $1
    $sql$
    INTO v_affected_group_ids, v_fingerprint_ids
    USING v_card.id;

    IF v_affected_group_ids IS NOT NULL
       AND array_length(v_affected_group_ids, 1) > 0
       AND to_regclass('public.test_groups') IS NOT NULL THEN
      EXECUTE $sql$
        SELECT count(*)
        FROM (
          SELECT 1
          FROM public.test_groups tg
          WHERE tg.id = ANY($1)
          ORDER BY tg.id
          FOR UPDATE
        ) locked
      $sql$
      USING v_affected_group_ids;
    END IF;
  END IF;

  IF to_regclass('public.group_private_messages') IS NOT NULL THEN
    EXECUTE 'DELETE FROM public.group_private_messages WHERE app_id = $1' USING v_card.id;
  END IF;
  IF to_regclass('public.group_daily_proof_attempts') IS NOT NULL AND to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    EXECUTE $sql$
      DELETE FROM public.group_daily_proof_attempts
      WHERE proof_id IN (SELECT id FROM public.group_daily_proofs WHERE app_id = $1)
    $sql$
    USING v_card.id;
  END IF;
  IF to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    EXECUTE 'DELETE FROM public.group_daily_proofs WHERE app_id = $1' USING v_card.id;
  END IF;
  IF to_regclass('public.group_app_tasks') IS NOT NULL THEN
    EXECUTE 'DELETE FROM public.group_app_tasks WHERE app_id = $1' USING v_card.id;
  END IF;
  IF to_regclass('public.group_apps') IS NOT NULL THEN
    EXECUTE 'DELETE FROM public.group_apps WHERE app_id = $1' USING v_card.id;
  END IF;
  IF to_regclass('public.group_members') IS NOT NULL THEN
    EXECUTE 'DELETE FROM public.group_members WHERE app_id = $1' USING v_card.id;
  END IF;
  IF to_regclass('public.app_fingerprints') IS NOT NULL THEN
    EXECUTE $sql$
      DELETE FROM public.app_fingerprints
      WHERE app_id = $1
         OR ($2 IS NOT NULL AND id = ANY($2))
    $sql$
    USING v_card.id, v_fingerprint_ids;
  END IF;

  IF v_affected_group_ids IS NOT NULL
     AND to_regclass('public.group_members') IS NOT NULL
     AND to_regclass('public.test_groups') IS NOT NULL THEN
    FOREACH v_gid IN ARRAY v_affected_group_ids LOOP
      EXECUTE 'SELECT LEAST(15, GREATEST(0, COUNT(*)::integer)) FROM public.group_members gm2 WHERE gm2.group_id = $1'
      INTO v_remaining
      USING v_gid;

      EXECUTE $sql$
        UPDATE public.test_groups
        SET member_count = $1,
            apps_count = $1,
            status = CASE
              WHEN status = 'active' AND $1 < 15 THEN 'completed'
              ELSE status
            END
        WHERE id = $2
      $sql$
      USING v_remaining, v_gid;
    END LOOP;
  END IF;

  IF to_regclass('public.exchange_requests') IS NOT NULL THEN
    EXECUTE 'DELETE FROM public.exchange_requests WHERE card_id = $1 OR tester_card_id = $1'
    USING v_card.id;
  END IF;
  IF to_regclass('public.shared_sessions') IS NOT NULL THEN
    EXECUTE 'DELETE FROM public.shared_sessions WHERE card_id = $1 OR card_id_a = $1 OR card_id_b = $1'
    USING v_card.id;
  END IF;
  IF to_regclass('public.daily_proofs') IS NOT NULL THEN
    EXECUTE 'DELETE FROM public.daily_proofs WHERE card_id = $1' USING v_card.id;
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
    )
    INTO v_firebase_uids;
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
  )
  INTO v_public_asset_urls;

  IF to_regclass('public.individual_proofs') IS NOT NULL THEN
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
    )
    INTO v_proof_paths;

    IF to_regclass('public.individual_proof_attempts') IS NOT NULL THEN
      EXECUTE $sql$
        SELECT COALESCE(
          ARRAY(
            SELECT DISTINCT ipa.storage_path
            FROM public.individual_proof_attempts ipa
            JOIN public.individual_proofs ip ON ip.id = ipa.proof_id
            WHERE (
              ip.tester_id = $1
              OR ip.app_owner_id = $1
              OR ip.card_id IN (SELECT id FROM public.cards WHERE owner_id = $1)
            )
              AND ipa.storage_path IS NOT NULL
              AND trim(ipa.storage_path) <> ''
          ),
          ARRAY[]::text[]
        )
      $sql$
      INTO v_attempt_paths
      USING v_clean_target;

      SELECT COALESCE(
        ARRAY(
          SELECT DISTINCT p_path
          FROM unnest(v_proof_paths || v_attempt_paths) AS p_path
          WHERE p_path IS NOT NULL AND trim(p_path) <> ''
        ),
        ARRAY[]::text[]
      )
      INTO v_proof_paths;
    END IF;
  END IF;

  IF to_regclass('public.individual_test_tasks') IS NOT NULL AND to_regclass('public.user_wallets') IS NOT NULL THEN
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

      IF to_regclass('public.star_transactions') IS NOT NULL THEN
        INSERT INTO public.star_transactions (
          user_id, card_id, tx_type, stars_delta, reserved_delta,
          balance_after, reserved_after, reason
        ) VALUES (
          v_task.app_owner_id, v_task.card_id, 'escrow_release',
          v_task.reserved_stars_remaining, -v_task.reserved_stars_remaining,
          v_owner_wallet.available_stars, v_owner_wallet.reserved_stars,
          'استرداد نجوم الضمان المحجوزة عند حذف حساب مختبر'
        );
      END IF;
    END LOOP;
  END IF;

  FOR v_card IN
    SELECT id FROM public.cards WHERE owner_id = v_clean_target FOR UPDATE
  LOOP
    PERFORM public.delete_card_with_cascade_atomic(v_card.id);
  END LOOP;

  IF to_regclass('public.reviews') IS NOT NULL THEN
    DELETE FROM public.reviews
    WHERE reviewer_id = v_clean_target
       OR reviewed_user_id = v_clean_target;
  END IF;

  IF to_regclass('public.notifications') IS NOT NULL THEN
    DELETE FROM public.notifications WHERE user_id = v_clean_target;
  END IF;

  IF to_regclass('public.individual_proof_attempts') IS NOT NULL THEN
    EXECUTE $sql$
      DELETE FROM public.individual_proof_attempts
      WHERE proof_id IN (
        SELECT id FROM public.individual_proofs
        WHERE tester_id = $1 OR app_owner_id = $1
      )
    $sql$
    USING v_clean_target;
  END IF;

  IF to_regclass('public.individual_proofs') IS NOT NULL THEN
    DELETE FROM public.individual_proofs
    WHERE tester_id = v_clean_target OR app_owner_id = v_clean_target;
  END IF;

  IF to_regclass('public.individual_test_tasks') IS NOT NULL THEN
    DELETE FROM public.individual_test_tasks
    WHERE tester_id = v_clean_target OR app_owner_id = v_clean_target;
  END IF;

  IF to_regclass('public.user_violations') IS NOT NULL THEN
    DELETE FROM public.user_violations
    WHERE user_id = v_clean_target OR beneficiary_owner_id = v_clean_target;
  END IF;

  IF to_regclass('public.star_transfers') IS NOT NULL THEN
    DELETE FROM public.star_transfers
    WHERE from_user_id = v_clean_target OR to_user_id = v_clean_target;
  END IF;

  IF to_regclass('public.star_transactions') IS NOT NULL THEN
    DELETE FROM public.star_transactions
    WHERE user_id = v_clean_target OR counterparty_user_id = v_clean_target;
  END IF;

  IF to_regclass('public.user_wallets') IS NOT NULL THEN
    DELETE FROM public.user_wallets WHERE user_id = v_clean_target;
  END IF;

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

REVOKE ALL ON FUNCTION public.admin_delete_user_atomic(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_delete_user_atomic(text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.delete_card_with_cascade_atomic(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_card_with_cascade_atomic(text) TO authenticated, service_role;

-- Storage Policies: Guarantee public.is_app_admin() SELECT & DELETE on public-assets and proofs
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
