-- ============================================================================
-- TestHub Migration 015: Admin Multi-App Enrollment in Current Waiting Group
-- ============================================================================
-- Scope (Strict, Additive, Non-Destructive):
--   - Grants verified platform admins (public.is_app_admin() = true AND
--     public.users.is_admin = true) the ability to submit more than one
--     distinct application into the current open 'waiting' group so it can
--     reach its fixed 15-app capacity.
--   - Preserves ALL existing restrictions for normal developers:
--       * Strictly 1 app across waiting/active groups per non-admin developer
--       * Strictly 1 app slot per group per non-admin developer
--   - Preserves:
--       * Fixed capacity = 15, single open waiting group lifecycle
--       * App uniqueness/anti-duplication ledger (app_fingerprints)
--       * Task distribution mechanism (no self-app tasks, 1 task per peer app)
--       * Existing groups, cards, users, proofs, messages, and notifications
-- ============================================================================

-- ============================================================================
-- SECTION 1: Relax Per-User-Per-Group Unique Constraints & Composite (group, uid)
-- Foreign Keys While Keeping All (group_id, app_id) & (member_id) FKs Intact
-- ============================================================================

DO $$
BEGIN
  IF to_regclass('public.group_apps') IS NOT NULL THEN
    ALTER TABLE public.group_apps DROP CONSTRAINT IF EXISTS fk_group_apps_member_owner;
    ALTER TABLE public.group_apps DROP CONSTRAINT IF EXISTS uq_group_apps_group_owner;
  END IF;

  IF to_regclass('public.group_app_tasks') IS NOT NULL THEN
    ALTER TABLE public.group_app_tasks DROP CONSTRAINT IF EXISTS fk_group_app_tasks_tester_member;
    ALTER TABLE public.group_app_tasks DROP CONSTRAINT IF EXISTS fk_group_app_tasks_owner_member;
  END IF;

  IF to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    ALTER TABLE public.group_daily_proofs DROP CONSTRAINT IF EXISTS fk_group_daily_proofs_tester_member;
    ALTER TABLE public.group_daily_proofs DROP CONSTRAINT IF EXISTS fk_group_daily_proofs_owner_member;
  END IF;

  IF to_regclass('public.group_private_messages') IS NOT NULL THEN
    ALTER TABLE public.group_private_messages DROP CONSTRAINT IF EXISTS fk_group_private_messages_tester_member;
    ALTER TABLE public.group_private_messages DROP CONSTRAINT IF EXISTS fk_group_private_messages_owner_member;
  END IF;

  IF to_regclass('public.group_members') IS NOT NULL THEN
    ALTER TABLE public.group_members DROP CONSTRAINT IF EXISTS uq_group_members_group_uid;
  END IF;
END $$;

-- Non-unique lookup indexes replacing the dropped unique constraints for query performance
CREATE INDEX IF NOT EXISTS idx_group_members_group_uid
  ON public.group_members (group_id, firebase_uid);

CREATE INDEX IF NOT EXISTS idx_group_apps_group_owner
  ON public.group_apps (group_id, owner_uid);

-- ============================================================================
-- SECTION 2: DB-Level Triggers Enforcing Single-App Rule for Normal Users &
-- Multi-App Allowance Strictly for Verified Active Admins + Relational Integrity
-- ============================================================================

CREATE OR REPLACE FUNCTION public.trg_group_members_before_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_group public.test_groups%ROWTYPE;
  v_current_count integer;
  v_target_is_admin boolean := false;
  v_allow_multi boolean := false;
BEGIN
  SELECT * INTO v_group
  FROM public.test_groups
  WHERE id = NEW.group_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Target test group % does not exist', NEW.group_id;
  END IF;

  IF v_group.status <> 'waiting' THEN
    RAISE EXCEPTION 'Cannot add member to group % because its status is %', NEW.group_id, v_group.status;
  END IF;

  SELECT COUNT(*)::integer INTO v_current_count
  FROM public.group_members
  WHERE group_id = NEW.group_id;

  IF v_current_count >= 15 OR v_group.member_count >= 15 THEN
    RAISE EXCEPTION 'Group % is already at maximum capacity (15/15)', NEW.group_id;
  END IF;

  -- Authoritative DB-side admin check: target user must be active is_admin = true
  -- AND if invoked in a client session, the authenticated Firebase caller must match and be admin.
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = NEW.firebase_uid
      AND u.is_admin = true
      AND COALESCE(u.is_banned, false) = false
      AND COALESCE(u.is_restricted, false) = false
  ) INTO v_target_is_admin;

  v_allow_multi := v_target_is_admin
    AND (v_caller IS NULL OR (public.is_app_admin() AND NEW.firebase_uid = v_caller));

  IF NOT v_allow_multi THEN
    IF EXISTS (
      SELECT 1
      FROM public.group_members gm
      JOIN public.test_groups tg ON tg.id = gm.group_id
      WHERE gm.firebase_uid = NEW.firebase_uid
        AND (gm.group_id = NEW.group_id OR tg.status IN ('waiting', 'active'))
    ) THEN
      RAISE EXCEPTION 'Forbidden: developer already has an active or waiting application in a test group (only 1 app is allowed)';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_group_members_before_insert ON public.group_members;
CREATE TRIGGER trg_group_members_before_insert
  BEFORE INSERT ON public.group_members
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_group_members_before_insert();

-- Enforce relational consistency & non-admin 1-app limit directly on public.group_apps
CREATE OR REPLACE FUNCTION public.trg_group_apps_before_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_target_is_admin boolean := false;
  v_allow_multi boolean := false;
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM public.group_members gm
    WHERE gm.id = NEW.member_id
      AND gm.group_id = NEW.group_id
      AND gm.firebase_uid = NEW.owner_uid
      AND gm.app_id = NEW.app_id
  ) THEN
    RAISE EXCEPTION 'Integrity violation: group_apps entry must reference a matching group_members row';
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = NEW.owner_uid
      AND u.is_admin = true
      AND COALESCE(u.is_banned, false) = false
      AND COALESCE(u.is_restricted, false) = false
  ) INTO v_target_is_admin;

  v_allow_multi := v_target_is_admin
    AND (v_caller IS NULL OR (public.is_app_admin() AND NEW.owner_uid = v_caller));

  IF NOT v_allow_multi THEN
    IF EXISTS (
      SELECT 1
      FROM public.group_apps ga
      WHERE ga.group_id = NEW.group_id
        AND ga.owner_uid = NEW.owner_uid
    ) THEN
      RAISE EXCEPTION 'Forbidden: only 1 application per developer is allowed in group %', NEW.group_id;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_group_apps_before_insert ON public.group_apps;
CREATE TRIGGER trg_group_apps_before_insert
  BEFORE INSERT ON public.group_apps
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_group_apps_before_insert();

-- Enforce tester/owner group membership integrity on child tables (replaces dropped composite FKs)
CREATE OR REPLACE FUNCTION public.trg_group_member_uid_integrity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM public.group_members gm
    WHERE gm.group_id = NEW.group_id
      AND gm.firebase_uid = NEW.tester_uid
  ) THEN
    RAISE EXCEPTION 'Integrity violation: tester % is not a member of group %', NEW.tester_uid, NEW.group_id;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.group_members gm
    WHERE gm.group_id = NEW.group_id
      AND gm.app_id = NEW.app_id
      AND gm.firebase_uid = NEW.app_owner_uid
  ) THEN
    RAISE EXCEPTION 'Integrity violation: app_owner_uid % does not own app % in group %', NEW.app_owner_uid, NEW.app_id, NEW.group_id;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_group_app_tasks_member_integrity ON public.group_app_tasks;
CREATE TRIGGER trg_group_app_tasks_member_integrity
  BEFORE INSERT OR UPDATE OF group_id, tester_uid, app_owner_uid, app_id ON public.group_app_tasks
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_group_member_uid_integrity();

DROP TRIGGER IF EXISTS trg_group_daily_proofs_member_integrity ON public.group_daily_proofs;
CREATE TRIGGER trg_group_daily_proofs_member_integrity
  BEFORE INSERT OR UPDATE OF group_id, tester_uid, app_owner_uid, app_id ON public.group_daily_proofs
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_group_member_uid_integrity();

DO $$
BEGIN
  IF to_regclass('public.group_private_messages') IS NOT NULL THEN
    DROP TRIGGER IF EXISTS trg_group_private_messages_member_integrity ON public.group_private_messages;
    CREATE TRIGGER trg_group_private_messages_member_integrity
      BEFORE INSERT OR UPDATE OF group_id, tester_uid, app_owner_uid, app_id ON public.group_private_messages
      FOR EACH ROW
      EXECUTE FUNCTION public.trg_group_member_uid_integrity();
  END IF;
END $$;

-- Preserve full cascade cleanup when a member has NO remaining rows in group_members for that group
CREATE OR REPLACE FUNCTION public.trg_group_members_after_delete_cleanup()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM public.group_members gm
    WHERE gm.group_id = OLD.group_id
      AND gm.firebase_uid = OLD.firebase_uid
  ) THEN
    IF to_regclass('public.group_private_messages') IS NOT NULL THEN
      DELETE FROM public.group_private_messages
      WHERE group_id = OLD.group_id
        AND (tester_uid = OLD.firebase_uid OR app_owner_uid = OLD.firebase_uid);
    END IF;

    IF to_regclass('public.group_daily_proofs') IS NOT NULL THEN
      DELETE FROM public.group_daily_proofs
      WHERE group_id = OLD.group_id
        AND (tester_uid = OLD.firebase_uid OR app_owner_uid = OLD.firebase_uid);
    END IF;

    IF to_regclass('public.group_app_tasks') IS NOT NULL THEN
      DELETE FROM public.group_app_tasks
      WHERE group_id = OLD.group_id
        AND (tester_uid = OLD.firebase_uid OR app_owner_uid = OLD.firebase_uid);
    END IF;
  END IF;

  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_group_members_after_delete_cleanup ON public.group_members;
CREATE TRIGGER trg_group_members_after_delete_cleanup
  AFTER DELETE ON public.group_members
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_group_members_after_delete_cleanup();

-- ============================================================================
-- SECTION 3: Upgrade join_test_group_atomic & create_card_and_assign_group_atomic
-- Allow Admins ONLY to Add Multiple Distinct Apps to Waiting Group (Up to 15)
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
  v_is_admin boolean := public.is_app_admin();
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

  -- Idempotency for the exact same app_id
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

  -- Strict 1-app-per-developer rule for non-admins; admins may add multiple distinct apps
  IF NOT v_is_admin AND EXISTS (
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

  -- Anti-duplication check per application (kept strict for everyone, including admins)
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
  v_is_admin boolean := public.is_app_admin();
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

  -- Strict 1-app-per-developer rule for non-admins; admins may add multiple distinct apps
  IF NOT v_is_admin AND EXISTS (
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

REVOKE ALL ON FUNCTION public.create_card_and_assign_group_atomic(text, text, text, text, text, text, text, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_card_and_assign_group_atomic(text, text, text, text, text, text, text, text, uuid) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.create_card_and_assign_group_atomic(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_card_and_assign_group_atomic(jsonb) TO anon, authenticated;

-- ============================================================================
-- SECTION 4: Deduplicate get_my_test_groups() by Group ID
-- Ensures an admin holding multiple apps in the same group sees 1 group entry.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_my_test_groups()
RETURNS TABLE (
  group_id uuid,
  public_group_id text,
  status text,
  member_count integer,
  apps_count integer,
  elapsed_days integer,
  started_at timestamptz,
  ends_at timestamptz,
  my_app_id text,
  joined_at timestamptz
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT
    dedup.group_id,
    dedup.public_group_id,
    dedup.status,
    dedup.member_count,
    dedup.apps_count,
    dedup.elapsed_days,
    dedup.started_at,
    dedup.ends_at,
    dedup.my_app_id,
    dedup.joined_at
  FROM (
    SELECT DISTINCT ON (g.id)
      g.id AS group_id,
      g.public_id AS public_group_id,
      g.status,
      g.member_count,
      g.apps_count,
      public.calculate_group_elapsed_days(COALESCE(g.started_at, g.activated_at)) AS elapsed_days,
      g.started_at,
      g.ends_at,
      gm.app_id AS my_app_id,
      gm.joined_at
    FROM public.group_members gm
    JOIN public.test_groups g ON g.id = gm.group_id
    WHERE gm.firebase_uid = public.firebase_uid()
      AND public.firebase_uid() IS NOT NULL
      AND public.is_user_active_account()
    ORDER BY g.id, gm.joined_at DESC, gm.id DESC
  ) dedup
  ORDER BY dedup.joined_at DESC;
$$;

REVOKE ALL ON FUNCTION public.get_my_test_groups() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_my_test_groups() TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
