-- ============================================================================
-- Migration 006: Safe Corrective Supabase Realtime Publication Verification & Fix
-- Purpose: Ensures ONLY tables actively subscribed via Realtime exist in
--          supabase_realtime without duplicates, without altering RLS/data,
--          and without re-running unrelated migrations.
-- ============================================================================

DO $$
DECLARE
  v_table text;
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
  IF NOT EXISTS (
    SELECT 1
    FROM pg_publication
    WHERE pubname = 'supabase_realtime'
  ) THEN
    RAISE NOTICE '[TestHub 006] Publication "supabase_realtime" does not exist in this database; skipping.';
    RETURN;
  END IF;

  FOREACH v_table IN ARRAY v_required_realtime_tables LOOP
    -- Only act if the table actually exists in public schema
    IF to_regclass(format('public.%I', v_table)) IS NOT NULL THEN
      IF NOT EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = v_table
      ) THEN
        EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', v_table);
        RAISE NOTICE '[TestHub 006] Added public.% to supabase_realtime.', v_table;
      ELSE
        RAISE NOTICE '[TestHub 006] public.% is already enrolled in supabase_realtime.', v_table;
      END IF;
    ELSE
      RAISE NOTICE '[TestHub 006] Skipping public.% because table does not exist.', v_table;
    END IF;
  END LOOP;
END $$;

-- Verification snapshot (read-only notice for SQL Editor output)
DO $$
DECLARE
  v_enrolled text;
BEGIN
  SELECT string_agg(tablename, ', ' ORDER BY tablename)
  INTO v_enrolled
  FROM pg_publication_tables
  WHERE pubname = 'supabase_realtime'
    AND schemaname = 'public'
    AND tablename IN (
      'test_groups',
      'group_members',
      'group_apps',
      'group_app_tasks',
      'group_daily_proofs',
      'group_private_messages'
    );

  RAISE NOTICE '[TestHub 006] Active group tables in supabase_realtime: %', COALESCE(v_enrolled, '(none)');
END $$;
