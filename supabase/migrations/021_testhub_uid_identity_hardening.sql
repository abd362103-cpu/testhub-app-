-- ============================================================================
-- TestHub Migration 021 (Reviewed & Hardened): Strict Firebase UID Identity
-- Hardening, Complete Conditional Snapshot Backup & Safe Idempotency
-- ============================================================================
-- Prerequisites: Migrations 001..020 (public.users governance/jsonb columns,
-- public.cards star columns, user_wallets, star_system_settings, star_transactions,
-- ensure_user_wallet, refresh_owner_cards_balance_status, firebase_uid, is_app_admin).
-- Guarantees:
--   1. ZERO deletion of existing Firebase accounts, public.users, cards, groups,
--      chats, tasks, proofs, wallets, stars, notifications, or admin privileges.
--   2. Conditional snapshot backup in schema backup_identity_hardening_20261205
--      for every existing table in public (core, star economy, legacy groups,
--      exchanges, and settings) with admin-only inspection and guarded restore.
--   3. Single authoritative atomic user sync RPC (sync_verified_user_profile_atomic):
--      - Firebase UID (public.firebase_uid()) is the sole primary key.
--      - Deterministic email-then-UID advisory locks + ON CONFLICT (id) DO NOTHING.
--      - Keeps idx_users_email_unique intact.
--      - Rejects email-vs-UID conflicts immediately (IDENTITY_EMAIL_CONFLICT).
--      - Never mutates banned profiles or elevates privileges.
--   4. Disables automatic UID ownership transfer in reconcile_firebase_uid_by_verified_email().
--   5. Hardens publish_individual_card_atomic():
--      - Validates all inputs/URLs/package before locking wallets.
--      - Consistent lock order: card advisory/row lock -> wallet lock.
--      - Never creates duplicate users; guarantees idempotent star bonus.
-- ============================================================================

-- ============================================================================
-- SECTION 0: Prerequisite Schema & Function Verification (Fail-Closed)
-- ============================================================================

DO $$
DECLARE
  v_missing text := '';
BEGIN
  IF to_regclass('public.users') IS NULL THEN v_missing := v_missing || ' public.users'; END IF;
  IF to_regclass('public.cards') IS NULL THEN v_missing := v_missing || ' public.cards'; END IF;
  IF to_regclass('public.user_wallets') IS NULL THEN v_missing := v_missing || ' public.user_wallets'; END IF;
  IF to_regclass('public.star_system_settings') IS NULL THEN v_missing := v_missing || ' public.star_system_settings'; END IF;
  IF to_regclass('public.star_transactions') IS NULL THEN v_missing := v_missing || ' public.star_transactions'; END IF;
  IF to_regclass('public.notifications') IS NULL THEN v_missing := v_missing || ' public.notifications'; END IF;

  IF to_regprocedure('public.firebase_uid()') IS NULL THEN v_missing := v_missing || ' public.firebase_uid()'; END IF;
  IF to_regprocedure('public.is_app_admin()') IS NULL THEN v_missing := v_missing || ' public.is_app_admin()'; END IF;
  IF to_regprocedure('public.ensure_user_wallet(text)') IS NULL THEN v_missing := v_missing || ' public.ensure_user_wallet(text)'; END IF;
  IF to_regprocedure('public.refresh_owner_cards_balance_status(text)') IS NULL THEN v_missing := v_missing || ' public.refresh_owner_cards_balance_status(text)'; END IF;

  IF v_missing <> '' THEN
    RAISE EXCEPTION 'Migration 021 prerequisite missing (apply migrations 001..020 first):%', v_missing;
  END IF;
END $$;

-- ============================================================================
-- SECTION 1: Non-Destructive Snapshot Schema & Complete Conditional Backup
-- (Snapshots every listed table that actually exists in public at run time;
--  does NOT overwrite existing backup tables on re-run.)
-- ============================================================================

CREATE SCHEMA IF NOT EXISTS backup_identity_hardening_20261205;

REVOKE ALL ON SCHEMA backup_identity_hardening_20261205 FROM PUBLIC, anon, authenticated;

DO $$
DECLARE
  v_tbl text;
  v_all_tables text[] := ARRAY[
    -- Core & Individual Star Economy
    'users',
    'cards',
    'user_wallets',
    'individual_test_tasks',
    'individual_proofs',
    'individual_proof_attempts',
    'star_transactions',
    'star_transfers',
    'user_violations',
    'reviews',
    'notifications',
    'admin_audit_logs',
    -- Platform & UI Settings
    'star_system_settings',
    'app_ui_settings',
    -- Legacy Exchange & Group System (preserved if present)
    'exchange_requests',
    'shared_sessions',
    'daily_proofs',
    'test_groups',
    'app_fingerprints',
    'group_members',
    'group_apps',
    'group_app_tasks',
    'group_daily_proofs',
    'group_daily_proof_attempts',
    'group_private_messages'
  ];
BEGIN
  FOREACH v_tbl IN ARRAY v_all_tables LOOP
    IF to_regclass('public.' || v_tbl) IS NOT NULL
       AND to_regclass('backup_identity_hardening_20261205.' || v_tbl) IS NULL THEN
      EXECUTE format(
        'CREATE TABLE backup_identity_hardening_20261205.%I AS TABLE public.%I',
        v_tbl,
        v_tbl
      );
    END IF;
  END LOOP;

  EXECUTE 'REVOKE ALL ON ALL TABLES IN SCHEMA backup_identity_hardening_20261205 FROM PUBLIC, anon, authenticated';
END $$;

CREATE OR REPLACE FUNCTION public.admin_inspect_identity_conflicts()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_total_users bigint := 0;
  v_admin_users bigint := 0;
  v_empty_email_users bigint := 0;
  v_duplicate_emails jsonb := '[]'::jsonb;
  v_orphan_cards bigint := 0;
  v_orphan_wallets bigint := 0;
  v_has_email_unique_idx boolean := false;
  v_backed_up_tables text[] := ARRAY[]::text[];
  v_missing_backup_tables text[] := ARRAY[]::text[];
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  SELECT count(*),
         count(*) FILTER (WHERE COALESCE(is_admin, false) = true),
         count(*) FILTER (WHERE trim(COALESCE(email, '')) = '')
  INTO v_total_users, v_admin_users, v_empty_email_users
  FROM public.users;

  SELECT COALESCE(jsonb_agg(row_to_json(d)), '[]'::jsonb)
  INTO v_duplicate_emails
  FROM (
    SELECT lower(trim(email)) AS normalized_email,
           count(*) AS rows_count,
           array_agg(id ORDER BY is_admin DESC, created_at ASC) AS user_ids
    FROM public.users
    WHERE trim(COALESCE(email, '')) <> ''
    GROUP BY lower(trim(email))
    HAVING count(*) > 1
  ) d;

  SELECT count(*)
  INTO v_orphan_cards
  FROM public.cards c
  WHERE NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = c.owner_id);

  IF to_regclass('public.user_wallets') IS NOT NULL THEN
    SELECT count(*)
    INTO v_orphan_wallets
    FROM public.user_wallets w
    WHERE NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = w.user_id);
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM pg_indexes
    WHERE schemaname = 'public'
      AND tablename = 'users'
      AND indexname = 'idx_users_email_unique'
  ) INTO v_has_email_unique_idx;

  SELECT COALESCE(array_agg(t.tablename ORDER BY t.tablename), ARRAY[]::text[])
  INTO v_backed_up_tables
  FROM pg_tables t
  WHERE t.schemaname = 'backup_identity_hardening_20261205';

  SELECT COALESCE(array_agg(pub.tablename ORDER BY pub.tablename), ARRAY[]::text[])
  INTO v_missing_backup_tables
  FROM pg_tables pub
  WHERE pub.schemaname = 'public'
    AND NOT EXISTS (
      SELECT 1
      FROM pg_tables bak
      WHERE bak.schemaname = 'backup_identity_hardening_20261205'
        AND bak.tablename = pub.tablename
    );

  RETURN jsonb_build_object(
    'total_users', v_total_users,
    'admin_users', v_admin_users,
    'empty_email_users', v_empty_email_users,
    'duplicate_email_groups', v_duplicate_emails,
    'orphan_cards', v_orphan_cards,
    'orphan_wallets', v_orphan_wallets,
    'has_idx_users_email_unique', v_has_email_unique_idx,
    'backup_schema_ready', to_regclass('backup_identity_hardening_20261205.users') IS NOT NULL,
    'backed_up_tables', to_jsonb(v_backed_up_tables),
    'missing_public_tables_in_backup', to_jsonb(v_missing_backup_tables)
  );
END;
$$;

-- Remove unsafe zero-argument overload before creating guarded restore RPC
DROP FUNCTION IF EXISTS public.admin_restore_identity_snapshot_20261205();

CREATE OR REPLACE FUNCTION public.admin_restore_identity_snapshot_20261205(
  p_confirm_phrase text DEFAULT '',
  p_overwrite_newer_users boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := COALESCE(public.firebase_uid(), 'admin');
  v_users_restored integer := 0;
  v_cards_restored integer := 0;
  v_wallets_restored integer := 0;
  v_email_collision_count integer := 0;
  v_tbl text;
  v_cnt integer := 0;
  v_extra_tables text[] := ARRAY[
    'individual_test_tasks',
    'individual_proofs',
    'individual_proof_attempts',
    'star_transactions',
    'star_transfers',
    'user_violations',
    'reviews',
    'notifications',
    'admin_audit_logs',
    'star_system_settings',
    'app_ui_settings',
    'exchange_requests',
    'shared_sessions',
    'daily_proofs',
    'test_groups',
    'app_fingerprints',
    'group_members',
    'group_apps',
    'group_app_tasks',
    'group_daily_proofs',
    'group_daily_proof_attempts',
    'group_private_messages'
  ];
  v_extra_counts jsonb := '{}'::jsonb;
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  IF p_overwrite_newer_users THEN
    IF trim(COALESCE(p_confirm_phrase, '')) <> 'CONFIRM_FORCE_OVERWRITE_SNAPSHOT_20261205' THEN
      RAISE EXCEPTION 'Confirmation required: pass p_confirm_phrase = ''CONFIRM_FORCE_OVERWRITE_SNAPSHOT_20261205'' to overwrite existing user records.';
    END IF;
  ELSE
    IF trim(COALESCE(p_confirm_phrase, '')) <> 'CONFIRM_RESTORE_IDENTITY_SNAPSHOT_20261205' THEN
      RAISE EXCEPTION 'Confirmation required: pass p_confirm_phrase = ''CONFIRM_RESTORE_IDENTITY_SNAPSHOT_20261205'' to restore missing records non-destructively.';
    END IF;
  END IF;

  IF to_regclass('backup_identity_hardening_20261205.users') IS NULL THEN
    RAISE EXCEPTION 'Backup snapshot backup_identity_hardening_20261205.users not found';
  END IF;

  -- Abort cleanly if restoring snapshot emails would collide with a different live UID
  SELECT count(*)::integer
  INTO v_email_collision_count
  FROM backup_identity_hardening_20261205.users b
  JOIN public.users u
    ON lower(trim(u.email)) = lower(trim(b.email))
   AND u.id <> b.id
  WHERE trim(COALESCE(b.email, '')) <> '';

  IF v_email_collision_count > 0 THEN
    RAISE EXCEPTION 'RESTORE_EMAIL_CONFLICT: يوجد (%) تعارض بريد إلكتروني بين النسخة الاحتياطية والسجلات الحية الحالية لمعرّفات UID مختلفة. تم إيقاف الاستعادة لحماية السجلات.', v_email_collision_count;
  END IF;

  PERFORM set_config('testhub.internal_call', 'on', true);

  IF p_overwrite_newer_users THEN
    INSERT INTO public.users (
      id, email, name, avatar_url, is_email_verified,
      is_admin, is_banned, is_restricted,
      is_verified_badge, user_badges, staff_role, staff_permissions,
      trust_score, negative_notes_count, created_at, updated_at
    )
    SELECT
      b.id, b.email, b.name, b.avatar_url, b.is_email_verified,
      b.is_admin, b.is_banned, b.is_restricted,
      b.is_verified_badge, b.user_badges, b.staff_role, b.staff_permissions,
      b.trust_score, b.negative_notes_count, b.created_at, b.updated_at
    FROM backup_identity_hardening_20261205.users b
    ON CONFLICT (id) DO UPDATE SET
      email = EXCLUDED.email,
      name = EXCLUDED.name,
      avatar_url = EXCLUDED.avatar_url,
      is_email_verified = EXCLUDED.is_email_verified,
      is_admin = EXCLUDED.is_admin,
      is_banned = EXCLUDED.is_banned,
      is_restricted = EXCLUDED.is_restricted,
      is_verified_badge = EXCLUDED.is_verified_badge,
      user_badges = EXCLUDED.user_badges,
      staff_role = EXCLUDED.staff_role,
      staff_permissions = EXCLUDED.staff_permissions,
      trust_score = EXCLUDED.trust_score,
      negative_notes_count = EXCLUDED.negative_notes_count,
      updated_at = now();
    GET DIAGNOSTICS v_users_restored = ROW_COUNT;
  ELSE
    -- Safe default: insert ONLY missing user rows, never overwrite newer live data
    INSERT INTO public.users (
      id, email, name, avatar_url, is_email_verified,
      is_admin, is_banned, is_restricted,
      is_verified_badge, user_badges, staff_role, staff_permissions,
      trust_score, negative_notes_count, created_at, updated_at
    )
    SELECT
      b.id, b.email, b.name, b.avatar_url, b.is_email_verified,
      b.is_admin, b.is_banned, b.is_restricted,
      b.is_verified_badge, b.user_badges, b.staff_role, b.staff_permissions,
      b.trust_score, b.negative_notes_count, b.created_at, b.updated_at
    FROM backup_identity_hardening_20261205.users b
    ON CONFLICT (id) DO NOTHING;
    GET DIAGNOSTICS v_users_restored = ROW_COUNT;
  END IF;

  IF to_regclass('backup_identity_hardening_20261205.cards') IS NOT NULL
     AND to_regclass('public.cards') IS NOT NULL THEN
    INSERT INTO public.cards
    SELECT * FROM backup_identity_hardening_20261205.cards
    ON CONFLICT (id) DO NOTHING;
    GET DIAGNOSTICS v_cards_restored = ROW_COUNT;
  END IF;

  IF to_regclass('backup_identity_hardening_20261205.user_wallets') IS NOT NULL
     AND to_regclass('public.user_wallets') IS NOT NULL THEN
    INSERT INTO public.user_wallets
    SELECT * FROM backup_identity_hardening_20261205.user_wallets
    ON CONFLICT (user_id) DO NOTHING;
    GET DIAGNOSTICS v_wallets_restored = ROW_COUNT;
  END IF;

  FOREACH v_tbl IN ARRAY v_extra_tables LOOP
    IF to_regclass('backup_identity_hardening_20261205.' || v_tbl) IS NOT NULL
       AND to_regclass('public.' || v_tbl) IS NOT NULL THEN
      EXECUTE format(
        'INSERT INTO public.%I SELECT * FROM backup_identity_hardening_20261205.%I ON CONFLICT DO NOTHING',
        v_tbl,
        v_tbl
      );
      GET DIAGNOSTICS v_cnt = ROW_COUNT;
      IF v_cnt > 0 THEN
        v_extra_counts := v_extra_counts || jsonb_build_object(v_tbl, v_cnt);
      END IF;
    END IF;
  END LOOP;

  IF to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, details)
    VALUES (
      v_caller,
      'restore_identity_snapshot_20261205',
      jsonb_build_object(
        'overwrite_newer_users', p_overwrite_newer_users,
        'users_restored', v_users_restored,
        'cards_restored', v_cards_restored,
        'wallets_restored', v_wallets_restored,
        'extra_restored', v_extra_counts
      )
    );
  END IF;

  PERFORM set_config('testhub.internal_call', 'off', true);

  RETURN jsonb_build_object(
    'restored', true,
    'overwrite_newer_users', p_overwrite_newer_users,
    'users_restored', v_users_restored,
    'cards_restored', v_cards_restored,
    'wallets_restored', v_wallets_restored,
    'extra_restored', v_extra_counts
  );
END;
$$;

-- Keep idx_users_email_unique intact (non-destructive if already present)
CREATE UNIQUE INDEX IF NOT EXISTS idx_users_email_unique
  ON public.users (LOWER(email))
  WHERE email IS NOT NULL AND TRIM(email) <> '';

-- ============================================================================
-- SECTION 2: Unified Atomic User Sync RPC (UID-First, Conflict Fail-Closed)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.sync_verified_user_profile_atomic(
  p_name text DEFAULT NULL,
  p_avatar_url text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := trim(COALESCE(public.firebase_uid(), ''));
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_jwt_email text := lower(trim(COALESCE(v_jwt ->> 'email', '')));
  v_jwt_verified boolean := (lower(trim(COALESCE(v_jwt ->> 'email_verified', ''))) = 'true');
  v_conflict_uid text;
  v_existing public.users%ROWTYPE;
  v_final_row public.users%ROWTYPE;
  v_default_avatar text := 'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=120&auto=format&fit=crop&q=80';
  v_candidate_name text;
  v_candidate_avatar text;
  v_jwt_picture text;
  v_resolved_name text;
  v_resolved_avatar text;
BEGIN
  IF v_uid = '' THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  IF NOT v_jwt_verified THEN
    RAISE EXCEPTION 'EMAIL_VERIFICATION_REQUIRED: يجب تفعيل البريد الإلكتروني أولاً قبل مزامنة الحساب.';
  END IF;

  IF v_jwt_email = ''
     OR v_jwt_email = 'developer@testhub.local'
     OR v_jwt_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' THEN
    RAISE EXCEPTION 'VALID_VERIFIED_EMAIL_REQUIRED: لا يحتوي رمز المصادقة على بريد إلكتروني صالح وموثق.';
  END IF;

  -- Deterministic lock order: email lock then UID lock (prevents race conditions & deadlocks)
  PERFORM pg_advisory_xact_lock(hashtext('testhub_email_sync_' || v_jwt_email));
  PERFORM pg_advisory_xact_lock(hashtext('testhub_uid_sync_' || v_uid));

  -- Check if this verified email already belongs to a DIFFERENT Firebase UID
  SELECT u.id
  INTO v_conflict_uid
  FROM public.users u
  WHERE lower(trim(u.email)) = v_jwt_email
    AND u.id <> v_uid
  ORDER BY u.is_admin DESC, u.created_at ASC
  LIMIT 1;

  IF v_conflict_uid IS NOT NULL THEN
    RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مسجل مسبقاً في قاعدة البيانات بمعرف حساب (Firebase UID) مختلف. تم إيقاف المزامنة لحماية السجل الأصلي وعدم نقل الملكية تلقائياً.', v_jwt_email;
  END IF;

  v_candidate_name := left(trim(COALESCE(p_name, '')), 100);
  v_candidate_avatar := left(trim(COALESCE(p_avatar_url, '')), 2048);

  IF v_candidate_avatar ~* '^(data:|blob:|javascript:|vbscript:|file:)' OR v_candidate_avatar ~ '\.\.' THEN
    RAISE EXCEPTION 'Invalid avatar URL protocol';
  END IF;

  IF v_candidate_avatar <> ''
     AND v_candidate_avatar !~* '^https?://'
     AND v_candidate_avatar !~ '^[a-zA-Z0-9._/-]+$' THEN
    v_candidate_avatar := '';
  END IF;

  v_jwt_picture := left(trim(COALESCE(v_jwt ->> 'picture', '')), 2048);
  IF v_jwt_picture !~* '^https?://' THEN
    v_jwt_picture := '';
  END IF;

  SELECT * INTO v_existing
  FROM public.users
  WHERE id = v_uid
  FOR UPDATE;

  IF FOUND THEN
    -- Never mutate banned profiles; return authoritative record so client enforces sign-out
    IF COALESCE(v_existing.is_banned, false) THEN
      RETURN to_jsonb(v_existing);
    END IF;

    v_resolved_name := COALESCE(
      NULLIF(v_candidate_name, ''),
      NULLIF(trim(COALESCE(v_existing.name, '')), ''),
      NULLIF(left(trim(COALESCE(v_jwt ->> 'name', '')), 100), ''),
      'مطور TestHub'
    );

    v_resolved_avatar := COALESCE(
      NULLIF(
        CASE
          WHEN trim(COALESCE(v_existing.avatar_url, '')) <> ''
               AND trim(COALESCE(v_existing.avatar_url, '')) <> v_default_avatar
          THEN trim(v_existing.avatar_url)
          ELSE ''
        END,
        ''
      ),
      NULLIF(v_candidate_avatar, ''),
      NULLIF(trim(COALESCE(v_existing.avatar_url, '')), ''),
      NULLIF(v_jwt_picture, ''),
      v_default_avatar
    );

    IF v_existing.email IS DISTINCT FROM v_jwt_email
       OR v_existing.name IS DISTINCT FROM v_resolved_name
       OR v_existing.avatar_url IS DISTINCT FROM v_resolved_avatar
       OR v_existing.is_email_verified IS DISTINCT FROM true THEN
      UPDATE public.users
      SET email = v_jwt_email,
          name = v_resolved_name,
          avatar_url = v_resolved_avatar,
          is_email_verified = true,
          updated_at = now()
      WHERE id = v_uid
      RETURNING * INTO v_final_row;
      RETURN to_jsonb(v_final_row);
    END IF;

    RETURN to_jsonb(v_existing);
  ELSE
    v_resolved_name := COALESCE(
      NULLIF(v_candidate_name, ''),
      NULLIF(left(trim(COALESCE(v_jwt ->> 'name', '')), 100), ''),
      'مطور TestHub'
    );

    v_resolved_avatar := COALESCE(
      NULLIF(v_candidate_avatar, ''),
      NULLIF(v_jwt_picture, ''),
      v_default_avatar
    );

    INSERT INTO public.users (
      id,
      email,
      name,
      avatar_url,
      is_email_verified,
      is_admin,
      is_banned,
      is_restricted,
      is_verified_badge,
      user_badges,
      staff_role,
      staff_permissions,
      trust_score,
      negative_notes_count,
      created_at,
      updated_at
    ) VALUES (
      v_uid,
      v_jwt_email,
      v_resolved_name,
      v_resolved_avatar,
      true,
      false,
      false,
      false,
      false,
      '[]'::jsonb,
      'user',
      '{}'::jsonb,
      100,
      0,
      now(),
      now()
    )
    ON CONFLICT (id) DO NOTHING;

    SELECT * INTO v_final_row
    FROM public.users
    WHERE id = v_uid;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: تعذر إنشاء سجل المستخدم بسبب تعارض في البريد الإلكتروني (%).', v_jwt_email;
    END IF;

    RETURN to_jsonb(v_final_row);
  END IF;
END;
$$;

-- ============================================================================
-- SECTION 3: Disable Automatic Ownership Transfer in Legacy Reconcile RPC
-- (Read-only conflict detector; never modifies or deletes any records)
-- ============================================================================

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

-- ============================================================================
-- SECTION 4: Hardened publish_individual_card_atomic
-- (No User Creation, Validated Inputs, Consistent Lock Order, Idempotent Bonus)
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
  v_uid text := trim(COALESCE(public.firebase_uid(), ''));
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_jwt_email text := lower(trim(COALESCE(v_jwt ->> 'email', '')));
  v_jwt_verified boolean := (lower(trim(COALESCE(v_jwt ->> 'email_verified', ''))) = 'true');
  v_conflict_uid text;
  v_user public.users%ROWTYPE;
  v_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_card public.cards%ROWTYPE;
  v_clean_card_id text := COALESCE(
    NULLIF(trim(p_card_id), ''),
    'card_' || extract(epoch from now())::bigint::text || '_' || substr(md5(random()::text), 1, 6)
  );
  v_clean_icon text := trim(COALESCE(p_app_icon_url, ''));
  v_clean_name text := left(trim(COALESCE(p_app_name, '')), 150);
  v_clean_group_url text := trim(COALESCE(p_group_url, ''));
  v_clean_opt_in_url text := trim(COALESCE(p_web_opt_in_url, ''));
  v_clean_download_url text := trim(COALESCE(p_download_url, ''));
  v_optin_pkg text;
  v_download_pkg text;
  v_pkg text;
  v_bonus integer;
  v_new_balance integer;
  v_tx_idempotency text;
  v_tx_inserted integer := 0;
  v_snapshot_reward integer;
BEGIN
  IF v_uid = '' THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  -- Guard against email/UID conflict before checking/publishing card
  IF v_jwt_email <> '' AND v_jwt_email <> 'developer@testhub.local' THEN
    SELECT u.id
    INTO v_conflict_uid
    FROM public.users u
    WHERE lower(trim(u.email)) = v_jwt_email
      AND u.id <> v_uid
    LIMIT 1;

    IF v_conflict_uid IS NOT NULL THEN
      RAISE EXCEPTION 'IDENTITY_EMAIL_CONFLICT: البريد الإلكتروني (%) مرتبط بمعرف هوية (Firebase UID) مختلف. لا يمكن نشر البطاقة قبل حل تعارض الهوية.', v_jwt_email;
    END IF;
  END IF;

  -- Must exist in public.users under exact Firebase UID (NEVER auto-insert user here)
  SELECT * INTO v_user FROM public.users WHERE id = v_uid;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'User profile not registered in database';
  END IF;

  IF NOT v_jwt_verified AND NOT COALESCE(v_user.is_email_verified, false) THEN
    RAISE EXCEPTION 'EMAIL_VERIFICATION_REQUIRED: يجب تفعيل البريد الإلكتروني أولاً قبل نشر التطبيق.';
  END IF;

  IF COALESCE(v_user.is_banned, false) OR COALESCE(v_user.is_restricted, false) THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  -- Validate all inputs BEFORE acquiring advisory/wallet row locks
  IF v_clean_name = '' THEN
    RAISE EXCEPTION 'App name is required';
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
     OR v_clean_group_url !~* '^https://groups\.google\.com/(g|a/[^/]+/g)/[a-zA-Z0-9._-]{2,100}(/(about|members))?/?(\?.*)?$'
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

  -- Consistent lock order: advisory lock + cards row lock BEFORE wallet row lock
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
    required_testers_count,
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
    is_group_only,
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
    14,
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

-- ============================================================================
-- SECTION 5: Strict Function Grants & Schema Cache Reload
-- ============================================================================

REVOKE ALL ON FUNCTION public.sync_verified_user_profile_atomic(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_verified_user_profile_atomic(text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.reconcile_firebase_uid_by_verified_email() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reconcile_firebase_uid_by_verified_email() TO authenticated;

REVOKE ALL ON FUNCTION public.publish_individual_card_atomic(text, text, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.publish_individual_card_atomic(text, text, text, text, text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.admin_inspect_identity_conflicts() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_inspect_identity_conflicts() TO authenticated;

REVOKE ALL ON FUNCTION public.admin_restore_identity_snapshot_20261205(text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_restore_identity_snapshot_20261205(text, boolean) TO authenticated;

NOTIFY pgrst, 'reload schema';
