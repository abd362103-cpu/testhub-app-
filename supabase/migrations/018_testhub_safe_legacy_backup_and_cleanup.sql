-- ============================================================================
-- TestHub Migration 018: Safe Legacy Group Backup & Clean Migration Cleanup
-- ============================================================================
-- Run AFTER 017_testhub_individual_star_system.sql.
-- 1. Snapshots all legacy group-era tables and Storage object metadata into
--    schema backup_legacy_20261204 (ZERO DROP SCHEMA CASCADE / TRUNCATE CASCADE).
-- 2. Provides get_legacy_cleanup_preview() for pre-flight verification.
-- 3. Cleans old group-era records in strict leaf-to-root dependency order
--    while PRESERVING:
--      - public.users, is_admin, staff_role, staff_permissions, badges
--      - public.app_ui_settings (announcement_marquee)
--      - public.star_system_settings & public.user_wallets
-- 4. Provides restore_legacy_testhub_snapshot() rollback function.
-- ============================================================================

CREATE SCHEMA IF NOT EXISTS backup_legacy_20261204;

DO $$
BEGIN
  IF to_regclass('public.cards') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.cards') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.cards AS TABLE public.cards;
  END IF;
  IF to_regclass('public.test_groups') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.test_groups') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.test_groups AS TABLE public.test_groups;
  END IF;
  IF to_regclass('public.group_members') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.group_members') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.group_members AS TABLE public.group_members;
  END IF;
  IF to_regclass('public.group_apps') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.group_apps') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.group_apps AS TABLE public.group_apps;
  END IF;
  IF to_regclass('public.group_app_tasks') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.group_app_tasks') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.group_app_tasks AS TABLE public.group_app_tasks;
  END IF;
  IF to_regclass('public.group_daily_proofs') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.group_daily_proofs') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.group_daily_proofs AS TABLE public.group_daily_proofs;
  END IF;
  IF to_regclass('public.group_daily_proof_attempts') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.group_daily_proof_attempts') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.group_daily_proof_attempts AS TABLE public.group_daily_proof_attempts;
  END IF;
  IF to_regclass('public.group_private_messages') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.group_private_messages') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.group_private_messages AS TABLE public.group_private_messages;
  END IF;
  IF to_regclass('public.exchange_requests') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.exchange_requests') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.exchange_requests AS TABLE public.exchange_requests;
  END IF;
  IF to_regclass('public.shared_sessions') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.shared_sessions') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.shared_sessions AS TABLE public.shared_sessions;
  END IF;
  IF to_regclass('public.daily_proofs') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.daily_proofs') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.daily_proofs AS TABLE public.daily_proofs;
  END IF;
  IF to_regclass('public.app_fingerprints') IS NOT NULL
     AND to_regclass('backup_legacy_20261204.app_fingerprints') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.app_fingerprints AS TABLE public.app_fingerprints;
  END IF;
  IF to_regclass('backup_legacy_20261204.storage_objects_manifest') IS NULL THEN
    CREATE TABLE backup_legacy_20261204.storage_objects_manifest AS
    SELECT id, bucket_id, name, owner, created_at, metadata
    FROM storage.objects
    WHERE bucket_id IN ('group-proofs', 'chat-uploads', 'public-assets', 'proofs');
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.get_legacy_cleanup_preview()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_res jsonb := '{}'::jsonb;
  v_cnt bigint;
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  IF to_regclass('public.cards') IS NOT NULL THEN
    SELECT count(*) INTO v_cnt FROM public.cards;
    v_res := v_res || jsonb_build_object('cards', v_cnt);
  END IF;
  IF to_regclass('public.test_groups') IS NOT NULL THEN
    SELECT count(*) INTO v_cnt FROM public.test_groups;
    v_res := v_res || jsonb_build_object('test_groups', v_cnt);
  END IF;
  IF to_regclass('public.group_members') IS NOT NULL THEN
    SELECT count(*) INTO v_cnt FROM public.group_members;
    v_res := v_res || jsonb_build_object('group_members', v_cnt);
  END IF;
  IF to_regclass('public.group_apps') IS NOT NULL THEN
    SELECT count(*) INTO v_cnt FROM public.group_apps;
    v_res := v_res || jsonb_build_object('group_apps', v_cnt);
  END IF;
  IF to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    SELECT count(*) INTO v_cnt FROM public.group_daily_proofs;
    v_res := v_res || jsonb_build_object('group_daily_proofs', v_cnt);
  END IF;
  IF to_regclass('public.group_private_messages') IS NOT NULL THEN
    SELECT count(*) INTO v_cnt FROM public.group_private_messages;
    v_res := v_res || jsonb_build_object('group_private_messages', v_cnt);
  END IF;

  RETURN v_res;
END;
$$;

-- Safe ordered cleanup of legacy group records inside transaction
-- Preserves users, admins, staff permissions, wallets, star settings, and marquee settings.
DO $$
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);
  PERFORM set_config('testhub.internal_uid_migration', 'on', true);

  IF to_regclass('public.group_private_messages') IS NOT NULL THEN
    DELETE FROM public.group_private_messages;
  END IF;
  IF to_regclass('public.group_daily_proof_attempts') IS NOT NULL THEN
    DELETE FROM public.group_daily_proof_attempts;
  END IF;
  IF to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    DELETE FROM public.group_daily_proofs;
  END IF;
  IF to_regclass('public.group_app_tasks') IS NOT NULL THEN
    DELETE FROM public.group_app_tasks;
  END IF;
  IF to_regclass('public.group_apps') IS NOT NULL THEN
    DELETE FROM public.group_apps;
  END IF;
  IF to_regclass('public.daily_proofs') IS NOT NULL THEN
    DELETE FROM public.daily_proofs;
  END IF;
  IF to_regclass('public.shared_sessions') IS NOT NULL THEN
    DELETE FROM public.shared_sessions;
  END IF;
  IF to_regclass('public.exchange_requests') IS NOT NULL THEN
    DELETE FROM public.exchange_requests;
  END IF;
  IF to_regclass('public.group_members') IS NOT NULL THEN
    DELETE FROM public.group_members;
  END IF;
  IF to_regclass('public.app_fingerprints') IS NOT NULL THEN
    DELETE FROM public.app_fingerprints;
  END IF;
  IF to_regclass('public.test_groups') IS NOT NULL THEN
    DELETE FROM public.test_groups;
  END IF;
  -- Remove old group-era cards (cards created prior to individual system, without individual tasks)
  IF to_regclass('public.cards') IS NOT NULL THEN
    DELETE FROM public.cards c
    WHERE NOT EXISTS (
      SELECT 1 FROM public.individual_test_tasks t WHERE t.card_id = c.id
    )
    AND c.id IN (SELECT id FROM backup_legacy_20261204.cards);
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.restore_legacy_testhub_snapshot()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  PERFORM set_config('testhub.internal_call', 'on', true);

  IF to_regclass('backup_legacy_20261204.cards') IS NOT NULL THEN
    INSERT INTO public.cards SELECT * FROM backup_legacy_20261204.cards ON CONFLICT DO NOTHING;
  END IF;
  IF to_regclass('backup_legacy_20261204.test_groups') IS NOT NULL THEN
    INSERT INTO public.test_groups SELECT * FROM backup_legacy_20261204.test_groups ON CONFLICT DO NOTHING;
  END IF;
  IF to_regclass('backup_legacy_20261204.group_members') IS NOT NULL THEN
    INSERT INTO public.group_members SELECT * FROM backup_legacy_20261204.group_members ON CONFLICT DO NOTHING;
  END IF;
  IF to_regclass('backup_legacy_20261204.group_apps') IS NOT NULL THEN
    INSERT INTO public.group_apps SELECT * FROM backup_legacy_20261204.group_apps ON CONFLICT DO NOTHING;
  END IF;
  IF to_regclass('backup_legacy_20261204.group_app_tasks') IS NOT NULL THEN
    INSERT INTO public.group_app_tasks SELECT * FROM backup_legacy_20261204.group_app_tasks ON CONFLICT DO NOTHING;
  END IF;
  IF to_regclass('backup_legacy_20261204.group_daily_proofs') IS NOT NULL THEN
    INSERT INTO public.group_daily_proofs SELECT * FROM backup_legacy_20261204.group_daily_proofs ON CONFLICT DO NOTHING;
  END IF;
  IF to_regclass('backup_legacy_20261204.group_daily_proof_attempts') IS NOT NULL THEN
    INSERT INTO public.group_daily_proof_attempts SELECT * FROM backup_legacy_20261204.group_daily_proof_attempts ON CONFLICT DO NOTHING;
  END IF;
  IF to_regclass('backup_legacy_20261204.group_private_messages') IS NOT NULL THEN
    INSERT INTO public.group_private_messages SELECT * FROM backup_legacy_20261204.group_private_messages ON CONFLICT DO NOTHING;
  END IF;

  RETURN jsonb_build_object('restored', true);
END;
$$;

REVOKE ALL ON FUNCTION public.get_legacy_cleanup_preview() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_legacy_cleanup_preview() TO authenticated;

REVOKE ALL ON FUNCTION public.restore_legacy_testhub_snapshot() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.restore_legacy_testhub_snapshot() TO authenticated;

NOTIFY pgrst, 'reload schema';
