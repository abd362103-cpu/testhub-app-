-- ============================================================================
-- TestHub Migration 005: Group Icons Preview, Owner Edit/Delete in Waiting Groups,
-- Target Waiting Group Re-Verification & Realtime Group Apps Sync
-- ============================================================================
-- Safe, additive, idempotent PostgreSQL migration.
-- Preserves:
--   - Fixed 15-app capacity per group
--   - 14-day testing lifecycle + Day-15 cleanup
--   - All existing groups, cards, users, reviews, proofs, and notifications
--   - Firebase UID (TEXT) authentication + strict RLS isolation
-- ============================================================================

-- ============================================================================
-- SECTION 1: Upgrade Public Group Apps Preview & Waiting Group Summary RPCs
-- (Returns real icon URLs, app names, owner names & owner_uid for waiting,
--  active, and completed groups — ZERO private URLs or user emails leaked.)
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
  created_at timestamptz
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
    ga.created_at
  FROM public.group_apps ga
  JOIN public.test_groups tg ON tg.id = ga.group_id
  LEFT JOIN public.cards c ON c.id = ga.app_id
  LEFT JOIN public.users u ON u.id = ga.owner_uid
  WHERE tg.status IN ('waiting', 'active', 'completed')
  ORDER BY ga.group_id, ga.created_at ASC, ga.id ASC;
$$;

REVOKE ALL ON FUNCTION public.get_public_group_apps_preview() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_group_apps_preview() TO anon, authenticated;

DROP FUNCTION IF EXISTS public.get_public_waiting_group_summary();

CREATE OR REPLACE FUNCTION public.get_public_waiting_group_summary()
RETURNS TABLE (
  group_id uuid,
  public_group_id text,
  status text,
  capacity integer,
  member_count integer,
  apps_count integer
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT
    g.id AS group_id,
    g.public_id AS public_group_id,
    g.status,
    g.capacity,
    g.member_count,
    g.apps_count
  FROM public.test_groups g
  WHERE g.status = 'waiting'
  ORDER BY g.created_at ASC, g.id ASC
  LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_public_waiting_group_summary() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_waiting_group_summary() TO anon, authenticated;

-- ============================================================================
-- SECTION 2: Update get_group_workspace_state to Include Waiting Group App Previews
-- (While waiting: returns all registered apps' safe preview fields, keeping
--  peer Google Group / Opt-in / Play Store URLs strictly NULL until active;
--  owner always sees their own app's links so they can edit while waiting.)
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
        'is_own_app', (ga.owner_uid = v_caller)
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
        'is_own_app', (ga.owner_uid = v_caller)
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

-- ============================================================================
-- SECTION 3: Lifecycle Guard Blocking Direct Mutation of Active/Completed Cards
-- ============================================================================

CREATE OR REPLACE FUNCTION public.trg_cards_guard_group_lifecycle()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_group_status text;
BEGIN
  IF COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
     OR public.is_app_admin() THEN
    RETURN NEW;
  END IF;

  IF NEW.app_name IS DISTINCT FROM OLD.app_name
     OR NEW.app_icon_url IS DISTINCT FROM OLD.app_icon_url
     OR NEW.group_url IS DISTINCT FROM OLD.group_url
     OR NEW.opt_in_url IS DISTINCT FROM OLD.opt_in_url
     OR NEW.play_store_url IS DISTINCT FROM OLD.play_store_url THEN
    SELECT tg.status INTO v_group_status
    FROM public.group_members gm
    JOIN public.test_groups tg ON tg.id = gm.group_id
    WHERE gm.app_id = OLD.id
    LIMIT 1;

    IF v_group_status IS NOT NULL AND v_group_status <> 'waiting' THEN
      RAISE EXCEPTION 'Forbidden: application details cannot be modified once its test group becomes %', v_group_status;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_cards_guard_group_lifecycle ON public.cards;
CREATE TRIGGER trg_cards_guard_group_lifecycle
  BEFORE UPDATE ON public.cards
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_cards_guard_group_lifecycle();

-- ============================================================================
-- SECTION 4: Owner-Only Edit & Delete Atomic RPCs (Strictly Allowed in 'waiting')
-- ============================================================================

CREATE OR REPLACE FUNCTION public.update_waiting_group_app_atomic(
  p_app_id text,
  p_app_name text,
  p_app_icon_url text,
  p_google_group_url text,
  p_web_opt_in_url text,
  p_play_store_url text,
  p_package_name text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_card public.cards%ROWTYPE;
  v_member public.group_members%ROWTYPE;
  v_group public.test_groups%ROWTYPE;
  v_fp record;
  v_clean_app_id text := trim(COALESCE(p_app_id, ''));
  v_clean_name text := trim(COALESCE(p_app_name, ''));
  v_clean_icon text := trim(COALESCE(p_app_icon_url, ''));
  v_clean_group_url text := trim(COALESCE(p_google_group_url, ''));
  v_clean_optin_url text := trim(COALESCE(p_web_opt_in_url, ''));
  v_clean_play_url text := trim(COALESCE(p_play_store_url, ''));
  v_prev_icon text;
  v_updated_card public.cards%ROWTYPE;
  v_updated_group_app public.group_apps%ROWTYPE;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: restricted or banned accounts cannot edit applications';
  END IF;

  IF v_clean_app_id = '' THEN
    RAISE EXCEPTION 'Application ID is required';
  END IF;

  IF v_clean_name = '' THEN
    RAISE EXCEPTION 'App name is required';
  END IF;

  IF v_clean_icon = '' OR v_clean_icon ~* '^data:' OR v_clean_icon ~* '^blob:' THEN
    RAISE EXCEPTION 'Forbidden: app icon must be a persisted storage/HTTPS URL';
  END IF;

  IF v_clean_group_url !~* '^https?://' OR v_clean_optin_url !~* '^https?://' OR v_clean_play_url !~* '^https?://' THEN
    RAISE EXCEPTION 'Valid HTTP/HTTPS Google Group, Web Opt-in, and Play Store URLs are required';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('dev_queue_' || v_caller));

  SELECT * INTO v_card
  FROM public.cards c
  WHERE c.id = v_clean_app_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Application % not found', v_clean_app_id;
  END IF;

  IF v_card.owner_id IS DISTINCT FROM v_caller THEN
    RAISE EXCEPTION 'Forbidden: only the application owner can edit this entry';
  END IF;

  SELECT gm.* INTO v_member
  FROM public.group_members gm
  WHERE gm.app_id = v_card.id
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND OR v_member.firebase_uid IS DISTINCT FROM v_caller THEN
    RAISE EXCEPTION 'Forbidden: group membership record not found for owner';
  END IF;

  SELECT tg.* INTO v_group
  FROM public.test_groups tg
  WHERE tg.id = v_member.group_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Group not found for application %', v_card.id;
  END IF;

  IF v_group.status <> 'waiting' THEN
    RAISE EXCEPTION 'Forbidden: application can only be edited while group is waiting (current status: %)', v_group.status;
  END IF;

  SELECT * INTO v_fp
  FROM public.compute_app_fingerprint(
    v_clean_group_url,
    v_clean_optin_url,
    v_clean_play_url,
    p_package_name
  );

  IF EXISTS (
    SELECT 1
    FROM public.app_fingerprints af
    WHERE af.id <> v_member.fingerprint_id
      AND (
        af.app_fingerprint = v_fp.app_fingerprint
        OR af.play_store_url_hash = v_fp.play_store_url_hash
        OR af.web_opt_in_url_hash = v_fp.web_opt_in_url_hash
        OR (
          v_fp.package_name <> ''
          AND af.package_name IS NOT NULL
          AND LOWER(trim(af.package_name)) = LOWER(trim(v_fp.package_name))
        )
      )
  ) THEN
    RAISE EXCEPTION 'Duplicate application: this application (or its Play/Opt-in URL or package) is already registered';
  END IF;

  v_prev_icon := v_card.app_icon_url;

  UPDATE public.app_fingerprints
  SET package_name = NULLIF(v_fp.package_name, ''),
      google_group_url_hash = v_fp.google_group_url_hash,
      web_opt_in_url_hash = v_fp.web_opt_in_url_hash,
      play_store_url_hash = v_fp.play_store_url_hash,
      app_fingerprint = v_fp.app_fingerprint,
      updated_at = now()
  WHERE id = v_member.fingerprint_id
    AND firebase_uid = v_caller;

  UPDATE public.cards
  SET app_name = v_clean_name,
      app_icon_url = v_clean_icon,
      group_url = v_clean_group_url,
      opt_in_url = v_clean_optin_url,
      play_store_url = v_clean_play_url
  WHERE id = v_card.id
    AND owner_id = v_caller
  RETURNING * INTO v_updated_card;

  UPDATE public.group_apps
  SET app_name = v_clean_name,
      app_icon_url = v_clean_icon,
      package_name = v_fp.package_name,
      google_group_url = public.normalize_app_url(v_clean_group_url, 'google_group'),
      web_opt_in_url = public.normalize_app_url(v_clean_optin_url, 'web_opt_in'),
      play_store_url = public.normalize_app_url(v_clean_play_url, 'play_store'),
      updated_at = now()
  WHERE group_id = v_group.id
    AND app_id = v_card.id
    AND owner_uid = v_caller
  RETURNING * INTO v_updated_group_app;

  RETURN jsonb_build_object(
    'card', to_jsonb(v_updated_card),
    'group_app', to_jsonb(v_updated_group_app),
    'previous_icon_url', COALESCE(v_prev_icon, ''),
    'group_id', v_group.id,
    'public_group_id', v_group.public_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.update_waiting_group_app_atomic(text, text, text, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_waiting_group_app_atomic(text, text, text, text, text, text, text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.delete_waiting_group_app_atomic(
  p_app_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_clean_app_id text := trim(COALESCE(p_app_id, ''));
  v_card public.cards%ROWTYPE;
  v_member public.group_members%ROWTYPE;
  v_group public.test_groups%ROWTYPE;
  v_updated_group public.test_groups%ROWTYPE;
  v_remaining_count integer := 0;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: restricted or banned accounts cannot delete applications';
  END IF;

  IF v_clean_app_id = '' THEN
    RAISE EXCEPTION 'Application ID is required';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('dev_queue_' || v_caller));

  SELECT * INTO v_card
  FROM public.cards c
  WHERE c.id = v_clean_app_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Application % not found', v_clean_app_id;
  END IF;

  IF v_card.owner_id IS DISTINCT FROM v_caller THEN
    RAISE EXCEPTION 'Forbidden: only the application owner can delete this entry';
  END IF;

  SELECT gm.* INTO v_member
  FROM public.group_members gm
  WHERE gm.app_id = v_card.id
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND OR v_member.firebase_uid IS DISTINCT FROM v_caller THEN
    RAISE EXCEPTION 'Forbidden: group membership record not found for owner';
  END IF;

  SELECT tg.* INTO v_group
  FROM public.test_groups tg
  WHERE tg.id = v_member.group_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Group not found for application %', v_card.id;
  END IF;

  IF v_group.status <> 'waiting' THEN
    RAISE EXCEPTION 'Forbidden: application can only be deleted while group is waiting (current status: %)', v_group.status;
  END IF;

  -- Strictly scoped deletion inside the single waiting group only
  DELETE FROM public.group_apps
  WHERE group_id = v_group.id
    AND app_id = v_card.id
    AND owner_uid = v_caller;

  DELETE FROM public.group_members
  WHERE id = v_member.id
    AND group_id = v_group.id
    AND firebase_uid = v_caller
    AND app_id = v_card.id;

  DELETE FROM public.app_fingerprints
  WHERE id = v_member.fingerprint_id
    AND firebase_uid = v_caller;

  -- Clean up any legacy card-scoped records tied strictly to this deleted app
  DELETE FROM public.exchange_requests
  WHERE card_id = v_card.id OR tester_card_id = v_card.id;

  DELETE FROM public.shared_sessions
  WHERE card_id = v_card.id OR card_id_a = v_card.id OR card_id_b = v_card.id;

  DELETE FROM public.daily_proofs
  WHERE card_id = v_card.id;

  DELETE FROM public.reviews
  WHERE card_id = v_card.id OR target_card_id = v_card.id;

  DELETE FROM public.cards
  WHERE id = v_card.id
    AND owner_id = v_caller;

  SELECT COUNT(*)::integer INTO v_remaining_count
  FROM public.group_members gm2
  WHERE gm2.group_id = v_group.id;

  UPDATE public.test_groups
  SET member_count = v_remaining_count,
      apps_count = v_remaining_count
  WHERE id = v_group.id
  RETURNING * INTO v_updated_group;

  RETURN jsonb_build_object(
    'deleted', true,
    'app_id', v_card.id,
    'previous_icon_url', COALESCE(v_card.app_icon_url, ''),
    'group_id', v_updated_group.id,
    'public_group_id', v_updated_group.public_id,
    'status', v_updated_group.status,
    'member_count', v_updated_group.member_count,
    'apps_count', v_updated_group.apps_count
  );
END;
$$;

REVOKE ALL ON FUNCTION public.delete_waiting_group_app_atomic(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.delete_waiting_group_app_atomic(text) TO anon, authenticated;

-- ============================================================================
-- SECTION 5: Re-Verify Target Waiting Group Safely on Submit
-- (If user clicks "إنشاء اختبار جديد" inside an open waiting group, re-verify
--  under FOR UPDATE lock; if it filled/activated concurrently, automatically
--  route to the current open waiting group or create a fresh one — NEVER
--  insert a 16th member into a full group.)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.join_test_group_atomic(
  p_group_id uuid DEFAULT NULL,
  p_app_id text DEFAULT NULL,
  p_app_name text DEFAULT NULL,
  p_package_name text DEFAULT NULL,
  p_google_group_url text DEFAULT NULL,
  p_web_opt_in_url text DEFAULT NULL,
  p_play_store_url text DEFAULT NULL,
  p_app_icon_url text DEFAULT NULL
)
RETURNS TABLE (
  group_id uuid,
  public_id text,
  member_id uuid,
  group_status text,
  member_count integer,
  apps_count integer,
  activated boolean,
  started_at timestamptz,
  ends_at timestamptz,
  cleanup_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_card public.cards%ROWTYPE;
  v_group public.test_groups%ROWTYPE;
  v_existing record;
  v_fp record;
  v_fp_id uuid;
  v_member_id uuid;
  v_app_name text;
  v_app_icon text;
  v_group_url text;
  v_opt_in_url text;
  v_play_url text;
  v_new_count integer;
  v_activated boolean := false;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  IF p_app_id IS NULL OR trim(p_app_id) = '' THEN
    RAISE EXCEPTION 'App ID is required';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('dev_queue_' || v_caller));

  SELECT * INTO v_card
  FROM public.cards c
  WHERE c.id = trim(p_app_id);

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Application % not found', p_app_id;
  END IF;

  IF v_card.owner_id IS DISTINCT FROM v_caller THEN
    RAISE EXCEPTION 'Forbidden: you can only submit an application that you own';
  END IF;

  IF COALESCE(v_card.is_suspended, false) = true THEN
    RAISE EXCEPTION 'Forbidden: suspended applications cannot join a test group';
  END IF;

  SELECT gm.id AS member_id, gm.group_id, gm.app_id, tg.public_id, tg.status,
         tg.member_count, tg.apps_count, tg.started_at, tg.ends_at, tg.cleanup_at
  INTO v_existing
  FROM public.group_members gm
  JOIN public.test_groups tg ON tg.id = gm.group_id
  WHERE gm.firebase_uid = v_caller
    AND gm.app_id = v_card.id
  LIMIT 1;

  IF FOUND THEN
    RETURN QUERY
    SELECT
      v_existing.group_id,
      v_existing.public_id,
      v_existing.member_id,
      v_existing.status,
      v_existing.member_count,
      v_existing.apps_count,
      (v_existing.status = 'active'),
      v_existing.started_at,
      v_existing.ends_at,
      v_existing.cleanup_at;
    RETURN;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.group_members gm
    JOIN public.test_groups tg ON tg.id = gm.group_id
    WHERE gm.firebase_uid = v_caller
      AND tg.status IN ('waiting', 'active')
  ) THEN
    RAISE EXCEPTION 'Forbidden: developer already has an active or waiting application in a test group (only 1 app is allowed)';
  END IF;

  v_app_name   := COALESCE(NULLIF(trim(v_card.app_name), ''), NULLIF(trim(p_app_name), ''), 'TestHub App');
  v_app_icon   := COALESCE(NULLIF(trim(v_card.app_icon_url), ''), NULLIF(trim(p_app_icon_url), ''), '');
  v_group_url  := COALESCE(NULLIF(trim(v_card.group_url), ''), NULLIF(trim(p_google_group_url), ''), '');
  v_opt_in_url := COALESCE(NULLIF(trim(v_card.opt_in_url), ''), NULLIF(trim(p_web_opt_in_url), ''), '');
  v_play_url   := COALESCE(NULLIF(trim(v_card.play_store_url), ''), NULLIF(trim(p_play_store_url), ''), '');

  IF v_group_url !~* '^https?://' OR v_opt_in_url !~* '^https?://' OR v_play_url !~* '^https?://' THEN
    RAISE EXCEPTION 'Valid HTTP/HTTPS Google Group, Web Opt-in, and Play Store URLs are required';
  END IF;

  SELECT * INTO v_fp
  FROM public.compute_app_fingerprint(
    v_group_url,
    v_opt_in_url,
    v_play_url,
    p_package_name
  );

  IF EXISTS (
    SELECT 1
    FROM public.app_fingerprints af
    WHERE af.app_fingerprint = v_fp.app_fingerprint
       OR af.play_store_url_hash = v_fp.play_store_url_hash
       OR af.web_opt_in_url_hash = v_fp.web_opt_in_url_hash
       OR (
         v_fp.package_name <> ''
         AND af.package_name IS NOT NULL
         AND LOWER(trim(af.package_name)) = LOWER(trim(v_fp.package_name))
       )
  ) THEN
    RAISE EXCEPTION 'Duplicate application: this application (or its Play/Opt-in URL or package) is already registered in a test group';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('testhub_waiting_group_queue'));

  -- If UI passed an open waiting group hint, verify under FOR UPDATE it is still waiting & < 15.
  -- If it filled or activated concurrently, fall back seamlessly to the active waiting group or create a new one.
  IF p_group_id IS NOT NULL THEN
    SELECT tg.* INTO v_group
    FROM public.test_groups tg
    WHERE tg.id = p_group_id
      AND tg.status = 'waiting'
      AND tg.member_count < 15
    FOR UPDATE;
  END IF;

  IF v_group.id IS NULL THEN
    SELECT tg.* INTO v_group
    FROM public.test_groups tg
    WHERE tg.status = 'waiting'
      AND tg.member_count < 15
    ORDER BY tg.created_at ASC, tg.id ASC
    LIMIT 1
    FOR UPDATE;
  END IF;

  IF v_group.id IS NULL THEN
    INSERT INTO public.test_groups (status, capacity, member_count, apps_count, created_by)
    VALUES ('waiting', 15, 0, 0, NULL)
    ON CONFLICT DO NOTHING;

    SELECT tg.* INTO v_group
    FROM public.test_groups tg
    WHERE tg.status = 'waiting'
      AND tg.member_count < 15
    ORDER BY tg.created_at ASC, tg.id ASC
    LIMIT 1
    FOR UPDATE;
  END IF;

  IF v_group.id IS NULL OR v_group.status <> 'waiting' OR v_group.member_count >= 15 THEN
    RAISE EXCEPTION 'No open waiting group slot available; please retry';
  END IF;

  SELECT COUNT(*)::integer INTO v_new_count
  FROM public.group_members gm
  WHERE gm.group_id = v_group.id;

  IF v_new_count >= 15 THEN
    RAISE EXCEPTION 'Group % is already full (15/15)', v_group.id;
  END IF;

  UPDATE public.cards
  SET is_group_only = true
  WHERE id = v_card.id;

  INSERT INTO public.app_fingerprints (
    firebase_uid,
    app_id,
    package_name,
    google_group_url_hash,
    web_opt_in_url_hash,
    play_store_url_hash,
    app_fingerprint
  )
  VALUES (
    v_caller,
    v_card.id,
    NULLIF(v_fp.package_name, ''),
    v_fp.google_group_url_hash,
    v_fp.web_opt_in_url_hash,
    v_fp.play_store_url_hash,
    v_fp.app_fingerprint
  )
  RETURNING id INTO v_fp_id;

  INSERT INTO public.group_members (
    group_id,
    firebase_uid,
    app_id,
    fingerprint_id
  )
  VALUES (
    v_group.id,
    v_caller,
    v_card.id,
    v_fp_id
  )
  RETURNING id INTO v_member_id;

  INSERT INTO public.group_apps (
    group_id,
    member_id,
    owner_uid,
    app_id,
    app_name,
    app_icon_url,
    package_name,
    google_group_url,
    web_opt_in_url,
    play_store_url
  )
  VALUES (
    v_group.id,
    v_member_id,
    v_caller,
    v_card.id,
    v_app_name,
    v_app_icon,
    v_fp.package_name,
    public.normalize_app_url(v_group_url, 'google_group'),
    public.normalize_app_url(v_opt_in_url, 'web_opt_in'),
    public.normalize_app_url(v_play_url, 'play_store')
  );

  v_new_count := v_new_count + 1;

  UPDATE public.test_groups
  SET member_count = v_new_count,
      apps_count = v_new_count
  WHERE id = v_group.id
  RETURNING * INTO v_group;

  IF v_new_count = 15 THEN
    v_group := public.activate_test_group_internal(v_group.id);
    v_activated := true;
  END IF;

  RETURN QUERY
  SELECT
    v_group.id,
    v_group.public_id,
    v_member_id,
    v_group.status,
    v_group.member_count,
    v_group.apps_count,
    v_activated,
    v_group.started_at,
    v_group.ends_at,
    v_group.cleanup_at;
END;
$$;

REVOKE ALL ON FUNCTION public.join_test_group_atomic(uuid, text, text, text, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.join_test_group_atomic(uuid, text, text, text, text, text, text, text) TO anon, authenticated;

-- Upgrade create_card_and_assign_group_atomic to accept optional p_target_group_id
DROP FUNCTION IF EXISTS public.create_card_and_assign_group_atomic(text, text, text, text, text, text, text, text);
DROP FUNCTION IF EXISTS public.create_card_and_assign_group_atomic(text, text, text, text, text, text, text, text, uuid);

CREATE OR REPLACE FUNCTION public.create_card_and_assign_group_atomic(
  p_card_id text,
  p_local_code text DEFAULT NULL,
  p_app_name text DEFAULT NULL,
  p_app_icon_url text DEFAULT NULL,
  p_google_group_url text DEFAULT NULL,
  p_web_opt_in_url text DEFAULT NULL,
  p_play_store_url text DEFAULT NULL,
  p_package_name text DEFAULT NULL,
  p_target_group_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_user record;
  v_existing_card public.cards%ROWTYPE;
  v_existing_member record;
  v_created_card public.cards%ROWTYPE;
  v_join_res record;
  v_clean_card_id text;
  v_clean_app_name text;
  v_clean_icon text;
  v_clean_group_url text;
  v_clean_optin_url text;
  v_clean_play_url text;
  v_fp record;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: restricted or banned accounts cannot publish applications';
  END IF;

  v_clean_card_id := NULLIF(trim(COALESCE(p_card_id, '')), '');
  IF v_clean_card_id IS NULL THEN
    v_clean_card_id := 'card_' || replace(gen_random_uuid()::text, '-', '');
  END IF;

  v_clean_app_name := NULLIF(trim(COALESCE(p_app_name, '')), '');
  IF v_clean_app_name IS NULL THEN
    RAISE EXCEPTION 'App name is required';
  END IF;

  v_clean_icon := COALESCE(NULLIF(trim(COALESCE(p_app_icon_url, '')), ''), '');
  IF v_clean_icon ~* '^data:' OR v_clean_icon ~* '^blob:' THEN
    RAISE EXCEPTION 'Forbidden: app icon must be a persisted storage/HTTPS URL';
  END IF;

  v_clean_group_url := trim(COALESCE(p_google_group_url, ''));
  v_clean_optin_url := trim(COALESCE(p_web_opt_in_url, ''));
  v_clean_play_url  := trim(COALESCE(p_play_store_url, ''));

  IF v_clean_group_url !~* '^https?://' OR v_clean_optin_url !~* '^https?://' OR v_clean_play_url !~* '^https?://' THEN
    RAISE EXCEPTION 'Valid HTTP/HTTPS Google Group, Web Opt-in, and Play Store URLs are required';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('dev_queue_' || v_caller));

  SELECT * INTO v_existing_card
  FROM public.cards c
  WHERE c.id = v_clean_card_id;

  IF FOUND THEN
    IF v_existing_card.owner_id IS DISTINCT FROM v_caller THEN
      RAISE EXCEPTION 'Forbidden: card ID belongs to another developer';
    END IF;

    SELECT gm.group_id, tg.public_id, tg.status, tg.member_count, tg.apps_count,
           tg.started_at, tg.ends_at
    INTO v_existing_member
    FROM public.group_members gm
    JOIN public.test_groups tg ON tg.id = gm.group_id
    WHERE gm.app_id = v_existing_card.id
      AND gm.firebase_uid = v_caller
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'card', to_jsonb(v_existing_card),
        'group', jsonb_build_object(
          'group_id', v_existing_member.group_id,
          'public_group_id', v_existing_member.public_id,
          'group_status', v_existing_member.status,
          'capacity', 15,
          'member_count', v_existing_member.member_count,
          'apps_count', v_existing_member.apps_count,
          'activated', (v_existing_member.status = 'active'),
          'started_at', v_existing_member.started_at,
          'ends_at', v_existing_member.ends_at
        )
      );
    END IF;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.group_members gm
    JOIN public.test_groups tg ON tg.id = gm.group_id
    WHERE gm.firebase_uid = v_caller
      AND tg.status IN ('waiting', 'active')
  ) THEN
    RAISE EXCEPTION 'Forbidden: you already have an application in a waiting or active group (only 1 app per developer is allowed)';
  END IF;

  SELECT * INTO v_fp
  FROM public.compute_app_fingerprint(
    v_clean_group_url,
    v_clean_optin_url,
    v_clean_play_url,
    p_package_name
  );

  IF EXISTS (
    SELECT 1
    FROM public.app_fingerprints af
    WHERE af.app_fingerprint = v_fp.app_fingerprint
       OR af.play_store_url_hash = v_fp.play_store_url_hash
       OR af.web_opt_in_url_hash = v_fp.web_opt_in_url_hash
       OR (
         v_fp.package_name <> ''
         AND af.package_name IS NOT NULL
         AND LOWER(trim(af.package_name)) = LOWER(trim(v_fp.package_name))
       )
  ) THEN
    RAISE EXCEPTION 'Duplicate application: this application (or its Play/Opt-in URL or package) is already registered in a test group';
  END IF;

  SELECT u.name, u.avatar_url
  INTO v_user
  FROM public.users u
  WHERE u.id = v_caller;

  IF NOT FOUND THEN
    INSERT INTO public.users (id, email, name, avatar_url, is_email_verified)
    VALUES (
      v_caller,
      COALESCE(auth.jwt() ->> 'email', ''),
      COALESCE(NULLIF(trim(COALESCE(auth.jwt() ->> 'name', '')), ''), 'مطور TestHub'),
      '',
      COALESCE((auth.jwt() ->> 'email_verified')::boolean, false)
    )
    ON CONFLICT (id) DO NOTHING;

    SELECT u.name, u.avatar_url
    INTO v_user
    FROM public.users u
    WHERE u.id = v_caller;
  END IF;

  INSERT INTO public.cards (
    id,
    local_code,
    local_url,
    shareable_url,
    owner_id,
    owner_name,
    owner_avatar,
    app_icon_url,
    app_name,
    required_testers_count,
    joined_testers_count,
    group_url,
    opt_in_url,
    play_store_url,
    is_paused,
    is_pinned,
    is_suspended,
    is_group_only,
    created_at
  )
  VALUES (
    v_clean_card_id,
    NULLIF(trim(COALESCE(p_local_code, '')), ''),
    NULL,
    NULL,
    v_caller,
    COALESCE(NULLIF(trim(COALESCE(v_user.name, '')), ''), 'مطور TestHub'),
    COALESCE(v_user.avatar_url, ''),
    v_clean_icon,
    v_clean_app_name,
    15,
    0,
    v_clean_group_url,
    v_clean_optin_url,
    v_clean_play_url,
    false,
    false,
    false,
    true,
    now()
  )
  RETURNING * INTO v_created_card;

  SELECT * INTO v_join_res
  FROM public.join_test_group_atomic(
    p_group_id := p_target_group_id,
    p_app_id := v_created_card.id,
    p_app_name := v_created_card.app_name,
    p_package_name := v_fp.package_name,
    p_google_group_url := v_created_card.group_url,
    p_web_opt_in_url := v_created_card.opt_in_url,
    p_play_store_url := v_created_card.play_store_url,
    p_app_icon_url := v_created_card.app_icon_url
  );

  RETURN jsonb_build_object(
    'card', to_jsonb(v_created_card),
    'group', jsonb_build_object(
      'group_id', v_join_res.group_id,
      'public_group_id', v_join_res.public_id,
      'group_status', v_join_res.group_status,
      'capacity', 15,
      'member_count', v_join_res.member_count,
      'apps_count', v_join_res.apps_count,
      'activated', v_join_res.activated,
      'started_at', v_join_res.started_at,
      'ends_at', v_join_res.ends_at
    )
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.create_card_and_assign_group_atomic(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_target_group_id uuid := NULL;
BEGIN
  IF NULLIF(trim(COALESCE(p_payload->>'p_target_group_id', '')), '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    v_target_group_id := (trim(p_payload->>'p_target_group_id'))::uuid;
  END IF;

  RETURN public.create_card_and_assign_group_atomic(
    p_payload->>'p_card_id',
    p_payload->>'p_local_code',
    p_payload->>'p_app_name',
    p_payload->>'p_app_icon_url',
    p_payload->>'p_google_group_url',
    p_payload->>'p_web_opt_in_url',
    p_payload->>'p_play_store_url',
    p_payload->>'p_package_name',
    v_target_group_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_card_and_assign_group_atomic(text, text, text, text, text, text, text, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_card_and_assign_group_atomic(text, text, text, text, text, text, text, text, uuid) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.create_card_and_assign_group_atomic(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_card_and_assign_group_atomic(jsonb) TO anon, authenticated;

-- ============================================================================
-- SECTION 6: Ensure group_apps Is Enrolled in Realtime Publication
-- ============================================================================

DO $$
DECLARE
  tbl text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    FOREACH tbl IN ARRAY ARRAY[
      'test_groups',
      'group_members',
      'group_apps'
    ] LOOP
      IF NOT EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = tbl
      ) THEN
        EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', tbl);
      END IF;
    END LOOP;
  END IF;
END $$;

NOTIFY pgrst, 'reload schema';
