-- ============================================================================
-- Migration 007: Atomic Cascade Deletion for Cards (Admin & Waiting Owner)
-- Purpose: Safely removes group_members, group_apps, group_app_tasks,
--          group_daily_proofs (+ attempts), group_private_messages,
--          app_fingerprints, recalculates test_groups counts, and cleans
--          legacy card tables before deleting public.cards so ON DELETE RESTRICT
--          on group_members(app_id) never blocks valid admin or owner deletions.
-- ============================================================================

DROP FUNCTION IF EXISTS public.delete_card_with_cascade_atomic(text);

CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic(
  p_card_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_is_admin boolean := public.is_app_admin();
  v_clean_card_id text := trim(COALESCE(p_card_id, ''));
  v_card public.cards%ROWTYPE;
  v_affected_group_ids uuid[];
  v_fingerprint_ids uuid[];
  v_blocked_status text;
  v_gid uuid;
  v_remaining integer;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT v_is_admin AND NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: restricted or banned accounts cannot delete applications';
  END IF;

  IF v_clean_card_id = '' THEN
    RAISE EXCEPTION 'Application ID is required';
  END IF;

  SELECT * INTO v_card
  FROM public.cards c
  WHERE c.id = v_clean_card_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'deleted', true,
      'already_missing', true,
      'app_id', v_clean_card_id,
      'previous_icon_url', '',
      'affected_group_ids', '[]'::jsonb
    );
  END IF;

  IF NOT v_is_admin AND v_card.owner_id IS DISTINCT FROM v_caller THEN
    RAISE EXCEPTION 'Forbidden: only the application owner or an admin can delete this application';
  END IF;

  -- Non-admin owners cannot delete cards that belong to an active/completed test group
  IF NOT v_is_admin THEN
    SELECT tg.status INTO v_blocked_status
    FROM public.group_members gm
    JOIN public.test_groups tg ON tg.id = gm.group_id
    WHERE gm.app_id = v_card.id
      AND tg.status <> 'waiting'
    LIMIT 1;

    IF v_blocked_status IS NOT NULL THEN
      RAISE EXCEPTION 'Forbidden: application can only be deleted while group is waiting (current status: %)', v_blocked_status;
    END IF;
  END IF;

  SELECT
    ARRAY_AGG(DISTINCT gm.group_id),
    ARRAY_AGG(DISTINCT gm.fingerprint_id) FILTER (WHERE gm.fingerprint_id IS NOT NULL)
  INTO v_affected_group_ids, v_fingerprint_ids
  FROM public.group_members gm
  WHERE gm.app_id = v_card.id;

  IF v_affected_group_ids IS NOT NULL AND array_length(v_affected_group_ids, 1) > 0 THEN
    -- Lock affected groups in consistent order to keep member_count/apps_count accurate
    PERFORM 1
    FROM public.test_groups tg
    WHERE tg.id = ANY(v_affected_group_ids)
    ORDER BY tg.id
    FOR UPDATE;
  END IF;

  -- Clean up group child records & group membership (releases ON DELETE RESTRICT on cards & fingerprints)
  IF to_regclass('public.group_private_messages') IS NOT NULL THEN
    DELETE FROM public.group_private_messages WHERE app_id = v_card.id;
  END IF;

  IF to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    DELETE FROM public.group_daily_proofs WHERE app_id = v_card.id;
  END IF;

  IF to_regclass('public.group_app_tasks') IS NOT NULL THEN
    DELETE FROM public.group_app_tasks WHERE app_id = v_card.id;
  END IF;

  IF to_regclass('public.group_apps') IS NOT NULL THEN
    DELETE FROM public.group_apps WHERE app_id = v_card.id;
  END IF;

  IF to_regclass('public.group_members') IS NOT NULL THEN
    DELETE FROM public.group_members WHERE app_id = v_card.id;
  END IF;

  IF to_regclass('public.app_fingerprints') IS NOT NULL THEN
    DELETE FROM public.app_fingerprints
    WHERE app_id = v_card.id
       OR (v_fingerprint_ids IS NOT NULL AND id = ANY(v_fingerprint_ids));
  END IF;

  IF v_affected_group_ids IS NOT NULL THEN
    FOREACH v_gid IN ARRAY v_affected_group_ids LOOP
      SELECT COUNT(*)::integer INTO v_remaining
      FROM public.group_members gm2
      WHERE gm2.group_id = v_gid;

      UPDATE public.test_groups
      SET member_count = v_remaining,
          apps_count = v_remaining
      WHERE id = v_gid;
    END LOOP;
  END IF;

  -- Legacy / exchange card dependents
  DELETE FROM public.exchange_requests
  WHERE card_id = v_card.id OR tester_card_id = v_card.id;

  DELETE FROM public.shared_sessions
  WHERE card_id = v_card.id OR card_id_a = v_card.id OR card_id_b = v_card.id;

  DELETE FROM public.daily_proofs
  WHERE card_id = v_card.id;

  DELETE FROM public.reviews
  WHERE card_id = v_card.id OR target_card_id = v_card.id;

  DELETE FROM public.cards
  WHERE id = v_card.id;

  RETURN jsonb_build_object(
    'deleted', true,
    'already_missing', false,
    'app_id', v_card.id,
    'previous_icon_url', COALESCE(v_card.app_icon_url, ''),
    'affected_group_ids', COALESCE(to_jsonb(v_affected_group_ids), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.delete_card_with_cascade_atomic(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.delete_card_with_cascade_atomic(text) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
