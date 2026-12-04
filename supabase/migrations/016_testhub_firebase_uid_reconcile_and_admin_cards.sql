-- ============================================================================
-- TestHub Migration 016: Verified Firebase UID Reconciliation & Admin Cards RPC
-- ============================================================================
-- Safe, additive, idempotent PostgreSQL migration.
-- Fixes two production issues after Firebase project migration:
--   1. Reconciles legacy public.users & child rows (cards, group_members,
--      group_apps, group_app_tasks, group_daily_proofs, notifications, etc.)
--      from an older Firebase UID to the active verified JWT UID strictly when
--      auth.jwt() confirms email_verified = true AND matching verified email.
--   2. Exposes group_id in get_public_active_groups() and provides
--      admin_get_all_cards() RPC for authorized platform admins & manage_cards
--      staff so AdminDashboardModal never gets stuck at 0 applications.
-- ============================================================================

-- ============================================================================
-- SECTION 1: Allow Controlled Identity Re-Parenting Only Under Internal
-- Verification Flag (testhub.internal_uid_migration = 'on')
-- ============================================================================

CREATE OR REPLACE FUNCTION public.trg_group_app_tasks_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_has_verified_proof boolean := false;
  v_is_uid_migration boolean := (COALESCE(current_setting('testhub.internal_uid_migration', true), '') = 'on');
BEGIN
  IF v_is_uid_migration THEN
    IF NEW.group_id IS DISTINCT FROM OLD.group_id
       OR NEW.app_id IS DISTINCT FROM OLD.app_id THEN
      RAISE EXCEPTION 'Task identity fields are immutable';
    END IF;
    NEW.updated_at := now();
    RETURN NEW;
  END IF;

  IF NEW.group_id IS DISTINCT FROM OLD.group_id
     OR NEW.app_owner_uid IS DISTINCT FROM OLD.app_owner_uid
     OR NEW.tester_uid IS DISTINCT FROM OLD.tester_uid
     OR NEW.app_id IS DISTINCT FROM OLD.app_id THEN
    RAISE EXCEPTION 'Task identity fields are immutable';
  END IF;

  IF (NEW.app_download_verified = true AND OLD.app_download_verified = false)
     OR (NEW.status = 'completed' AND OLD.status <> 'completed') THEN
    IF COALESCE(current_setting('testhub.internal_task_verify', true), '') <> 'on'
       AND NOT public.is_app_admin() THEN
      SELECT EXISTS (
        SELECT 1
        FROM public.group_daily_proofs p
        WHERE p.group_id = NEW.group_id
          AND p.tester_uid = NEW.tester_uid
          AND p.app_id = NEW.app_id
          AND p.verification_status = 'verified'
      ) INTO v_has_verified_proof;

      IF NOT (NEW.google_group_joined AND NEW.web_opt_in_completed AND v_has_verified_proof) THEN
        RAISE EXCEPTION 'Forbidden: task completion requires server-verified proof and all mandatory steps';
      END IF;
    END IF;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.trg_group_daily_proofs_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_now timestamptz := now();
  v_is_proof_rpc boolean := (COALESCE(current_setting('testhub.internal_proof_rpc', true), '') = 'on');
  v_is_internal_call boolean := (COALESCE(current_setting('testhub.internal_call', true), '') = 'on');
  v_is_uid_migration boolean := (COALESCE(current_setting('testhub.internal_uid_migration', true), '') = 'on');
  v_valid_insert boolean := false;
  v_storage_exists boolean := false;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.tester_uid IS NULL OR NEW.app_owner_uid IS NULL OR NEW.tester_uid = NEW.app_owner_uid THEN
      RAISE EXCEPTION 'Forbidden: valid distinct tester_uid and app_owner_uid are required';
    END IF;

    IF COALESCE(current_setting('testhub.internal_proof_verify', true), '') <> 'on' THEN
      IF NEW.verification_status IS DISTINCT FROM 'pending'
         OR NEW.verified_at IS NOT NULL
         OR NEW.rejection_reason IS NOT NULL
         OR NEW.credited_at IS NOT NULL
         OR NEW.reviewed_at IS NOT NULL
         OR NEW.reviewed_by IS NOT NULL
         OR NEW.late_review_status IS NOT NULL
         OR NEW.late_review_reason IS NOT NULL
         OR NEW.late_reviewed_at IS NOT NULL
         OR NEW.late_reviewed_by IS NOT NULL THEN
        RAISE EXCEPTION 'Forbidden: new proof records cannot be pre-verified, pre-reviewed, or credited by client';
      END IF;
    END IF;

    IF NOT v_is_proof_rpc THEN
      IF NOT v_is_internal_call THEN
        IF v_caller IS NULL OR NEW.tester_uid IS DISTINCT FROM v_caller THEN
          RAISE EXCEPTION 'Forbidden: proof tester_uid must match verified Firebase UID';
        END IF;
        IF NOT public.is_user_active_account() THEN
          RAISE EXCEPTION 'Forbidden: account is restricted, banned, or not registered';
        END IF;
      END IF;

      SELECT EXISTS (
        SELECT 1
        FROM public.test_groups g
        JOIN public.group_members gm
          ON gm.group_id = g.id
         AND gm.firebase_uid = NEW.tester_uid
        JOIN public.group_apps ga
          ON ga.group_id = g.id
         AND ga.app_id = NEW.app_id
         AND ga.owner_uid = NEW.app_owner_uid
        JOIN public.group_app_tasks t
          ON t.group_id = g.id
         AND t.tester_uid = NEW.tester_uid
         AND t.app_id = NEW.app_id
         AND t.app_owner_uid = NEW.app_owner_uid
        WHERE g.id = NEW.group_id
          AND g.status = 'active'
          AND g.member_count = 15
          AND g.apps_count = 15
          AND g.activated_at IS NOT NULL
          AND g.started_at IS NOT NULL
          AND g.started_at = g.activated_at
          AND g.ends_at IS NOT NULL
          AND g.ends_at = (g.started_at + interval '14 days')
          AND g.cleanup_at IS NOT NULL
          AND g.cleanup_at = (g.started_at + interval '15 days')
          AND g.cleaned_at IS NULL
          AND v_now >= g.started_at
          AND v_now < g.ends_at
          AND v_now < g.cleanup_at
          AND t.google_group_joined = true
          AND t.web_opt_in_completed = true
      ) INTO v_valid_insert;

      IF NOT v_valid_insert THEN
        RAISE EXCEPTION 'Forbidden: proof submission requires an active 14-day group, valid membership, matching app owner, and completed Google Group + Web Opt-in steps';
      END IF;

      IF NEW.storage_path IS NULL
         OR trim(NEW.storage_path) = ''
         OR NEW.storage_path ~* '^(data:|blob:|https?://)'
         OR NEW.storage_path ~ '\.\.'
         OR split_part(NEW.storage_path, '/', 1) <> NEW.tester_uid
         OR split_part(NEW.storage_path, '/', 2) <> NEW.group_id::text THEN
        RAISE EXCEPTION 'Invalid storage_path: must reside under <tester_firebase_uid>/<group_id>/ folder';
      END IF;

      IF COALESCE(lower(trim(NEW.file_hash)), '') !~ '^[a-f0-9]{64}$' THEN
        RAISE EXCEPTION 'Invalid proof SHA-256 file_hash';
      END IF;
      NEW.file_hash := lower(trim(NEW.file_hash));

      SELECT EXISTS (
        SELECT 1
        FROM storage.objects o
        WHERE o.bucket_id = 'group-proofs'
          AND o.name = NEW.storage_path
      ) INTO v_storage_exists;

      IF NOT v_storage_exists THEN
        RAISE EXCEPTION 'Proof rejected: referenced file does not exist in private group-proofs storage bucket';
      END IF;

      NEW.public_url := NULL;
      NEW.proof_date := (v_now AT TIME ZONE 'UTC')::date;
      NEW.submitted_at := v_now;
      NEW.day_deadline_at := ((NEW.proof_date + 1)::timestamp AT TIME ZONE 'UTC');
      NEW.attempts_count := 1;
      NEW.current_attempt_id := NULL;
    ELSE
      NEW.proof_date := COALESCE(NEW.proof_date, (v_now AT TIME ZONE 'UTC')::date);
      NEW.submitted_at := COALESCE(NEW.submitted_at, v_now);
      NEW.day_deadline_at := COALESCE(
        NEW.day_deadline_at,
        ((NEW.proof_date + 1)::timestamp AT TIME ZONE 'UTC')
      );
    END IF;

  ELSIF TG_OP = 'UPDATE' THEN
    IF v_is_uid_migration THEN
      IF NEW.group_id IS DISTINCT FROM OLD.group_id
         OR NEW.app_id IS DISTINCT FROM OLD.app_id
         OR NEW.proof_date IS DISTINCT FROM OLD.proof_date THEN
        RAISE EXCEPTION 'Immutable proof identity fields cannot be modified';
      END IF;
      NEW.updated_at := v_now;
      RETURN NEW;
    END IF;

    IF NEW.group_id IS DISTINCT FROM OLD.group_id
       OR NEW.tester_uid IS DISTINCT FROM OLD.tester_uid
       OR NEW.app_owner_uid IS DISTINCT FROM OLD.app_owner_uid
       OR NEW.app_id IS DISTINCT FROM OLD.app_id
       OR NEW.proof_date IS DISTINCT FROM OLD.proof_date THEN
      RAISE EXCEPTION 'Immutable proof identity fields cannot be modified';
    END IF;

    IF OLD.verification_status = 'credited_pending' THEN
      IF NEW.verification_status IN ('rejected', 'pending') THEN
        RAISE EXCEPTION 'Forbidden: credited pending proof cannot be revoked or rejected';
      END IF;
      IF NEW.credited_at IS DISTINCT FROM OLD.credited_at THEN
        RAISE EXCEPTION 'Immutable credited_at timestamp cannot be changed';
      END IF;
    END IF;

    IF NEW.storage_path IS DISTINCT FROM OLD.storage_path
       OR NEW.file_hash IS DISTINCT FROM OLD.file_hash THEN
      IF COALESCE(current_setting('testhub.internal_proof_resubmit', true), '') <> 'on'
         OR OLD.verification_status <> 'rejected' THEN
        RAISE EXCEPTION 'Forbidden: proof image can only be replaced via server re-upload after rejection';
      END IF;

      IF NOT v_is_proof_rpc THEN
        IF split_part(NEW.storage_path, '/', 1) <> NEW.tester_uid
           OR split_part(NEW.storage_path, '/', 2) <> NEW.group_id::text THEN
          RAISE EXCEPTION 'Invalid re-upload storage_path: must reside under <tester_firebase_uid>/<group_id>/';
        END IF;

        SELECT EXISTS (
          SELECT 1
          FROM storage.objects o
          WHERE o.bucket_id = 'group-proofs'
            AND o.name = NEW.storage_path
        ) INTO v_storage_exists;

        IF NOT v_storage_exists THEN
          RAISE EXCEPTION 'Re-upload rejected: file does not exist in private group-proofs storage bucket';
        END IF;
      END IF;
    END IF;

    IF (NEW.verification_status IS DISTINCT FROM OLD.verification_status
        OR NEW.verified_at IS DISTINCT FROM OLD.verified_at
        OR NEW.credited_at IS DISTINCT FROM OLD.credited_at
        OR NEW.late_review_status IS DISTINCT FROM OLD.late_review_status)
       AND COALESCE(current_setting('testhub.internal_proof_verify', true), '') <> 'on'
       AND COALESCE(current_setting('testhub.internal_proof_resubmit', true), '') <> 'on'
       AND COALESCE(current_setting('testhub.internal_proof_credit', true), '') <> 'on'
       AND NOT public.is_app_admin() THEN
      RAISE EXCEPTION 'Forbidden: proof review or credit status can only be changed on server';
    END IF;
  END IF;

  NEW.updated_at := v_now;
  RETURN NEW;
END;
$$;

-- ============================================================================
-- SECTION 2: Server-Verified JWT Email -> Firebase UID Reconciliation RPC
-- ============================================================================

CREATE OR REPLACE FUNCTION public.reconcile_firebase_uid_by_verified_email()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_jwt_email text := lower(trim(COALESCE(auth.jwt() ->> 'email', '')));
  v_jwt_verified boolean := COALESCE((auth.jwt() ->> 'email_verified')::boolean, false);
  v_old_ids text[];
  v_caller_row public.users%ROWTYPE;
  v_caller_exists boolean := false;
  v_old_rec public.users%ROWTYPE;
  v_final_row public.users%ROWTYPE;
  v_merged_admin boolean := false;
  v_merged_banned boolean := false;
  v_merged_restricted boolean := false;
  v_min_created timestamptz;
  v_best_name text;
  v_best_avatar text;
  v_canonical_email text;
  v_has_verified_badge boolean := false;
  v_has_user_badges boolean := false;
  v_has_staff_role boolean := false;
  v_has_staff_perms boolean := false;
  v_legacy_badge boolean := false;
  v_legacy_badges jsonb;
  v_legacy_staff_role text;
  v_legacy_staff_perms jsonb;
BEGIN
  IF v_caller IS NULL OR trim(v_caller) = '' THEN
    RETURN NULL;
  END IF;

  IF NOT v_jwt_verified
     OR v_jwt_email = ''
     OR v_jwt_email = 'developer@testhub.local'
     OR v_jwt_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' THEN
    SELECT * INTO v_caller_row FROM public.users WHERE id = v_caller;
    IF FOUND THEN
      RETURN to_jsonb(v_caller_row);
    END IF;
    RETURN NULL;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('uid_reconcile_' || v_jwt_email));

  SELECT array_agg(u.id ORDER BY u.is_admin DESC, u.created_at ASC)
  INTO v_old_ids
  FROM public.users u
  WHERE lower(trim(u.email)) = v_jwt_email
    AND u.id <> v_caller;

  SELECT * INTO v_caller_row
  FROM public.users u
  WHERE u.id = v_caller;
  v_caller_exists := FOUND;

  IF v_old_ids IS NULL OR array_length(v_old_ids, 1) IS NULL THEN
    IF v_caller_exists THEN
      RETURN to_jsonb(v_caller_row);
    END IF;
    RETURN NULL;
  END IF;

  -- Activate internal re-parenting guards strictly inside this verified JWT transaction
  PERFORM set_config('testhub.internal_call', 'on', true);
  PERFORM set_config('testhub.internal_uid_migration', 'on', true);

  SELECT * INTO v_old_rec
  FROM public.users u
  WHERE u.id = ANY(v_old_ids)
  ORDER BY u.is_admin DESC, u.created_at ASC
  LIMIT 1;

  SELECT
    COALESCE(bool_or(u.is_admin), false),
    COALESCE(bool_or(u.is_banned), false),
    COALESCE(bool_or(u.is_restricted), false),
    MIN(u.created_at)
  INTO v_merged_admin, v_merged_banned, v_merged_restricted, v_min_created
  FROM public.users u
  WHERE u.id = v_caller OR u.id = ANY(v_old_ids);

  v_canonical_email := COALESCE(NULLIF(trim(v_old_rec.email), ''), v_jwt_email);
  v_best_name := COALESCE(
    NULLIF(NULLIF(trim(v_caller_row.name), ''), 'مطور TestHub'),
    NULLIF(NULLIF(trim(v_old_rec.name), ''), 'مطور TestHub'),
    NULLIF(trim(auth.jwt() ->> 'name'), ''),
    'مطور TestHub'
  );
  v_best_avatar := COALESCE(
    NULLIF(trim(v_caller_row.avatar_url), ''),
    NULLIF(trim(v_old_rec.avatar_url), ''),
    ''
  );

  -- Clear email on old user rows first so unique index idx_users_email_unique does not conflict
  UPDATE public.users
  SET email = '',
      updated_at = now()
  WHERE id = ANY(v_old_ids);

  IF v_caller_exists THEN
    UPDATE public.users
    SET email = COALESCE(NULLIF(trim(email), ''), v_canonical_email),
        name = v_best_name,
        avatar_url = v_best_avatar,
        is_email_verified = true,
        is_admin = v_merged_admin,
        is_banned = v_merged_banned,
        is_restricted = v_merged_restricted,
        created_at = COALESCE(v_min_created, created_at),
        updated_at = now()
    WHERE id = v_caller;

    -- Preserve optional governance columns when caller row already existed
    SELECT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'users' AND column_name = 'is_verified_badge'
    ) INTO v_has_verified_badge;
    SELECT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'users' AND column_name = 'user_badges'
    ) INTO v_has_user_badges;
    SELECT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'users' AND column_name = 'staff_role'
    ) INTO v_has_staff_role;
    SELECT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'users' AND column_name = 'staff_permissions'
    ) INTO v_has_staff_perms;

    IF v_has_verified_badge THEN
      SELECT COALESCE(bool_or((to_jsonb(u) ->> 'is_verified_badge')::boolean), false)
      INTO v_legacy_badge
      FROM public.users u
      WHERE u.id = v_caller OR u.id = ANY(v_old_ids);

      IF v_legacy_badge THEN
        EXECUTE 'UPDATE public.users SET is_verified_badge = true WHERE id = $1' USING v_caller;
      END IF;
    END IF;

    IF v_has_user_badges THEN
      SELECT to_jsonb(u) -> 'user_badges'
      INTO v_legacy_badges
      FROM public.users u
      WHERE u.id = ANY(v_old_ids)
        AND jsonb_typeof(to_jsonb(u) -> 'user_badges') = 'array'
        AND jsonb_array_length(to_jsonb(u) -> 'user_badges') > 0
      ORDER BY u.is_admin DESC, u.created_at ASC
      LIMIT 1;

      IF v_legacy_badges IS NOT NULL THEN
        EXECUTE 'UPDATE public.users SET user_badges = CASE WHEN COALESCE(array_length(user_badges, 1), 0) > 0 THEN user_badges ELSE COALESCE((SELECT array_agg(x) FROM jsonb_array_elements_text($2) AS t(x)), ''{}''::text[]) END WHERE id = $1'
        USING v_caller, v_legacy_badges;
      END IF;
    END IF;

    IF v_has_staff_role THEN
      SELECT NULLIF(NULLIF(trim(to_jsonb(u) ->> 'staff_role'), ''), 'user')
      INTO v_legacy_staff_role
      FROM public.users u
      WHERE u.id = ANY(v_old_ids)
        AND NULLIF(NULLIF(trim(to_jsonb(u) ->> 'staff_role'), ''), 'user') IS NOT NULL
      ORDER BY u.is_admin DESC, u.created_at ASC
      LIMIT 1;

      IF v_legacy_staff_role IS NOT NULL THEN
        EXECUTE 'UPDATE public.users SET staff_role = CASE WHEN COALESCE(NULLIF(trim(staff_role), ''''), ''user'') <> ''user'' THEN staff_role ELSE $2 END WHERE id = $1'
        USING v_caller, v_legacy_staff_role;
      END IF;
    END IF;

    IF v_has_staff_perms THEN
      SELECT to_jsonb(u) -> 'staff_permissions'
      INTO v_legacy_staff_perms
      FROM public.users u
      WHERE u.id = ANY(v_old_ids)
        AND jsonb_typeof(to_jsonb(u) -> 'staff_permissions') = 'object'
        AND (to_jsonb(u) -> 'staff_permissions') <> '{}'::jsonb
      ORDER BY u.is_admin DESC, u.created_at ASC
      LIMIT 1;

      IF v_legacy_staff_perms IS NOT NULL THEN
        EXECUTE 'UPDATE public.users SET staff_permissions = COALESCE(staff_permissions, ''{}''::jsonb) || $2 WHERE id = $1'
        USING v_caller, v_legacy_staff_perms;
      END IF;
    END IF;
  ELSE
    -- Insert canonical row preserving all extended columns dynamically from v_old_rec
    v_old_rec.id := v_caller;
    v_old_rec.email := v_canonical_email;
    v_old_rec.name := v_best_name;
    v_old_rec.avatar_url := v_best_avatar;
    v_old_rec.is_email_verified := true;
    v_old_rec.is_admin := v_merged_admin;
    v_old_rec.is_banned := v_merged_banned;
    v_old_rec.is_restricted := v_merged_restricted;
    v_old_rec.created_at := COALESCE(v_min_created, v_old_rec.created_at, now());
    v_old_rec.updated_at := now();

    INSERT INTO public.users
    SELECT (v_old_rec).*
    ON CONFLICT (id) DO NOTHING;
  END IF;

  -- Drop legacy composite FKs if a DB has not executed Migration 015 yet
  IF to_regclass('public.group_members') IS NOT NULL THEN
    -- group_members MUST be re-parented BEFORE tasks/proofs/messages due to trg_group_member_uid_integrity
    UPDATE public.group_members
    SET firebase_uid = v_caller
    WHERE firebase_uid = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.group_apps') IS NOT NULL THEN
    UPDATE public.group_apps
    SET owner_uid = v_caller
    WHERE owner_uid = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.app_fingerprints') IS NOT NULL THEN
    UPDATE public.app_fingerprints
    SET firebase_uid = v_caller
    WHERE firebase_uid = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.cards') IS NOT NULL THEN
    UPDATE public.cards
    SET owner_id = v_caller
    WHERE owner_id = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.test_groups') IS NOT NULL THEN
    UPDATE public.test_groups
    SET created_by = v_caller
    WHERE created_by = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.group_app_tasks') IS NOT NULL THEN
    -- Prevent self-testing violation if user joined both old & new UIDs in the same group
    DELETE FROM public.group_app_tasks t
    WHERE (t.tester_uid = ANY(v_old_ids) AND (t.app_owner_uid = v_caller OR t.app_owner_uid = ANY(v_old_ids)))
       OR (t.tester_uid = v_caller AND t.app_owner_uid = ANY(v_old_ids));

    DELETE FROM public.group_app_tasks t
    WHERE t.tester_uid = ANY(v_old_ids)
      AND EXISTS (
        SELECT 1
        FROM public.group_app_tasks existing_t
        WHERE existing_t.group_id = t.group_id
          AND existing_t.tester_uid = v_caller
          AND existing_t.app_id = t.app_id
      );

    UPDATE public.group_app_tasks
    SET tester_uid = v_caller
    WHERE tester_uid = ANY(v_old_ids);

    UPDATE public.group_app_tasks
    SET app_owner_uid = v_caller
    WHERE app_owner_uid = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    DELETE FROM public.group_daily_proofs p
    WHERE (p.tester_uid = ANY(v_old_ids) AND (p.app_owner_uid = v_caller OR p.app_owner_uid = ANY(v_old_ids)))
       OR (p.tester_uid = v_caller AND p.app_owner_uid = ANY(v_old_ids));

    DELETE FROM public.group_daily_proofs p
    WHERE p.tester_uid = ANY(v_old_ids)
      AND EXISTS (
        SELECT 1
        FROM public.group_daily_proofs existing_p
        WHERE existing_p.group_id = p.group_id
          AND existing_p.tester_uid = v_caller
          AND existing_p.app_id = p.app_id
          AND existing_p.proof_date = p.proof_date
      );

    UPDATE public.group_daily_proofs
    SET tester_uid = v_caller
    WHERE tester_uid = ANY(v_old_ids);

    UPDATE public.group_daily_proofs
    SET app_owner_uid = v_caller
    WHERE app_owner_uid = ANY(v_old_ids);

    UPDATE public.group_daily_proofs
    SET reviewed_by = v_caller
    WHERE reviewed_by = ANY(v_old_ids);

    IF EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'group_daily_proofs' AND column_name = 'late_reviewed_by'
    ) THEN
      UPDATE public.group_daily_proofs
      SET late_reviewed_by = v_caller
      WHERE late_reviewed_by = ANY(v_old_ids);
    END IF;
  END IF;

  IF to_regclass('public.group_daily_proof_attempts') IS NOT NULL THEN
    DELETE FROM public.group_daily_proof_attempts a
    WHERE (a.tester_uid = ANY(v_old_ids) AND (a.app_owner_uid = v_caller OR a.app_owner_uid = ANY(v_old_ids)))
       OR (a.tester_uid = v_caller AND a.app_owner_uid = ANY(v_old_ids));

    UPDATE public.group_daily_proof_attempts
    SET tester_uid = v_caller
    WHERE tester_uid = ANY(v_old_ids);

    UPDATE public.group_daily_proof_attempts
    SET app_owner_uid = v_caller
    WHERE app_owner_uid = ANY(v_old_ids);

    UPDATE public.group_daily_proof_attempts
    SET reviewed_by = v_caller
    WHERE reviewed_by = ANY(v_old_ids);

    UPDATE public.group_daily_proof_attempts
    SET late_reviewed_by = v_caller
    WHERE late_reviewed_by = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.group_private_messages') IS NOT NULL THEN
    DELETE FROM public.group_private_messages m
    WHERE (m.tester_uid = ANY(v_old_ids) AND (m.app_owner_uid = v_caller OR m.app_owner_uid = ANY(v_old_ids)))
       OR (m.tester_uid = v_caller AND m.app_owner_uid = ANY(v_old_ids));

    UPDATE public.group_private_messages
    SET tester_uid = v_caller
    WHERE tester_uid = ANY(v_old_ids);

    UPDATE public.group_private_messages
    SET app_owner_uid = v_caller
    WHERE app_owner_uid = ANY(v_old_ids);

    UPDATE public.group_private_messages
    SET sender_uid = v_caller
    WHERE sender_uid = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.notifications') IS NOT NULL THEN
    UPDATE public.notifications
    SET user_id = v_caller
    WHERE user_id = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.reviews') IS NOT NULL THEN
    UPDATE public.reviews
    SET reviewer_id = v_caller
    WHERE reviewer_id = ANY(v_old_ids);

    UPDATE public.reviews
    SET reviewed_user_id = v_caller
    WHERE reviewed_user_id = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.exchange_requests') IS NOT NULL THEN
    UPDATE public.exchange_requests
    SET owner_id = v_caller
    WHERE owner_id = ANY(v_old_ids);

    UPDATE public.exchange_requests
    SET tester_id = v_caller
    WHERE tester_id = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.shared_sessions') IS NOT NULL THEN
    UPDATE public.shared_sessions
    SET dev_a_id = v_caller
    WHERE dev_a_id = ANY(v_old_ids);

    UPDATE public.shared_sessions
    SET dev_b_id = v_caller
    WHERE dev_b_id = ANY(v_old_ids);
  END IF;

  IF to_regclass('public.daily_proofs') IS NOT NULL THEN
    UPDATE public.daily_proofs
    SET tester_id = v_caller
    WHERE tester_id = ANY(v_old_ids);
  END IF;

  DELETE FROM public.users
  WHERE id = ANY(v_old_ids);

  SELECT * INTO v_final_row
  FROM public.users
  WHERE id = v_caller;

  RETURN to_jsonb(v_final_row);
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_firebase_uid_by_verified_email() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reconcile_firebase_uid_by_verified_email() TO anon, authenticated;

-- ============================================================================
-- SECTION 3: Expose group_id in Public Active Groups Preview RPC
-- ============================================================================

DROP FUNCTION IF EXISTS public.get_public_active_groups();

CREATE OR REPLACE FUNCTION public.get_public_active_groups()
RETURNS TABLE (
  group_id uuid,
  public_group_id text,
  apps_count integer,
  elapsed_days integer,
  status text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT
    g.id AS group_id,
    g.public_id AS public_group_id,
    g.apps_count,
    public.calculate_group_elapsed_days(COALESCE(g.started_at, g.activated_at)) AS elapsed_days,
    g.status
  FROM public.test_groups g
  WHERE g.status = 'active'
    AND g.member_count = 15
    AND g.activated_at IS NOT NULL
  ORDER BY g.activated_at DESC;
$$;

REVOKE ALL ON FUNCTION public.get_public_active_groups() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_active_groups() TO anon, authenticated;

-- ============================================================================
-- SECTION 4: Authorized Admin / Staff Cards Read RPC
-- Ensures AdminDashboardModal receives ALL platform cards (including group-only)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.admin_get_all_cards()
RETURNS SETOF public.cards
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_authorized boolean := false;
BEGIN
  IF v_caller IS NULL OR NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: active authenticated admin or authorized staff required';
  END IF;

  IF public.is_app_admin() THEN
    v_authorized := true;
  ELSE
    SELECT EXISTS (
      SELECT 1
      FROM public.users u
      WHERE u.id = v_caller
        AND COALESCE(u.is_banned, false) = false
        AND COALESCE(u.is_restricted, false) = false
        AND COALESCE(to_jsonb(u) ->> 'staff_role', 'user') IN ('supervisor', 'moderator')
        AND COALESCE((to_jsonb(u) -> 'staff_permissions' ->> 'manage_cards')::boolean, false) = true
    ) INTO v_authorized;
  END IF;

  IF NOT v_authorized THEN
    RAISE EXCEPTION 'Forbidden: manage_cards authorization required';
  END IF;

  RETURN QUERY
  SELECT c.*
  FROM public.cards c
  ORDER BY c.created_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_all_cards() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_get_all_cards() TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
