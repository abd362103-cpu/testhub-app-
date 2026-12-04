-- ============================================================================
-- TestHub Migration 008: Consolidated Realtime & Group Icons Hardening
-- ============================================================================
-- Safe, additive, idempotent PostgreSQL migration.
-- Backward-compatible: the frontend operates cleanly even before execution.
-- Preserves:
--   - Fixed 15-app capacity per group & 14-day testing cycle
--   - Firebase UID (TEXT) authentication + strict RLS isolation
--   - Existing groups, cards, users, reviews, proofs, and notifications
-- ============================================================================

-- ============================================================================
-- SECTION 1: Include updated_at in Public Group Apps Preview RPC
-- Enables deterministic icon freshness resolution when an app is edited in waiting.
-- ============================================================================

DROP FUNCTION IF EXISTS public.get_public_group_apps_preview();

CREATE OR REPLACE FUNCTION public.get_public_group_apps_preview()
RETURNS TABLE (
  public_group_id text,
  group_id uuid,
  app_id text,
  owner_uid text,
  owner_name text,
  app_name text,
  app_icon_url text,
  slot_index bigint,
  created_at timestamptz,
  updated_at timestamptz
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT
    tg.public_id AS public_group_id,
    ga.group_id,
    ga.app_id,
    ga.owner_uid,
    COALESCE(NULLIF(trim(u.name), ''), NULLIF(trim(c.owner_name), ''), 'مطور') AS owner_name,
    COALESCE(NULLIF(trim(ga.app_name), ''), NULLIF(trim(c.app_name), ''), 'تطبيق') AS app_name,
    COALESCE(NULLIF(trim(ga.app_icon_url), ''), NULLIF(trim(c.app_icon_url), ''), '') AS app_icon_url,
    ROW_NUMBER() OVER (PARTITION BY ga.group_id ORDER BY ga.created_at ASC, ga.id ASC) - 1 AS slot_index,
    ga.created_at,
    GREATEST(ga.updated_at, ga.created_at) AS updated_at
  FROM public.group_apps ga
  JOIN public.test_groups tg ON tg.id = ga.group_id
  LEFT JOIN public.cards c ON c.id = ga.app_id
  LEFT JOIN public.users u ON u.id = ga.owner_uid
  WHERE tg.status IN ('waiting', 'active', 'completed')
  ORDER BY ga.group_id, ga.created_at ASC, ga.id ASC;
$$;

REVOKE ALL ON FUNCTION public.get_public_group_apps_preview() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_group_apps_preview() TO anon, authenticated;

-- ============================================================================
-- SECTION 2: Include updated_at in get_group_workspace_state apps JSONB payload
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_group_workspace_state(p_group_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_group public.test_groups%ROWTYPE;
  v_day_info record;
  v_apps jsonb := '[]'::jsonb;
  v_tasks jsonb := '[]'::jsonb;
  v_my_proofs jsonb := '[]'::jsonb;
  v_incoming_proofs jsonb := '[]'::jsonb;
  v_unread_chat jsonb := '[]'::jsonb;
  v_stats jsonb;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  IF p_group_id IS NULL OR NOT public.is_group_member(p_group_id, v_caller) THEN
    RAISE EXCEPTION 'Forbidden: access to requested group is denied';
  END IF;

  -- Authoritative server-side end-of-day credit check on every load/refresh
  PERFORM public.credit_expired_pending_group_proofs_atomic(p_group_id);

  SELECT * INTO v_group
  FROM public.test_groups g
  WHERE g.id = p_group_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Forbidden: access denied';
  END IF;

  SELECT * INTO v_day_info
  FROM public.get_server_test_day_info(p_group_id);

  IF v_group.status IN ('active', 'completed') THEN
    SELECT COALESCE(jsonb_agg(
      jsonb_build_object(
        'app_id', ga.app_id,
        'owner_uid', ga.owner_uid,
        'owner_name', COALESCE(NULLIF(trim(u.name), ''), NULLIF(trim(c.owner_name), ''), 'مطور'),
        'owner_avatar', COALESCE(u.avatar_url, ''),
        'app_name', COALESCE(NULLIF(trim(ga.app_name), ''), NULLIF(trim(c.app_name), ''), 'تطبيق'),
        'app_icon_url', COALESCE(NULLIF(trim(ga.app_icon_url), ''), NULLIF(trim(c.app_icon_url), ''), ''),
        'package_name', ga.package_name,
        'google_group_url', ga.google_group_url,
        'web_opt_in_url', ga.web_opt_in_url,
        'play_store_url', ga.play_store_url,
        'is_own_app', (ga.owner_uid = v_caller),
        'updated_at', GREATEST(ga.updated_at, ga.created_at)
      ) ORDER BY ga.created_at ASC, ga.id ASC
    ), '[]'::jsonb)
    INTO v_apps
    FROM public.group_apps ga
    LEFT JOIN public.cards c ON c.id = ga.app_id
    LEFT JOIN public.users u ON u.id = ga.owner_uid
    WHERE ga.group_id = p_group_id;
  ELSE
    SELECT COALESCE(jsonb_agg(
      jsonb_build_object(
        'app_id', ga.app_id,
        'owner_uid', ga.owner_uid,
        'owner_name', COALESCE(NULLIF(trim(u.name), ''), NULLIF(trim(c.owner_name), ''), 'مطور'),
        'owner_avatar', COALESCE(u.avatar_url, ''),
        'app_name', COALESCE(NULLIF(trim(ga.app_name), ''), NULLIF(trim(c.app_name), ''), 'تطبيق'),
        'app_icon_url', COALESCE(NULLIF(trim(ga.app_icon_url), ''), NULLIF(trim(c.app_icon_url), ''), ''),
        'package_name', CASE WHEN ga.owner_uid = v_caller THEN ga.package_name ELSE NULL END,
        'google_group_url', CASE WHEN ga.owner_uid = v_caller THEN ga.google_group_url ELSE NULL END,
        'web_opt_in_url', CASE WHEN ga.owner_uid = v_caller THEN ga.web_opt_in_url ELSE NULL END,
        'play_store_url', CASE WHEN ga.owner_uid = v_caller THEN ga.play_store_url ELSE NULL END,
        'is_own_app', (ga.owner_uid = v_caller),
        'updated_at', GREATEST(ga.updated_at, ga.created_at)
      ) ORDER BY ga.created_at ASC, ga.id ASC
    ), '[]'::jsonb)
    INTO v_apps
    FROM public.group_apps ga
    LEFT JOIN public.cards c ON c.id = ga.app_id
    LEFT JOIN public.users u ON u.id = ga.owner_uid
    WHERE ga.group_id = p_group_id;
  END IF;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', t.id,
      'app_id', t.app_id,
      'app_owner_uid', t.app_owner_uid,
      'google_group_joined', t.google_group_joined,
      'web_opt_in_completed', t.web_opt_in_completed,
      'app_download_verified', t.app_download_verified,
      'google_group_completed_at', t.google_group_completed_at,
      'web_opt_in_completed_at', t.web_opt_in_completed_at,
      'download_verified_at', t.download_verified_at,
      'status', t.status
    ) ORDER BY t.created_at ASC
  ), '[]'::jsonb)
  INTO v_tasks
  FROM public.group_app_tasks t
  WHERE t.group_id = p_group_id
    AND t.tester_uid = v_caller;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', p.id,
      'group_id', p.group_id,
      'app_id', p.app_id,
      'tester_uid', p.tester_uid,
      'app_owner_uid', p.app_owner_uid,
      'proof_date', p.proof_date,
      'storage_path', p.storage_path,
      'file_hash', p.file_hash,
      'tester_note', p.tester_note,
      'verification_status', p.verification_status,
      'submitted_at', p.submitted_at,
      'verified_at', p.verified_at,
      'reviewed_at', p.reviewed_at,
      'reviewed_by', p.reviewed_by,
      'rejection_reason', p.rejection_reason,
      'attempts_count', p.attempts_count,
      'current_attempt_id', p.current_attempt_id,
      'day_deadline_at', p.day_deadline_at,
      'credited_at', p.credited_at,
      'late_review_status', p.late_review_status,
      'late_review_reason', p.late_review_reason,
      'late_reviewed_at', p.late_reviewed_at,
      'attempts', COALESCE((
        SELECT jsonb_agg(
          jsonb_build_object(
            'id', a.id,
            'attempt_number', a.attempt_number,
            'storage_path', a.storage_path,
            'file_hash', a.file_hash,
            'tester_note', a.tester_note,
            'status', a.status,
            'submitted_at', a.submitted_at,
            'reviewed_at', a.reviewed_at,
            'rejection_reason', a.rejection_reason,
            'credited_at', a.credited_at,
            'late_review_status', a.late_review_status,
            'late_review_reason', a.late_review_reason
          ) ORDER BY a.attempt_number DESC
        )
        FROM public.group_daily_proof_attempts a
        WHERE a.proof_id = p.id
      ), '[]'::jsonb)
    ) ORDER BY p.proof_date DESC, p.submitted_at DESC
  ), '[]'::jsonb)
  INTO v_my_proofs
  FROM public.group_daily_proofs p
  WHERE p.group_id = p_group_id
    AND p.tester_uid = v_caller;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', p.id,
      'group_id', p.group_id,
      'app_id', p.app_id,
      'tester_uid', p.tester_uid,
      'tester_name', COALESCE(NULLIF(trim(u.name), ''), 'مطور'),
      'tester_avatar', COALESCE(u.avatar_url, ''),
      'app_owner_uid', p.app_owner_uid,
      'proof_date', p.proof_date,
      'storage_path', p.storage_path,
      'file_hash', p.file_hash,
      'tester_note', p.tester_note,
      'verification_status', p.verification_status,
      'submitted_at', p.submitted_at,
      'verified_at', p.verified_at,
      'reviewed_at', p.reviewed_at,
      'reviewed_by', p.reviewed_by,
      'rejection_reason', p.rejection_reason,
      'attempts_count', p.attempts_count,
      'current_attempt_id', p.current_attempt_id,
      'day_deadline_at', p.day_deadline_at,
      'credited_at', p.credited_at,
      'late_review_status', p.late_review_status,
      'late_review_reason', p.late_review_reason,
      'late_reviewed_at', p.late_reviewed_at,
      'attempts', COALESCE((
        SELECT jsonb_agg(
          jsonb_build_object(
            'id', a.id,
            'attempt_number', a.attempt_number,
            'storage_path', a.storage_path,
            'file_hash', a.file_hash,
            'tester_note', a.tester_note,
            'status', a.status,
            'submitted_at', a.submitted_at,
            'reviewed_at', a.reviewed_at,
            'rejection_reason', a.rejection_reason,
            'credited_at', a.credited_at,
            'late_review_status', a.late_review_status,
            'late_review_reason', a.late_review_reason
          ) ORDER BY a.attempt_number DESC
        )
        FROM public.group_daily_proof_attempts a
        WHERE a.proof_id = p.id
      ), '[]'::jsonb)
    ) ORDER BY
      CASE WHEN p.verification_status = 'pending' THEN 0 ELSE 1 END,
      p.proof_date DESC,
      p.submitted_at DESC
  ), '[]'::jsonb)
  INTO v_incoming_proofs
  FROM public.group_daily_proofs p
  LEFT JOIN public.users u ON u.id = p.tester_uid
  WHERE p.group_id = p_group_id
    AND p.app_owner_uid = v_caller;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'app_id', sub.app_id,
      'tester_uid', sub.tester_uid,
      'unread_count', sub.cnt
    )
  ), '[]'::jsonb)
  INTO v_unread_chat
  FROM (
    SELECT m.app_id, m.tester_uid, COUNT(*)::integer AS cnt
    FROM public.group_private_messages m
    WHERE m.group_id = p_group_id
      AND (m.tester_uid = v_caller OR m.app_owner_uid = v_caller)
      AND m.sender_uid <> v_caller
      AND m.read_at IS NULL
    GROUP BY m.app_id, m.tester_uid
  ) sub;

  v_stats := public.get_tester_group_stats(p_group_id, v_caller);

  RETURN jsonb_build_object(
    'server_now', v_day_info.server_now,
    'server_date', v_day_info.server_date,
    'day_ends_at', v_day_info.day_ends_at,
    'group_day_number', v_day_info.group_day_number,
    'group', jsonb_build_object(
      'id', v_group.id,
      'public_group_id', v_group.public_id,
      'status', v_group.status,
      'capacity', v_group.capacity,
      'member_count', v_group.member_count,
      'apps_count', v_group.apps_count,
      'activated_at', v_group.activated_at,
      'started_at', v_group.started_at,
      'ends_at', v_group.ends_at,
      'cleanup_at', v_group.cleanup_at,
      'elapsed_days', public.calculate_group_elapsed_days(COALESCE(v_group.started_at, v_group.activated_at))
    ),
    'links_unlocked', (v_group.status IN ('active', 'completed')),
    'apps', v_apps,
    'tasks', v_tasks,
    'my_proofs', v_my_proofs,
    'incoming_proofs', v_incoming_proofs,
    'unread_chat', v_unread_chat,
    'stats', v_stats
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_group_workspace_state(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_group_workspace_state(uuid) TO anon, authenticated;

-- ============================================================================
-- SECTION 3: REPLICA IDENTITY FULL & Realtime Publication Idempotent Hardening
-- Ensures filtered Realtime UPDATE/DELETE payloads include group_id/app_id.
-- ============================================================================

DO $$
DECLARE
  v_table text;
  v_group_tables text[] := ARRAY[
    'test_groups',
    'group_members',
    'group_apps',
    'group_app_tasks',
    'group_daily_proofs',
    'group_private_messages'
  ];
  v_required_realtime_tables text[] := ARRAY[
    'test_groups',
    'group_members',
    'group_apps',
    'group_app_tasks',
    'group_daily_proofs',
    'group_private_messages',
    'cards',
    'exchange_requests',
    'shared_sessions',
    'daily_proofs',
    'reviews',
    'notifications',
    'users'
  ];
BEGIN
  FOREACH v_table IN ARRAY v_group_tables LOOP
    IF to_regclass(format('public.%I', v_table)) IS NOT NULL THEN
      EXECUTE format('ALTER TABLE public.%I REPLICA IDENTITY FULL', v_table);
    END IF;
  END LOOP;

  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    FOREACH v_table IN ARRAY v_required_realtime_tables LOOP
      IF to_regclass(format('public.%I', v_table)) IS NOT NULL THEN
        IF NOT EXISTS (
          SELECT 1
          FROM pg_publication_tables
          WHERE pubname = 'supabase_realtime'
            AND schemaname = 'public'
            AND tablename = v_table
        ) THEN
          EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', v_table);
        END IF;
      END IF;
    END LOOP;
  END IF;
END $$;

NOTIFY pgrst, 'reload schema';
