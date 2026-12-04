-- ============================================================================
-- TestHub Permanent Cleanup Migration: Purge All Test Cards & Card-Linked Data
-- Date: 2026-11-17
--
-- Execution Order Note:
--   Run `npx tsx supabase/cleanup_card_storage.ts --execute` BEFORE executing
--   this SQL migration so exact card-linked Storage object paths are read and
--   removed from Storage while the DB rows still prove ownership.
--
-- Guarantees:
--   1. Single atomic transaction (BEGIN ... COMMIT) with automatic ROLLBACK on error.
--   2. Strict FK-ordered deletion (no blind CASCADE, no table drops/rebuilds).
--   3. Dynamic schema checks via to_regclass & information_schema.columns.
--   4. Deletes ONLY cards, card-linked dependents, and card-linked app_fingerprints.
--   5. Preserves users, Firebase Auth, notifications, reviews, RLS, functions,
--      triggers, buckets, and maintains 1 empty waiting group (capacity = 15).
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_unknown_fk_count integer := 0;
  v_unknown_fks text := '';
  v_req_pred text;
  v_sess_pred text;
  v_sess_req_pred text;
  v_active_pred text;
  v_proof_card_pred text;
  v_proof_sess_pred text;
  v_deleted_count bigint;
  v_remaining_cards bigint := 0;
  v_waiting_groups bigint := 0;
BEGIN
  -- 0. Verify no unexpected table holds an unhandled FOREIGN KEY to public.cards
  IF to_regclass('public.cards') IS NOT NULL THEN
    SELECT
      COUNT(*),
      COALESCE(string_agg(conrelid::regclass::text || '.' || conname, ', '), '')
    INTO v_unknown_fk_count, v_unknown_fks
    FROM pg_constraint
    WHERE contype = 'f'
      AND confrelid = 'public.cards'::regclass
      AND conrelid::regclass::text NOT IN (
        'public.exchange_requests',
        'public.shared_sessions',
        'public.active_sessions',
        'public.daily_proofs',
        'public.group_members',
        'public.group_apps',
        'public.group_app_tasks',
        'public.group_daily_proofs',
        'public.group_daily_proof_attempts',
        'public.group_private_messages',
        'public.app_fingerprints'
      );

    IF v_unknown_fk_count > 0 THEN
      RAISE EXCEPTION 'Aborted safely: unexpected foreign key(s) reference public.cards: %', v_unknown_fks;
    END IF;
  END IF;

  -- 1. Build atomic transaction-scoped snapshots (dropped automatically on COMMIT/ROLLBACK)
  CREATE TEMP TABLE temp_target_cards (
    id text PRIMARY KEY
  ) ON COMMIT DROP;

  CREATE TEMP TABLE temp_target_requests (
    id text PRIMARY KEY
  ) ON COMMIT DROP;

  CREATE TEMP TABLE temp_target_sessions (
    id text PRIMARY KEY
  ) ON COMMIT DROP;

  CREATE TEMP TABLE temp_target_active_sessions (
    id text PRIMARY KEY
  ) ON COMMIT DROP;

  CREATE TEMP TABLE temp_target_group_members (
    id uuid PRIMARY KEY,
    group_id uuid NOT NULL,
    app_id text NOT NULL,
    fingerprint_id uuid
  ) ON COMMIT DROP;

  CREATE TEMP TABLE temp_target_group_proofs (
    id uuid PRIMARY KEY
  ) ON COMMIT DROP;

  CREATE TEMP TABLE temp_target_fingerprints (
    id uuid PRIMARY KEY
  ) ON COMMIT DROP;

  IF to_regclass('public.cards') IS NOT NULL THEN
    INSERT INTO temp_target_cards (id)
    SELECT c.id::text
    FROM public.cards c
    ON CONFLICT DO NOTHING;
  END IF;

  -- Snapshot exchange_requests linked to target cards
  IF to_regclass('public.exchange_requests') IS NOT NULL THEN
    SELECT string_agg(format('COALESCE(%I::text, '''') IN (SELECT id FROM temp_target_cards)', c.column_name), ' OR ')
    INTO v_req_pred
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'exchange_requests'
      AND c.column_name IN ('card_id', 'cardId', 'tester_card_id', 'testerCardId');

    IF v_req_pred IS NOT NULL THEN
      EXECUTE format(
        'INSERT INTO temp_target_requests (id) SELECT r.id::text FROM public.exchange_requests r WHERE (%s) ON CONFLICT DO NOTHING',
        v_req_pred
      );
    END IF;
  END IF;

  -- Snapshot shared_sessions linked to target cards or target requests
  IF to_regclass('public.shared_sessions') IS NOT NULL THEN
    SELECT string_agg(format('COALESCE(%I::text, '''') IN (SELECT id FROM temp_target_cards)', c.column_name), ' OR ')
    INTO v_sess_pred
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'shared_sessions'
      AND c.column_name IN ('card_id', 'cardId', 'card_id_a', 'cardIdA', 'card_id_b', 'cardIdB');

    SELECT string_agg(format('COALESCE(%I::text, '''') IN (SELECT id FROM temp_target_requests)', c.column_name), ' OR ')
    INTO v_sess_req_pred
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'shared_sessions'
      AND c.column_name IN ('exchange_request_id', 'exchangeRequestId');

    IF v_sess_pred IS NOT NULL OR v_sess_req_pred IS NOT NULL THEN
      EXECUTE format(
        'INSERT INTO temp_target_sessions (id) SELECT s.id::text FROM public.shared_sessions s WHERE (%s) ON CONFLICT DO NOTHING',
        concat_ws(' OR ', v_sess_pred, v_sess_req_pred)
      );
    END IF;
  END IF;

  -- Snapshot active_sessions if that table exists in live DB
  IF to_regclass('public.active_sessions') IS NOT NULL THEN
    SELECT string_agg(
      CASE
        WHEN c.column_name IN ('card_id', 'cardId', 'card_id_a', 'cardIdA', 'card_id_b', 'cardIdB', 'app_id', 'appId')
          THEN format('COALESCE(%I::text, '''') IN (SELECT id FROM temp_target_cards)', c.column_name)
        WHEN c.column_name IN ('exchange_request_id', 'exchangeRequestId', 'request_id', 'requestId')
          THEN format('COALESCE(%I::text, '''') IN (SELECT id FROM temp_target_requests)', c.column_name)
        WHEN c.column_name IN ('session_id', 'sessionId')
          THEN format('COALESCE(%I::text, '''') IN (SELECT id FROM temp_target_sessions)', c.column_name)
      END,
      ' OR '
    )
    INTO v_active_pred
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'active_sessions';

    IF v_active_pred IS NOT NULL THEN
      EXECUTE format(
        'INSERT INTO temp_target_active_sessions (id) SELECT a.id::text FROM public.active_sessions a WHERE (%s) ON CONFLICT DO NOTHING',
        v_active_pred
      );
    END IF;
  END IF;

  -- Snapshot group_members linked to target cards
  IF to_regclass('public.group_members') IS NOT NULL THEN
    INSERT INTO temp_target_group_members (id, group_id, app_id, fingerprint_id)
    SELECT gm.id, gm.group_id, gm.app_id, gm.fingerprint_id
    FROM public.group_members gm
    WHERE gm.app_id IN (SELECT id FROM temp_target_cards)
    ON CONFLICT DO NOTHING;
  END IF;

  -- Snapshot group_daily_proofs linked to target cards / group_members
  IF to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    INSERT INTO temp_target_group_proofs (id)
    SELECT gdp.id
    FROM public.group_daily_proofs gdp
    WHERE gdp.app_id IN (SELECT id FROM temp_target_cards)
       OR (gdp.group_id, gdp.app_id) IN (SELECT gm.group_id, gm.app_id FROM temp_target_group_members gm)
    ON CONFLICT DO NOTHING;
  END IF;

  -- Snapshot ONLY app_fingerprints strictly linked to target cards (never unrelated fingerprints)
  IF to_regclass('public.app_fingerprints') IS NOT NULL THEN
    INSERT INTO temp_target_fingerprints (id)
    SELECT af.id
    FROM public.app_fingerprints af
    WHERE COALESCE(af.app_id, '') IN (SELECT id FROM temp_target_cards)
       OR af.id IN (SELECT gm.fingerprint_id FROM temp_target_group_members gm WHERE gm.fingerprint_id IS NOT NULL)
    ON CONFLICT DO NOTHING;
  END IF;

  -- 2. Leaf-to-root ordered deletes (strictly scoped, NO blind CASCADE)

  -- 2.1 group_private_messages
  IF to_regclass('public.group_private_messages') IS NOT NULL THEN
    DELETE FROM public.group_private_messages m
    WHERE m.app_id IN (SELECT id FROM temp_target_cards)
       OR (m.group_id, m.app_id) IN (SELECT gm.group_id, gm.app_id FROM temp_target_group_members gm);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.group_private_messages', v_deleted_count;
  END IF;

  -- 2.2 group_daily_proof_attempts
  IF to_regclass('public.group_daily_proof_attempts') IS NOT NULL THEN
    DELETE FROM public.group_daily_proof_attempts a
    WHERE a.proof_id IN (SELECT id FROM temp_target_group_proofs);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.group_daily_proof_attempts', v_deleted_count;
  END IF;

  -- 2.3 group_daily_proofs
  IF to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    DELETE FROM public.group_daily_proofs p
    WHERE p.id IN (SELECT id FROM temp_target_group_proofs);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.group_daily_proofs', v_deleted_count;
  END IF;

  -- 2.4 group_app_tasks
  IF to_regclass('public.group_app_tasks') IS NOT NULL THEN
    DELETE FROM public.group_app_tasks t
    WHERE t.app_id IN (SELECT id FROM temp_target_cards)
       OR (t.group_id, t.app_id) IN (SELECT gm.group_id, gm.app_id FROM temp_target_group_members gm);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.group_app_tasks', v_deleted_count;
  END IF;

  -- 2.5 group_apps
  IF to_regclass('public.group_apps') IS NOT NULL THEN
    DELETE FROM public.group_apps ga
    WHERE ga.app_id IN (SELECT id FROM temp_target_cards)
       OR ga.member_id IN (SELECT gm.id FROM temp_target_group_members gm);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.group_apps', v_deleted_count;
  END IF;

  -- 2.6 daily_proofs (linked to target cards or target sessions)
  IF to_regclass('public.daily_proofs') IS NOT NULL THEN
    SELECT string_agg(format('COALESCE(%I::text, '''') IN (SELECT id FROM temp_target_cards)', c.column_name), ' OR ')
    INTO v_proof_card_pred
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'daily_proofs'
      AND c.column_name IN ('card_id', 'cardId');

    SELECT string_agg(format('COALESCE(%I::text, '''') IN (SELECT id FROM temp_target_sessions)', c.column_name), ' OR ')
    INTO v_proof_sess_pred
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'daily_proofs'
      AND c.column_name IN ('session_id', 'sessionId');

    IF v_proof_card_pred IS NOT NULL OR v_proof_sess_pred IS NOT NULL THEN
      EXECUTE format(
        'DELETE FROM public.daily_proofs dp WHERE (%s)',
        concat_ws(' OR ', v_proof_card_pred, v_proof_sess_pred)
      );
      GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
      RAISE NOTICE 'Deleted % rows from public.daily_proofs', v_deleted_count;
    END IF;
  END IF;

  -- 2.7 active_sessions (if present)
  IF to_regclass('public.active_sessions') IS NOT NULL THEN
    DELETE FROM public.active_sessions a
    WHERE a.id::text IN (SELECT id FROM temp_target_active_sessions);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.active_sessions', v_deleted_count;
  END IF;

  -- 2.8 shared_sessions
  IF to_regclass('public.shared_sessions') IS NOT NULL THEN
    DELETE FROM public.shared_sessions s
    WHERE s.id::text IN (SELECT id FROM temp_target_sessions);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.shared_sessions', v_deleted_count;
  END IF;

  -- 2.9 exchange_requests
  IF to_regclass('public.exchange_requests') IS NOT NULL THEN
    DELETE FROM public.exchange_requests r
    WHERE r.id::text IN (SELECT id FROM temp_target_requests);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.exchange_requests', v_deleted_count;
  END IF;

  -- 2.10 group_members (MUST precede cards & app_fingerprints because of ON DELETE RESTRICT)
  IF to_regclass('public.group_members') IS NOT NULL THEN
    DELETE FROM public.group_members gm
    WHERE gm.id IN (SELECT id FROM temp_target_group_members);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.group_members', v_deleted_count;
  END IF;

  -- 2.11 cards (root table)
  IF to_regclass('public.cards') IS NOT NULL THEN
    DELETE FROM public.cards c
    WHERE c.id::text IN (SELECT id FROM temp_target_cards);
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % rows from public.cards', v_deleted_count;
  END IF;

  -- 2.12 app_fingerprints strictly linked to deleted cards (safe after group_members delete)
  IF to_regclass('public.app_fingerprints') IS NOT NULL THEN
    IF to_regclass('public.group_members') IS NOT NULL THEN
      DELETE FROM public.app_fingerprints af
      WHERE af.id IN (SELECT id FROM temp_target_fingerprints)
        AND NOT EXISTS (
          SELECT 1 FROM public.group_members gm WHERE gm.fingerprint_id = af.id
        );
    ELSE
      DELETE FROM public.app_fingerprints af
      WHERE af.id IN (SELECT id FROM temp_target_fingerprints);
    END IF;
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % card-linked rows from public.app_fingerprints', v_deleted_count;
  END IF;

  -- 3. Clean up empty test_groups and maintain exactly ONE empty waiting group (capacity = 15)
  IF to_regclass('public.test_groups') IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('testhub_waiting_group_queue'));

    -- Remove all groups that now have zero remaining members
    IF to_regclass('public.group_members') IS NOT NULL THEN
      DELETE FROM public.test_groups tg
      WHERE NOT EXISTS (
        SELECT 1 FROM public.group_members gm WHERE gm.group_id = tg.id
      );
    ELSE
      DELETE FROM public.test_groups;
    END IF;
    GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
    RAISE NOTICE 'Deleted % emptied rows from public.test_groups', v_deleted_count;

    -- Ensure exactly ONE open waiting group exists with capacity = 15, counts = 0
    INSERT INTO public.test_groups (status, capacity, member_count, apps_count, created_by)
    SELECT 'waiting', 15, 0, 0, NULL
    WHERE NOT EXISTS (
      SELECT 1 FROM public.test_groups WHERE status = 'waiting'
    );
  END IF;

  -- 4. Atomic In-Transaction Safety Assertions (rolls back everything if violated)
  IF to_regclass('public.cards') IS NOT NULL THEN
    SELECT count(*) INTO v_remaining_cards FROM public.cards;
    IF v_remaining_cards <> 0 THEN
      RAISE EXCEPTION 'Cleanup verification failed: % cards remain in public.cards', v_remaining_cards;
    END IF;
  END IF;

  IF to_regclass('public.test_groups') IS NOT NULL THEN
    SELECT count(*) INTO v_waiting_groups
    FROM public.test_groups
    WHERE status = 'waiting' AND capacity = 15 AND member_count = 0 AND apps_count = 0;

    IF v_waiting_groups <> 1 THEN
      RAISE EXCEPTION 'Cleanup verification failed: expected 1 empty waiting group (capacity 15), found %', v_waiting_groups;
    END IF;
  END IF;
END $$;

COMMIT;

-- ============================================================================
-- Post-Commit Verification Summary (Schema-Resilient Read-Only Output)
-- ============================================================================
SELECT
  v.item,
  v.remaining_count
FROM (
  VALUES
    (1, 'cards', 'SELECT count(*) FROM public.cards'),
    (2, 'exchange_requests', 'SELECT count(*) FROM public.exchange_requests'),
    (3, 'shared_sessions', 'SELECT count(*) FROM public.shared_sessions'),
    (4, 'active_sessions', 'SELECT count(*) FROM public.active_sessions'),
    (5, 'daily_proofs', 'SELECT count(*) FROM public.daily_proofs'),
    (6, 'group_members', 'SELECT count(*) FROM public.group_members'),
    (7, 'group_apps', 'SELECT count(*) FROM public.group_apps'),
    (8, 'group_app_tasks', 'SELECT count(*) FROM public.group_app_tasks'),
    (9, 'group_daily_proofs', 'SELECT count(*) FROM public.group_daily_proofs'),
    (10, 'group_daily_proof_attempts', 'SELECT count(*) FROM public.group_daily_proof_attempts'),
    (11, 'group_private_messages', 'SELECT count(*) FROM public.group_private_messages'),
    (12, 'app_fingerprints (unlinked preserved)', 'SELECT count(*) FROM public.app_fingerprints'),
    (13, 'test_groups (waiting empty cap=15)', 'SELECT count(*) FROM public.test_groups WHERE status = ''waiting'' AND capacity = 15 AND member_count = 0 AND apps_count = 0'),
    (14, 'users (preserved)', 'SELECT count(*) FROM public.users'),
    (15, 'notifications (preserved)', 'SELECT count(*) FROM public.notifications'),
    (16, 'reviews (preserved)', 'SELECT count(*) FROM public.reviews')
) AS q(ord, item, sql_q),
LATERAL (
  SELECT
    q.item,
    CASE
      WHEN to_regclass('public.' || split_part(q.item, ' ', 1)) IS NULL THEN NULL
      ELSE (xpath('/row/*/text()', query_to_xml(q.sql_q, false, true, '')))[1]::text::bigint
    END AS remaining_count
) v
ORDER BY q.ord;

SELECT EXISTS (
  SELECT 1
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = 'create_card_and_assign_group_atomic'
) AS create_card_rpc_intact;