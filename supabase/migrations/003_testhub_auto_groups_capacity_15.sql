-- ============================================================================
-- TestHub Phase 3 Migration: Automatic Group Assignment & Fixed Capacity (15)
-- Non-destructive, additive, idempotent PostgreSQL migration.
-- ============================================================================
-- Core Guarantees:
--   1. Fixed capacity = 15 developers/apps per group (enforced on server/DB).
--   2. Manual waiting group creation by normal users is completely disabled.
--   3. Exactly ONE open 'waiting' group exists at any time via partial unique
--      index + advisory lock + automatic seed + auto-creation upon activation.
--   4. Creating an app card and assigning it to the open waiting group runs
--      inside a SINGLE atomic transaction (zero orphan cards, zero empty seats).
--   5. Developer limit: max 1 app in active/waiting groups + zero duplicate apps.
--   6. Concurrency-safe queueing at member #15 / #16 boundary.
-- ============================================================================

-- ============================================================================
-- SECTION 1: Enforce Fixed Capacity (15) on public.cards & Direct Insert Guard
-- ============================================================================

-- Non-destructive safety: guarantee all expected columns exist on public.cards
-- even if an earlier audit migration was partially applied or skipped.
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS local_code text;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS local_url text;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS shareable_url text;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS owner_id text;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS owner_name text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS owner_avatar text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS app_icon_url text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS app_name text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS required_testers_count integer NOT NULL DEFAULT 15;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS joined_testers_count integer NOT NULL DEFAULT 0;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS testing_days_count integer NOT NULL DEFAULT 0;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS testing_start_date timestamptz;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS day14_notified boolean NOT NULL DEFAULT false;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS group_url text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS opt_in_url text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS play_store_url text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS is_paused boolean NOT NULL DEFAULT false;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS is_pinned boolean NOT NULL DEFAULT false;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS is_suspended boolean NOT NULL DEFAULT false;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS is_group_only boolean NOT NULL DEFAULT false;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

-- Ensure any legacy camelCase columns on public.cards never reject snake_case inserts
DO $$
DECLARE
  legacy_col text;
BEGIN
  FOREACH legacy_col IN ARRAY ARRAY[
    'localCode', 'localUrl', 'shareableUrl', 'ownerId', 'ownerName', 'ownerAvatar',
    'appIcon', 'appName', 'requiredTestersCount', 'joinedTestersCount', 'testingDaysCount',
    'testingStartDate', 'day14Notified', 'groupUrl', 'webOptInUrl', 'downloadUrl',
    'isPaused', 'createdAt'
  ] LOOP
    IF EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public'
        AND table_name = 'cards'
        AND column_name = legacy_col
        AND is_nullable = 'NO'
    ) THEN
      EXECUTE format('ALTER TABLE public.cards ALTER COLUMN %I DROP NOT NULL', legacy_col);
    END IF;
  END LOOP;
END $$;

-- Normalize existing group-only cards or invalid defaults safely without deleting rows
UPDATE public.cards
SET required_testers_count = 15
WHERE COALESCE(is_group_only, false) = true
  AND required_testers_count IS DISTINCT FROM 15;

CREATE OR REPLACE FUNCTION public.trg_cards_enforce_fixed_15()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.required_testers_count := 15;
    IF COALESCE(current_setting('testhub.internal_call', true), '') <> 'on'
       AND NOT public.is_app_admin() THEN
      RAISE EXCEPTION 'Forbidden: new app cards must be created via create_card_and_assign_group_atomic';
    END IF;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.required_testers_count IS DISTINCT FROM OLD.required_testers_count THEN
      NEW.required_testers_count := COALESCE(OLD.required_testers_count, 15);
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_cards_enforce_fixed_15 ON public.cards;
CREATE TRIGGER trg_cards_enforce_fixed_15
  BEFORE INSERT OR UPDATE ON public.cards
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_cards_enforce_fixed_15();

-- Harden direct INSERT policy on public.cards (blocks bypassing automatic group assignment)
DROP POLICY IF EXISTS cards_insert_owner ON public.cards;
CREATE POLICY cards_insert_owner ON public.cards
  FOR INSERT WITH CHECK (
    public.is_app_admin()
    OR (
      COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
      AND owner_id = public.firebase_uid()
      AND public.is_user_active_account()
    )
  );

-- ============================================================================
-- SECTION 2: Enforce Single Open Waiting Group & Seed Initial Waiting Group
-- ============================================================================

-- Consolidate ONLY empty redundant waiting groups safely (never deletes non-empty groups)
DELETE FROM public.test_groups wg
WHERE wg.status = 'waiting'
  AND wg.member_count = 0
  AND NOT EXISTS (
    SELECT 1 FROM public.group_members gm WHERE gm.group_id = wg.id
  )
  AND (
    EXISTS (
      SELECT 1 FROM public.test_groups wg2
      WHERE wg2.status = 'waiting' AND wg2.member_count > 0
    )
    OR wg.id <> (
      SELECT wg3.id
      FROM public.test_groups wg3
      WHERE wg3.status = 'waiting'
      ORDER BY wg3.created_at ASC, wg3.id ASC
      LIMIT 1
    )
  );

-- Enforce at most ONE open waiting group globally at all times
CREATE UNIQUE INDEX IF NOT EXISTS uq_test_groups_single_waiting
  ON public.test_groups ((status))
  WHERE status = 'waiting';

-- Seed the initial open waiting group if none currently exists
INSERT INTO public.test_groups (status, capacity, member_count, apps_count, created_by)
SELECT 'waiting', 15, 0, 0, NULL
WHERE NOT EXISTS (
  SELECT 1 FROM public.test_groups WHERE status = 'waiting'
);

-- ============================================================================
-- SECTION 3: Lock Down Manual Waiting Group Creation
-- ============================================================================

CREATE OR REPLACE FUNCTION public.create_waiting_test_group()
RETURNS TABLE (
  id uuid,
  public_id text,
  status text,
  capacity integer,
  member_count integer,
  apps_count integer,
  created_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_created public.test_groups%ROWTYPE;
BEGIN
  IF NOT public.is_app_admin()
     AND COALESCE(current_setting('testhub.internal_call', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Forbidden: manual group creation is disabled; groups are managed automatically by the server';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('testhub_waiting_group_queue'));

  INSERT INTO public.test_groups (
    status,
    capacity,
    member_count,
    apps_count,
    created_by
  )
  VALUES (
    'waiting',
    15,
    0,
    0,
    NULL
  )
  ON CONFLICT DO NOTHING;

  SELECT * INTO v_created
  FROM public.test_groups tg
  WHERE tg.status = 'waiting'
  ORDER BY tg.created_at ASC, tg.id ASC
  LIMIT 1;

  RETURN QUERY
  SELECT
    v_created.id,
    v_created.public_id,
    v_created.status,
    v_created.capacity,
    v_created.member_count,
    v_created.apps_count,
    v_created.created_at;
END;
$$;

REVOKE ALL ON FUNCTION public.create_waiting_test_group() FROM PUBLIC, anon, authenticated;

-- ============================================================================
-- SECTION 4: Harden Internal Activation + Auto-Creation of Next Waiting Group
-- ============================================================================

CREATE OR REPLACE FUNCTION public.activate_test_group_internal(p_group_id uuid)
RETURNS public.test_groups
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_group public.test_groups%ROWTYPE;
  v_member_count integer;
  v_apps_count integer;
  v_now timestamptz := now();
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  SELECT * INTO v_group
  FROM public.test_groups
  WHERE id = p_group_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Test group % not found', p_group_id;
  END IF;

  -- Idempotency: already activated/completed group is never activated twice
  IF v_group.status <> 'waiting' THEN
    RETURN v_group;
  END IF;

  SELECT COUNT(*)::integer, COUNT(DISTINCT gm.app_id)::integer
  INTO v_member_count, v_apps_count
  FROM public.group_members gm
  WHERE gm.group_id = p_group_id;

  IF v_member_count <> 15 OR v_apps_count <> 15 THEN
    RAISE EXCEPTION 'Cannot activate group % with % members and % apps (requires exactly 15)',
      p_group_id, v_member_count, v_apps_count;
  END IF;

  -- Activate atomically with unified server timestamps (14 days test + Day 15 cleanup)
  UPDATE public.test_groups
  SET status = 'active',
      capacity = 15,
      member_count = 15,
      apps_count = 15,
      activated_at = v_now,
      started_at = v_now,
      ends_at = v_now + interval '14 days',
      cleanup_at = v_now + interval '15 days'
  WHERE id = p_group_id
    AND status = 'waiting'
  RETURNING * INTO v_group;

  -- Generate 14 peer testing tasks per member (15 * 14 = 210 tasks, never self-app)
  INSERT INTO public.group_app_tasks (
    group_id,
    app_owner_uid,
    tester_uid,
    app_id,
    google_group_joined,
    web_opt_in_completed,
    app_download_verified,
    status
  )
  SELECT
    p_group_id,
    owner_m.firebase_uid AS app_owner_uid,
    tester_m.firebase_uid AS tester_uid,
    owner_m.app_id,
    false,
    false,
    false,
    'pending'
  FROM public.group_members tester_m
  JOIN public.group_members owner_m
    ON owner_m.group_id = tester_m.group_id
   AND owner_m.firebase_uid <> tester_m.firebase_uid
  WHERE tester_m.group_id = p_group_id
  ON CONFLICT (group_id, tester_uid, app_id) DO NOTHING;

  -- Automatically provision the next single empty waiting group under queue lock
  PERFORM pg_advisory_xact_lock(hashtext('testhub_waiting_group_queue'));
  INSERT INTO public.test_groups (status, capacity, member_count, apps_count, created_by)
  VALUES ('waiting', 15, 0, 0, NULL)
  ON CONFLICT DO NOTHING;

  RETURN v_group;
END;
$$;

REVOKE ALL ON FUNCTION public.activate_test_group_internal(uuid) FROM PUBLIC, anon, authenticated;

-- ============================================================================
-- SECTION 5: Harden join_test_group_atomic (Automatic Queue Only)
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

  -- Strictly forbid normal users from manually specifying or picking a group
  IF p_group_id IS NOT NULL AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: manual group selection is disabled; assignment is automatic';
  END IF;

  IF p_app_id IS NULL OR trim(p_app_id) = '' THEN
    RAISE EXCEPTION 'App ID is required';
  END IF;

  -- Consistent lock order: developer lock -> global queue lock -> row lock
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

  -- Idempotent return if this exact app is already assigned by this developer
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

  -- Strict 1-app-per-developer rule across active/waiting groups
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

  -- Lock global waiting queue & select the single open waiting group (or auto-provision)
  PERFORM pg_advisory_xact_lock(hashtext('testhub_waiting_group_queue'));

  IF p_group_id IS NOT NULL AND public.is_app_admin() THEN
    SELECT * INTO v_group
    FROM public.test_groups tg
    WHERE tg.id = p_group_id
    FOR UPDATE;
    IF NOT FOUND OR v_group.status <> 'waiting' OR v_group.member_count >= 15 THEN
      RAISE EXCEPTION 'Admin target group % is not open for joining', p_group_id;
    END IF;
  ELSE
    SELECT tg.* INTO v_group
    FROM public.test_groups tg
    WHERE tg.status = 'waiting'
      AND tg.member_count < 15
    ORDER BY tg.created_at ASC, tg.id ASC
    LIMIT 1
    FOR UPDATE;

    IF NOT FOUND THEN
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

  -- Ensure card reflects fixed group capacity 15 & group privacy isolation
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

-- ============================================================================
-- SECTION 6: Unified Atomic RPC — Create App Card + Auto-Assign Waiting Group
-- ============================================================================

CREATE OR REPLACE FUNCTION public.create_card_and_assign_group_atomic(
  p_card_id text,
  p_local_code text DEFAULT NULL,
  p_app_name text DEFAULT NULL,
  p_app_icon_url text DEFAULT NULL,
  p_google_group_url text DEFAULT NULL,
  p_web_opt_in_url text DEFAULT NULL,
  p_play_store_url text DEFAULT NULL,
  p_package_name text DEFAULT NULL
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

  -- 1. Verify authenticated, active Firebase account
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: restricted or banned accounts cannot publish applications';
  END IF;

  -- 2. Validate required payload (NEVER accepts tester count or manual group ID)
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

  -- 3. Serialize per-developer requests first (same lock order as join_test_group_atomic)
  PERFORM pg_advisory_xact_lock(hashtext('dev_queue_' || v_caller));

  -- 4. Idempotent retry check for same p_card_id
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

  -- 5. Enforce 1-app-per-developer rule BEFORE inserting card (prevents bypass cards)
  IF EXISTS (
    SELECT 1
    FROM public.group_members gm
    JOIN public.test_groups tg ON tg.id = gm.group_id
    WHERE gm.firebase_uid = v_caller
      AND tg.status IN ('waiting', 'active')
  ) THEN
    RAISE EXCEPTION 'Forbidden: you already have an application in a waiting or active group (only 1 app per developer is allowed)';
  END IF;

  -- 6. Pre-check canonical fingerprint BEFORE inserting card (prevents duplicate apps)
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

  -- 7. Fetch or backfill authoritative developer profile from public.users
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

  -- 8. Insert card with server-fixed capacity = 15 and private group isolation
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

  -- 9. Atomically assign to current waiting group in the SAME transaction
  SELECT * INTO v_join_res
  FROM public.join_test_group_atomic(
    p_group_id := NULL,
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

-- JSONB Payload Overload for PostgREST robustness across client versions
CREATE OR REPLACE FUNCTION public.create_card_and_assign_group_atomic(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  RETURN public.create_card_and_assign_group_atomic(
    p_payload->>'p_card_id',
    p_payload->>'p_local_code',
    p_payload->>'p_app_name',
    p_payload->>'p_app_icon_url',
    p_payload->>'p_google_group_url',
    p_payload->>'p_web_opt_in_url',
    p_payload->>'p_play_store_url',
    p_payload->>'p_package_name'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_card_and_assign_group_atomic(text, text, text, text, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_card_and_assign_group_atomic(text, text, text, text, text, text, text, text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.create_card_and_assign_group_atomic(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_card_and_assign_group_atomic(jsonb) TO anon, authenticated;

-- ============================================================================
-- SECTION 7: Safe Aggregate Public Waiting Group Summary (No Peer/App Leak)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_public_waiting_group_summary()
RETURNS TABLE (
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

-- Reload PostgREST schema cache immediately so new/updated RPC signatures take effect
NOTIFY pgrst, 'reload schema';