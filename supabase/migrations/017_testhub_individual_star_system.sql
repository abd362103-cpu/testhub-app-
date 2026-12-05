-- ============================================================================
-- TestHub Migration 017: Individual Star-Based App Testing Platform
-- ============================================================================
-- Replaces the legacy 15-member group runtime with an independent individual
-- testing economy powered by:
--   1. Admin-configurable star system settings
--   2. Atomic user wallets & immutable escrow/transfer ledger
--   3. Individual app cards (multi-app publishing, darkened insufficient-balance
--      state, 3-day grace card deletion, >3-violation account freezing)
--   4. Two-phase 14-day testing tasks (Download proof -> Daily UTC proofs)
--   5. Private 'proofs' Storage bucket with strict participant-only RLS
--   6. Server-authoritative missed-day penalties, star transfers & badge awards
--   7. Admin governance controls (settings, unfreeze, restore, ledger, audit)
--   8. Updated Firebase UID reconciliation covering all new tables
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE OR REPLACE FUNCTION public.firebase_uid()
RETURNS text
LANGUAGE sql
STABLE
AS $$
  SELECT COALESCE(
    NULLIF(auth.jwt() ->> 'sub', ''),
    NULLIF(auth.jwt() ->> 'user_id', '')
  );
$$;

CREATE OR REPLACE FUNCTION public.is_app_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = public.firebase_uid()
      AND COALESCE(u.is_admin, false) = true
      AND COALESCE(u.is_banned, false) = false
  );
$$;

-- ============================================================================
-- SECTION 1: Ensure Governance & Trust Columns on public.users
-- ============================================================================

ALTER TABLE public.users
  ADD COLUMN IF NOT EXISTS is_verified_badge boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS staff_role text NOT NULL DEFAULT 'user',
  ADD COLUMN IF NOT EXISTS staff_permissions jsonb NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS trust_score integer NOT NULL DEFAULT 100,
  ADD COLUMN IF NOT EXISTS negative_notes_count integer NOT NULL DEFAULT 0;

DO $$
DECLARE
  v_data_type text;
BEGIN
  SELECT c.data_type
  INTO v_data_type
  FROM information_schema.columns c
  WHERE c.table_schema = 'public'
    AND c.table_name = 'users'
    AND c.column_name = 'user_badges';

  IF v_data_type IS NULL THEN
    ALTER TABLE public.users
      ADD COLUMN user_badges jsonb NOT NULL DEFAULT '[]'::jsonb;
  ELSIF v_data_type = 'ARRAY' THEN
    ALTER TABLE public.users ALTER COLUMN user_badges DROP DEFAULT;
    ALTER TABLE public.users
      ALTER COLUMN user_badges TYPE jsonb
      USING COALESCE(to_jsonb(user_badges), '[]'::jsonb);
    UPDATE public.users SET user_badges = '[]'::jsonb WHERE user_badges IS NULL;
    ALTER TABLE public.users ALTER COLUMN user_badges SET DEFAULT '[]'::jsonb;
    ALTER TABLE public.users ALTER COLUMN user_badges SET NOT NULL;
  ELSE
    UPDATE public.users SET user_badges = '[]'::jsonb WHERE user_badges IS NULL;
    ALTER TABLE public.users ALTER COLUMN user_badges SET DEFAULT '[]'::jsonb;
    ALTER TABLE public.users ALTER COLUMN user_badges SET NOT NULL;
  END IF;
END $$;

-- ============================================================================
-- SECTION 2: Admin-Configurable Star System Settings
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.star_system_settings (
  id integer PRIMARY KEY CHECK (id = 1),
  publish_reward_stars integer NOT NULL DEFAULT 5 CHECK (publish_reward_stars >= 0 AND publish_reward_stars <= 1000),
  download_proof_reward_stars integer NOT NULL DEFAULT 3 CHECK (download_proof_reward_stars >= 0 AND download_proof_reward_stars <= 1000),
  daily_proof_reward_stars integer NOT NULL DEFAULT 1 CHECK (daily_proof_reward_stars >= 0 AND daily_proof_reward_stars <= 1000),
  missed_day_penalty_stars integer NOT NULL DEFAULT 2 CHECK (missed_day_penalty_stars >= 0 AND missed_day_penalty_stars <= 1000),
  commitment_bonus_stars integer NOT NULL DEFAULT 5 CHECK (commitment_bonus_stars >= 0 AND commitment_bonus_stars <= 1000),
  commitment_points_per_clean_run integer NOT NULL DEFAULT 10 CHECK (commitment_points_per_clean_run >= 1 AND commitment_points_per_clean_run <= 1000),
  grace_days_before_card_delete integer NOT NULL DEFAULT 3 CHECK (grace_days_before_card_delete >= 1 AND grace_days_before_card_delete <= 30),
  max_violations_before_freeze integer NOT NULL DEFAULT 3 CHECK (max_violations_before_freeze >= 1 AND max_violations_before_freeze <= 50),
  testing_duration_days integer NOT NULL DEFAULT 14 CHECK (testing_duration_days >= 1 AND testing_duration_days <= 60),
  badge_rules jsonb NOT NULL DEFAULT '{
    "committed_tester_points": 10,
    "trusted_tester_points": 30,
    "testing_expert_points": 60,
    "zero_violation_runs": 1
  }'::jsonb,
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by text
);

INSERT INTO public.star_system_settings (id)
VALUES (1)
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.star_system_settings ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS star_system_settings_select_all ON public.star_system_settings;
CREATE POLICY star_system_settings_select_all ON public.star_system_settings
  FOR SELECT
  TO anon, authenticated
  USING (true);

DROP POLICY IF EXISTS star_system_settings_admin_update ON public.star_system_settings;
CREATE POLICY star_system_settings_admin_update ON public.star_system_settings
  FOR UPDATE
  TO authenticated
  USING (public.is_app_admin())
  WITH CHECK (public.is_app_admin());

REVOKE ALL ON TABLE public.star_system_settings FROM PUBLIC;
GRANT SELECT ON TABLE public.star_system_settings TO anon, authenticated;

-- ============================================================================
-- SECTION 3: User Wallets & Freeze Controls
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.user_wallets (
  user_id text PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
  available_stars integer NOT NULL DEFAULT 0 CHECK (available_stars >= 0),
  reserved_stars integer NOT NULL DEFAULT 0 CHECK (reserved_stars >= 0),
  total_earned_stars integer NOT NULL DEFAULT 0 CHECK (total_earned_stars >= 0),
  total_spent_stars integer NOT NULL DEFAULT 0 CHECK (total_spent_stars >= 0),
  total_penalties_paid integer NOT NULL DEFAULT 0 CHECK (total_penalties_paid >= 0),
  total_penalties_received integer NOT NULL DEFAULT 0 CHECK (total_penalties_received >= 0),
  violations_count integer NOT NULL DEFAULT 0 CHECK (violations_count >= 0),
  commitment_points integer NOT NULL DEFAULT 0 CHECK (commitment_points >= 0),
  negative_notes_count integer NOT NULL DEFAULT 0 CHECK (negative_notes_count >= 0),
  is_frozen boolean NOT NULL DEFAULT false,
  freeze_reason text,
  frozen_at timestamptz,
  frozen_by text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- Seed wallets for all existing registered users idempotently
INSERT INTO public.user_wallets (user_id)
SELECT u.id FROM public.users u
ON CONFLICT (user_id) DO NOTHING;

ALTER TABLE public.user_wallets ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS user_wallets_select_own_or_admin ON public.user_wallets;
CREATE POLICY user_wallets_select_own_or_admin ON public.user_wallets
  FOR SELECT
  TO authenticated
  USING (user_id = public.firebase_uid() OR public.is_app_admin());

REVOKE ALL ON TABLE public.user_wallets FROM PUBLIC;
GRANT SELECT ON TABLE public.user_wallets TO authenticated;

-- Helper: Ensure wallet exists and return locked row
CREATE OR REPLACE FUNCTION public.ensure_user_wallet(p_user_id text)
RETURNS public.user_wallets
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_wallet public.user_wallets%ROWTYPE;
BEGIN
  IF p_user_id IS NULL OR trim(p_user_id) = '' THEN
    RAISE EXCEPTION 'Invalid user id for wallet';
  END IF;

  INSERT INTO public.user_wallets (user_id)
  VALUES (p_user_id)
  ON CONFLICT (user_id) DO NOTHING;

  SELECT *
  INTO v_wallet
  FROM public.user_wallets
  WHERE user_id = p_user_id
  FOR UPDATE;

  RETURN v_wallet;
END;
$$;

CREATE OR REPLACE FUNCTION public.is_user_unfrozen_and_active(p_user_id text DEFAULT public.firebase_uid())
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ok boolean := false;
BEGIN
  IF p_user_id IS NULL OR trim(p_user_id) = '' THEN
    RETURN false;
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    LEFT JOIN public.user_wallets w ON w.user_id = u.id
    WHERE u.id = p_user_id
      AND COALESCE(u.is_banned, false) = false
      AND COALESCE(u.is_restricted, false) = false
      AND COALESCE(w.is_frozen, false) = false
  ) INTO v_ok;

  RETURN v_ok;
END;
$$;

-- ============================================================================
-- SECTION 4: Extend public.cards for Individual Testing Economy
-- ============================================================================

-- Remove legacy 15-member group enforcement triggers & fixed range constraints
DROP TRIGGER IF EXISTS trg_cards_enforce_fixed_15 ON public.cards;
DROP TRIGGER IF EXISTS trg_cards_guard_group_lifecycle ON public.cards;
ALTER TABLE public.cards DROP CONSTRAINT IF EXISTS chk_cards_required_testers_range;

ALTER TABLE public.cards
  ADD COLUMN IF NOT EXISTS local_code text,
  ADD COLUMN IF NOT EXISTS local_url text,
  ADD COLUMN IF NOT EXISTS shareable_url text,
  ADD COLUMN IF NOT EXISTS package_name text,
  ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'available',
  ADD COLUMN IF NOT EXISTS reward_stars_snapshot integer NOT NULL DEFAULT 17,
  ADD COLUMN IF NOT EXISTS download_reward_snapshot integer NOT NULL DEFAULT 3,
  ADD COLUMN IF NOT EXISTS daily_reward_snapshot integer NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS insufficient_balance_since timestamptz,
  ADD COLUMN IF NOT EXISTS deleted_reason text,
  ADD COLUMN IF NOT EXISTS deleted_at timestamptz,
  ADD COLUMN IF NOT EXISTS deleted_by text,
  ADD COLUMN IF NOT EXISTS active_testers_count integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS completed_testers_count integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS max_daily_days integer NOT NULL DEFAULT 14,
  ADD COLUMN IF NOT EXISTS is_group_only boolean NOT NULL DEFAULT false;

DO $$
DECLARE
  v_col text;
BEGIN
  FOREACH v_col IN ARRAY ARRAY['local_code', 'local_url', 'shareable_url'] LOOP
    IF EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'cards'
        AND column_name = v_col AND is_nullable = 'NO'
    ) THEN
      EXECUTE format('ALTER TABLE public.cards ALTER COLUMN %I DROP NOT NULL', v_col);
    END IF;
  END LOOP;
END $$;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_cards_individual_status'
      AND conrelid = 'public.cards'::regclass
  ) THEN
    ALTER TABLE public.cards
      ADD CONSTRAINT chk_cards_individual_status
      CHECK (status IN ('available', 'testing', 'completed', 'insufficient_balance', 'suspended', 'deleted_violations')) NOT VALID;
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_cards_individual_status_created
  ON public.cards (status, is_pinned DESC, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_cards_owner_status
  ON public.cards (owner_id, status);

-- Lock direct client inserts so all new cards go through publish_individual_card_atomic
DROP POLICY IF EXISTS cards_insert_owner ON public.cards;
CREATE POLICY cards_insert_owner ON public.cards
  FOR INSERT
  TO authenticated
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

DROP POLICY IF EXISTS cards_select_public_or_owner ON public.cards;
CREATE POLICY cards_select_public_or_owner ON public.cards
  FOR SELECT
  TO anon, authenticated
  USING (
    public.is_app_admin()
    OR owner_id = public.firebase_uid()
    OR (
      COALESCE(status, 'available') <> 'deleted_violations'
      AND COALESCE(is_suspended, false) = false
      AND COALESCE(is_group_only, false) = false
    )
  );

-- ============================================================================
-- SECTION 5: Individual Testing Tasks, Proofs, Violations, Ledger & Audit Logs
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.individual_test_tasks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  card_id text NOT NULL REFERENCES public.cards(id) ON DELETE CASCADE,
  app_owner_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  tester_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'pending_steps'
    CHECK (status IN (
      'pending_steps',
      'awaiting_download_proof',
      'active',
      'completed',
      'paused_insufficient_balance',
      'cancelled',
      'deleted_card'
    )),
  google_group_joined boolean NOT NULL DEFAULT false,
  web_opt_in_completed boolean NOT NULL DEFAULT false,
  download_link_clicked boolean NOT NULL DEFAULT false,
  google_group_joined_at timestamptz,
  web_opt_in_completed_at timestamptz,
  download_link_clicked_at timestamptz,
  download_proof_status text NOT NULL DEFAULT 'not_submitted'
    CHECK (download_proof_status IN ('not_submitted', 'pending', 'accepted', 'rejected')),
  download_proof_rewarded boolean NOT NULL DEFAULT false,
  download_reward_stars integer NOT NULL DEFAULT 3 CHECK (download_reward_stars >= 0),
  daily_reward_stars integer NOT NULL DEFAULT 1 CHECK (daily_reward_stars >= 0),
  reserved_stars_total integer NOT NULL DEFAULT 17 CHECK (reserved_stars_total >= 0),
  reserved_stars_remaining integer NOT NULL DEFAULT 17 CHECK (reserved_stars_remaining >= 0),
  total_reward_paid integer NOT NULL DEFAULT 0 CHECK (total_reward_paid >= 0),
  days_completed integer NOT NULL DEFAULT 0 CHECK (days_completed >= 0 AND days_completed <= 60),
  target_days integer NOT NULL DEFAULT 14 CHECK (target_days >= 1 AND target_days <= 60),
  violations_count integer NOT NULL DEFAULT 0 CHECK (violations_count >= 0),
  testing_started_at timestamptz,
  testing_ends_at timestamptz,
  last_settled_utc_date date,
  commitment_rewarded boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT chk_individual_task_distinct_users CHECK (app_owner_id <> tester_id),
  CONSTRAINT uq_individual_task_card_tester UNIQUE (card_id, tester_id)
);

CREATE INDEX IF NOT EXISTS idx_ind_tasks_tester_status
  ON public.individual_test_tasks (tester_id, status, updated_at DESC);

CREATE INDEX IF NOT EXISTS idx_ind_tasks_owner_status
  ON public.individual_test_tasks (app_owner_id, status, updated_at DESC);

CREATE INDEX IF NOT EXISTS idx_ind_tasks_card
  ON public.individual_test_tasks (card_id, status);

ALTER TABLE public.individual_test_tasks ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS ind_tasks_select_participant_or_admin ON public.individual_test_tasks;
CREATE POLICY ind_tasks_select_participant_or_admin ON public.individual_test_tasks
  FOR SELECT
  TO authenticated
  USING (
    tester_id = public.firebase_uid()
    OR app_owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );

REVOKE ALL ON TABLE public.individual_test_tasks FROM PUBLIC;
GRANT SELECT ON TABLE public.individual_test_tasks TO authenticated;

CREATE TABLE IF NOT EXISTS public.individual_proofs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  task_id uuid NOT NULL REFERENCES public.individual_test_tasks(id) ON DELETE CASCADE,
  card_id text NOT NULL REFERENCES public.cards(id) ON DELETE CASCADE,
  app_owner_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  tester_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  proof_kind text NOT NULL CHECK (proof_kind IN ('download', 'daily')),
  proof_utc_date date NOT NULL DEFAULT (now() AT TIME ZONE 'UTC')::date,
  day_number integer,
  storage_path text NOT NULL,
  file_hash text NOT NULL,
  tester_note text,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'rejected')),
  attempt_number integer NOT NULL DEFAULT 1 CHECK (attempt_number >= 1),
  rejection_reason text,
  reward_stars_paid integer NOT NULL DEFAULT 0 CHECK (reward_stars_paid >= 0),
  submitted_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  reviewed_by text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT chk_ind_proof_distinct_users CHECK (app_owner_id <> tester_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_ind_proof_download_per_task
  ON public.individual_proofs (task_id)
  WHERE proof_kind = 'download';

CREATE UNIQUE INDEX IF NOT EXISTS uq_ind_proof_daily_per_utc_date
  ON public.individual_proofs (task_id, proof_utc_date)
  WHERE proof_kind = 'daily';

CREATE UNIQUE INDEX IF NOT EXISTS uq_ind_proof_no_duplicate_hash
  ON public.individual_proofs (task_id, file_hash)
  WHERE status <> 'rejected';

CREATE INDEX IF NOT EXISTS idx_ind_proofs_owner_status
  ON public.individual_proofs (app_owner_id, status, submitted_at DESC);

CREATE INDEX IF NOT EXISTS idx_ind_proofs_tester_status
  ON public.individual_proofs (tester_id, status, submitted_at DESC);

CREATE INDEX IF NOT EXISTS idx_ind_proofs_storage_path
  ON public.individual_proofs (storage_path);

ALTER TABLE public.individual_proofs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS ind_proofs_select_participant_or_admin ON public.individual_proofs;
CREATE POLICY ind_proofs_select_participant_or_admin ON public.individual_proofs
  FOR SELECT
  TO authenticated
  USING (
    tester_id = public.firebase_uid()
    OR app_owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );

REVOKE ALL ON TABLE public.individual_proofs FROM PUBLIC;
GRANT SELECT ON TABLE public.individual_proofs TO authenticated;

CREATE TABLE IF NOT EXISTS public.individual_proof_attempts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  proof_id uuid NOT NULL REFERENCES public.individual_proofs(id) ON DELETE CASCADE,
  task_id uuid NOT NULL REFERENCES public.individual_test_tasks(id) ON DELETE CASCADE,
  attempt_number integer NOT NULL CHECK (attempt_number >= 1),
  proof_kind text NOT NULL CHECK (proof_kind IN ('download', 'daily')),
  storage_path text NOT NULL,
  file_hash text NOT NULL,
  tester_note text,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'rejected')),
  rejection_reason text,
  submitted_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  reviewed_by text
);

ALTER TABLE public.individual_proof_attempts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS ind_proof_attempts_select_participant_or_admin ON public.individual_proof_attempts;
CREATE POLICY ind_proof_attempts_select_participant_or_admin ON public.individual_proof_attempts
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.individual_proofs p
      WHERE p.id = individual_proof_attempts.proof_id
        AND (
          p.tester_id = public.firebase_uid()
          OR p.app_owner_id = public.firebase_uid()
          OR public.is_app_admin()
        )
    )
  );

REVOKE ALL ON TABLE public.individual_proof_attempts FROM PUBLIC;
GRANT SELECT ON TABLE public.individual_proof_attempts TO authenticated;

CREATE TABLE IF NOT EXISTS public.star_transactions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  counterparty_user_id text REFERENCES public.users(id) ON DELETE SET NULL,
  card_id text REFERENCES public.cards(id) ON DELETE SET NULL,
  task_id uuid REFERENCES public.individual_test_tasks(id) ON DELETE SET NULL,
  proof_id uuid REFERENCES public.individual_proofs(id) ON DELETE SET NULL,
  tx_type text NOT NULL CHECK (tx_type IN (
    'publish_bonus',
    'escrow_reserve',
    'escrow_release',
    'download_reward',
    'daily_reward',
    'missed_day_penalty_out',
    'missed_day_penalty_in',
    'commitment_bonus',
    'admin_adjustment'
  )),
  stars_delta integer NOT NULL,
  reserved_delta integer NOT NULL DEFAULT 0,
  balance_after integer NOT NULL CHECK (balance_after >= 0),
  reserved_after integer NOT NULL CHECK (reserved_after >= 0),
  reason text NOT NULL,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  idempotency_key text UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_star_tx_user_created
  ON public.star_transactions (user_id, created_at DESC);

ALTER TABLE public.star_transactions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS star_transactions_select_own_or_admin ON public.star_transactions;
CREATE POLICY star_transactions_select_own_or_admin ON public.star_transactions
  FOR SELECT
  TO authenticated
  USING (
    user_id = public.firebase_uid()
    OR counterparty_user_id = public.firebase_uid()
    OR public.is_app_admin()
  );

REVOKE ALL ON TABLE public.star_transactions FROM PUBLIC;
GRANT SELECT ON TABLE public.star_transactions TO authenticated;

CREATE TABLE IF NOT EXISTS public.star_transfers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  from_user_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  to_user_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  card_id text REFERENCES public.cards(id) ON DELETE SET NULL,
  task_id uuid REFERENCES public.individual_test_tasks(id) ON DELETE SET NULL,
  proof_id uuid REFERENCES public.individual_proofs(id) ON DELETE SET NULL,
  transfer_type text NOT NULL CHECK (transfer_type IN (
    'download_reward',
    'daily_reward',
    'missed_day_penalty',
    'admin_transfer'
  )),
  stars_amount integer NOT NULL CHECK (stars_amount > 0),
  reason text NOT NULL,
  idempotency_key text UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT chk_star_transfer_distinct CHECK (from_user_id <> to_user_id)
);

CREATE INDEX IF NOT EXISTS idx_star_transfers_participants
  ON public.star_transfers (from_user_id, to_user_id, created_at DESC);

ALTER TABLE public.star_transfers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS star_transfers_select_participant_or_admin ON public.star_transfers;
CREATE POLICY star_transfers_select_participant_or_admin ON public.star_transfers
  FOR SELECT
  TO authenticated
  USING (
    from_user_id = public.firebase_uid()
    OR to_user_id = public.firebase_uid()
    OR public.is_app_admin()
  );

REVOKE ALL ON TABLE public.star_transfers FROM PUBLIC;
GRANT SELECT ON TABLE public.star_transfers TO authenticated;

CREATE TABLE IF NOT EXISTS public.user_violations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id text NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  beneficiary_owner_id text REFERENCES public.users(id) ON DELETE SET NULL,
  card_id text REFERENCES public.cards(id) ON DELETE SET NULL,
  task_id uuid REFERENCES public.individual_test_tasks(id) ON DELETE SET NULL,
  violation_date date NOT NULL,
  violation_type text NOT NULL CHECK (violation_type IN (
    'missed_daily_proof',
    'insufficient_balance_grace_expired'
  )),
  penalty_stars_deducted integer NOT NULL DEFAULT 0 CHECK (penalty_stars_deducted >= 0),
  penalty_stars_transferred integer NOT NULL DEFAULT 0 CHECK (penalty_stars_transferred >= 0),
  reason text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_user_violation_idempotent UNIQUE (task_id, violation_date, violation_type)
);

CREATE INDEX IF NOT EXISTS idx_user_violations_user_created
  ON public.user_violations (user_id, created_at DESC);

ALTER TABLE public.user_violations ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS user_violations_select_participant_or_admin ON public.user_violations;
CREATE POLICY user_violations_select_participant_or_admin ON public.user_violations
  FOR SELECT
  TO authenticated
  USING (
    user_id = public.firebase_uid()
    OR beneficiary_owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );

REVOKE ALL ON TABLE public.user_violations FROM PUBLIC;
GRANT SELECT ON TABLE public.user_violations TO authenticated;

CREATE TABLE IF NOT EXISTS public.admin_audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id text NOT NULL,
  action_type text NOT NULL,
  target_user_id text,
  target_card_id text,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_admin_audit_logs_created
  ON public.admin_audit_logs (created_at DESC);

ALTER TABLE public.admin_audit_logs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS admin_audit_logs_select_admin ON public.admin_audit_logs;
CREATE POLICY admin_audit_logs_select_admin ON public.admin_audit_logs
  FOR SELECT
  TO authenticated
  USING (public.is_app_admin());

REVOKE ALL ON TABLE public.admin_audit_logs FROM PUBLIC;
GRANT SELECT ON TABLE public.admin_audit_logs TO authenticated;

-- ============================================================================
-- SECTION 6: Private Storage Security for 'proofs' Bucket
-- ============================================================================

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES
  ('public-assets', 'public-assets', true, 5242880, ARRAY['image/png', 'image/jpeg', 'image/webp']),
  ('proofs', 'proofs', false, 5242880, ARRAY['image/png', 'image/jpeg', 'image/webp']),
  ('chat-uploads', 'chat-uploads', false, 5242880, ARRAY['image/png', 'image/jpeg', 'image/webp']),
  ('group-proofs', 'group-proofs', false, 5242880, ARRAY['image/png', 'image/jpeg', 'image/webp'])
ON CONFLICT (id) DO UPDATE SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "testhub_storage_public_read" ON storage.objects;
DROP POLICY IF EXISTS testhub_storage_public_read ON storage.objects;
CREATE POLICY testhub_storage_public_read ON storage.objects
  FOR SELECT
  TO anon, authenticated
  USING (bucket_id = 'public-assets');

DROP POLICY IF EXISTS "testhub_storage_auth_upload" ON storage.objects;
CREATE POLICY "testhub_storage_auth_upload" ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id IN ('public-assets', 'chat-uploads')
    AND public.firebase_uid() IS NOT NULL
    AND (storage.foldername(name))[1] = public.firebase_uid()
  );

DROP POLICY IF EXISTS "testhub_storage_owner_update" ON storage.objects;
CREATE POLICY "testhub_storage_owner_update" ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (
    bucket_id IN ('public-assets', 'chat-uploads')
    AND (
      (storage.foldername(name))[1] = public.firebase_uid()
      OR public.is_app_admin()
    )
  );

DROP POLICY IF EXISTS "testhub_storage_owner_delete" ON storage.objects;
CREATE POLICY "testhub_storage_owner_delete" ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id IN ('public-assets', 'chat-uploads')
    AND (
      (storage.foldername(name))[1] = public.firebase_uid()
      OR public.is_app_admin()
    )
  );

DROP POLICY IF EXISTS testhub_proofs_private_select ON storage.objects;
CREATE POLICY testhub_proofs_private_select ON storage.objects
  FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'proofs'
    AND (
      public.is_app_admin()
      OR (storage.foldername(name))[1] = public.firebase_uid()
      OR EXISTS (
        SELECT 1
        FROM public.individual_proofs ip
        WHERE ip.storage_path = name
          AND (ip.tester_id = public.firebase_uid() OR ip.app_owner_id = public.firebase_uid())
      )
      OR EXISTS (
        SELECT 1
        FROM public.individual_proof_attempts ipa
        JOIN public.individual_proofs ip ON ip.id = ipa.proof_id
        WHERE ipa.storage_path = name
          AND (ip.tester_id = public.firebase_uid() OR ip.app_owner_id = public.firebase_uid())
      )
    )
  );

DROP POLICY IF EXISTS testhub_proofs_private_insert ON storage.objects;
CREATE POLICY testhub_proofs_private_insert ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'proofs'
    AND public.firebase_uid() IS NOT NULL
    AND public.is_user_unfrozen_and_active(public.firebase_uid())
    AND (storage.foldername(name))[1] = public.firebase_uid()
  );

DROP POLICY IF EXISTS testhub_proofs_private_delete ON storage.objects;
CREATE POLICY testhub_proofs_private_delete ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'proofs'
    AND (
      public.is_app_admin()
      OR (storage.foldername(name))[1] = public.firebase_uid()
    )
  );

-- ============================================================================
-- SECTION 7: Internal Balance Refresh & Commitment Badge Evaluators
-- ============================================================================

CREATE OR REPLACE FUNCTION public.refresh_owner_cards_balance_status(p_owner_id text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_required integer;
BEGIN
  IF p_owner_id IS NULL THEN
    RETURN;
  END IF;

  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  SELECT * INTO v_wallet FROM public.user_wallets WHERE user_id = p_owner_id;
  IF v_wallet.user_id IS NULL THEN
    RETURN;
  END IF;

  v_required := COALESCE(v_settings.download_proof_reward_stars, 3)
              + (COALESCE(v_settings.testing_duration_days, 14) * COALESCE(v_settings.daily_proof_reward_stars, 1));

  IF v_wallet.available_stars >= v_required AND NOT v_wallet.is_frozen THEN
    UPDATE public.cards
    SET status = CASE WHEN COALESCE(active_testers_count, 0) > 0 THEN 'testing' ELSE 'available' END,
        insufficient_balance_since = NULL,
        is_paused = false
    WHERE owner_id = p_owner_id
      AND status = 'insufficient_balance'
      AND COALESCE(is_suspended, false) = false;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.evaluate_user_commitment_badges(p_user_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_clean_runs integer := 0;
  v_badges text[] := ARRAY[]::text[];
  v_existing_badges jsonb := '[]'::jsonb;
  v_b text;
  v_pts integer := 0;
  v_committed_req integer := 10;
  v_trusted_req integer := 30;
  v_expert_req integer := 60;
  v_zero_req integer := 1;
BEGIN
  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  SELECT * INTO v_wallet FROM public.user_wallets WHERE user_id = p_user_id;
  SELECT COALESCE(user_badges, '[]'::jsonb) INTO v_existing_badges FROM public.users WHERE id = p_user_id;

  IF NOT FOUND THEN
    RETURN '[]'::jsonb;
  END IF;

  v_pts := COALESCE(v_wallet.commitment_points, 0);
  v_committed_req := COALESCE((v_settings.badge_rules ->> 'committed_tester_points')::integer, 10);
  v_trusted_req := COALESCE((v_settings.badge_rules ->> 'trusted_tester_points')::integer, 30);
  v_expert_req := COALESCE((v_settings.badge_rules ->> 'testing_expert_points')::integer, 60);
  v_zero_req := COALESCE((v_settings.badge_rules ->> 'zero_violation_runs')::integer, 1);

  SELECT count(*)::integer INTO v_clean_runs
  FROM public.individual_test_tasks
  WHERE tester_id = p_user_id
    AND status = 'completed'
    AND violations_count = 0;

  -- Preserve existing manually granted non-auto badges
  FOR v_b IN SELECT jsonb_array_elements_text(COALESCE(v_existing_badges, '[]'::jsonb)) LOOP
    IF v_b IS NOT NULL AND trim(v_b) <> '' AND NOT (v_b = ANY(v_badges)) THEN
      v_badges := array_append(v_badges, v_b);
    END IF;
  END LOOP;

  IF v_pts >= v_committed_req AND NOT ('committed_tester' = ANY(v_badges)) THEN
    v_badges := array_append(v_badges, 'committed_tester');
  END IF;
  IF v_pts >= v_trusted_req AND NOT ('trusted_tester' = ANY(v_badges)) THEN
    v_badges := array_append(v_badges, 'trusted_tester');
  END IF;
  IF v_pts >= v_expert_req AND NOT ('testing_expert' = ANY(v_badges)) THEN
    v_badges := array_append(v_badges, 'testing_expert');
  END IF;
  IF v_clean_runs >= v_zero_req AND COALESCE(v_wallet.violations_count, 0) = 0 AND NOT ('zero_violations' = ANY(v_badges)) THEN
    v_badges := array_append(v_badges, 'zero_violations');
  END IF;

  UPDATE public.users
  SET user_badges = to_jsonb(v_badges),
      is_verified_badge = is_verified_badge OR (v_pts >= v_trusted_req)
  WHERE id = p_user_id;

  RETURN to_jsonb(v_badges);
END;
$$;

-- ============================================================================
-- SECTION 8: Core Business RPCs (Settings, Publishing, Tasks, Proofs, Settlement)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_star_system_settings()
RETURNS public.star_system_settings
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.star_system_settings%ROWTYPE;
BEGIN
  INSERT INTO public.star_system_settings (id) VALUES (1) ON CONFLICT (id) DO NOTHING;
  SELECT * INTO v_row FROM public.star_system_settings WHERE id = 1;
  RETURN v_row;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_update_star_system_settings(
  p_publish_reward_stars integer,
  p_download_proof_reward_stars integer,
  p_daily_proof_reward_stars integer,
  p_missed_day_penalty_stars integer,
  p_commitment_bonus_stars integer,
  p_commitment_points_per_clean_run integer,
  p_grace_days_before_card_delete integer,
  p_max_violations_before_freeze integer,
  p_testing_duration_days integer,
  p_badge_rules jsonb DEFAULT NULL
)
RETURNS public.star_system_settings
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_updated public.star_system_settings%ROWTYPE;
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  UPDATE public.star_system_settings
  SET publish_reward_stars = GREATEST(0, LEAST(1000, p_publish_reward_stars)),
      download_proof_reward_stars = GREATEST(0, LEAST(1000, p_download_proof_reward_stars)),
      daily_proof_reward_stars = GREATEST(0, LEAST(1000, p_daily_proof_reward_stars)),
      missed_day_penalty_stars = GREATEST(0, LEAST(1000, p_missed_day_penalty_stars)),
      commitment_bonus_stars = GREATEST(0, LEAST(1000, p_commitment_bonus_stars)),
      commitment_points_per_clean_run = GREATEST(1, LEAST(1000, p_commitment_points_per_clean_run)),
      grace_days_before_card_delete = GREATEST(1, LEAST(30, p_grace_days_before_card_delete)),
      max_violations_before_freeze = GREATEST(1, LEAST(50, p_max_violations_before_freeze)),
      testing_duration_days = GREATEST(1, LEAST(60, p_testing_duration_days)),
      badge_rules = COALESCE(p_badge_rules, badge_rules),
      updated_at = now(),
      updated_by = v_caller
  WHERE id = 1
  RETURNING * INTO v_updated;

  INSERT INTO public.admin_audit_logs (actor_id, action_type, details)
  VALUES (
    COALESCE(v_caller, 'admin'),
    'update_star_settings',
    to_jsonb(v_updated)
  );

  RETURN v_updated;
END;
$$;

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
  v_uid text := public.firebase_uid();
  v_user public.users%ROWTYPE;
  v_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_card public.cards%ROWTYPE;
  v_clean_card_id text := COALESCE(NULLIF(trim(p_card_id), ''), 'card_' || extract(epoch from now())::bigint::text || '_' || substr(md5(random()::text), 1, 6));
  v_pkg text;
  v_bonus integer;
  v_new_balance integer;
  v_tx_idempotency text;
  v_snapshot_reward integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  SELECT * INTO v_user FROM public.users WHERE id = v_uid;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'User profile not registered in database';
  END IF;

  IF COALESCE(v_user.is_banned, false) OR COALESCE(v_user.is_restricted, false) THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  v_wallet := public.ensure_user_wallet(v_uid);
  IF v_wallet.is_frozen THEN
    RAISE EXCEPTION 'Account frozen: حسابك مجمد بسبب تجاوز الحد الأقصى للمخالفات (%). يرجى مراجعة الإدارة.', COALESCE(v_wallet.freeze_reason, 'تجاوز حد المخالفات');
  END IF;

  IF trim(COALESCE(p_app_name, '')) = '' THEN
    RAISE EXCEPTION 'App name is required';
  END IF;

  IF trim(COALESCE(p_app_icon_url, '')) = '' OR p_app_icon_url ~* '^(data:|blob:)' THEN
    RAISE EXCEPTION 'Valid persisted app icon URL is required';
  END IF;

  IF p_group_url !~* '^https://groups\.google\.com/'
     OR p_web_opt_in_url !~* '^https://play\.google\.com/apps/testing/'
     OR p_download_url !~* '^https://play\.google\.com/store/apps/details\?id=' THEN
    RAISE EXCEPTION 'Invalid official Google testing URLs';
  END IF;

  v_pkg := COALESCE(
    NULLIF(trim(p_package_name), ''),
    substring(p_download_url from 'id=([a-zA-Z0-9_.]+)')
  );

  -- Idempotency check if retry submitted with the same p_card_id
  SELECT * INTO v_card FROM public.cards WHERE id = v_clean_card_id AND owner_id = v_uid;
  IF FOUND THEN
    SELECT * INTO v_wallet FROM public.user_wallets WHERE user_id = v_uid;
    RETURN jsonb_build_object(
      'card', to_jsonb(v_card),
      'wallet', to_jsonb(v_wallet),
      'bonus_awarded', 0
    );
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
    trim(p_app_icon_url),
    trim(p_app_name),
    14,
    0,
    0,
    trim(p_group_url),
    trim(p_web_opt_in_url),
    trim(p_download_url),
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
    UPDATE public.user_wallets
    SET available_stars = available_stars + v_bonus,
        total_earned_stars = total_earned_stars + v_bonus,
        updated_at = now()
    WHERE user_id = v_uid
    RETURNING available_stars INTO v_new_balance;

    INSERT INTO public.star_transactions (
      user_id, card_id, tx_type, stars_delta, reserved_delta, balance_after, reserved_after, reason, idempotency_key
    ) VALUES (
      v_uid,
      v_clean_card_id,
      'publish_bonus',
      v_bonus,
      0,
      v_new_balance,
      v_wallet.reserved_stars,
      'مكافأة نشر تطبيق جديد: ' || v_card.app_name,
      v_tx_idempotency
    ) ON CONFLICT (idempotency_key) DO NOTHING;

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
  END IF;

  PERFORM public.refresh_owner_cards_balance_status(v_uid);
  SELECT * INTO v_wallet FROM public.user_wallets WHERE user_id = v_uid;

  RETURN jsonb_build_object(
    'card', to_jsonb(v_card),
    'wallet', to_jsonb(v_wallet),
    'bonus_awarded', v_bonus
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.start_individual_test_task_atomic(p_card_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_tester_id text := public.firebase_uid();
  v_card public.cards%ROWTYPE;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_tester_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_existing public.individual_test_tasks%ROWTYPE;
  v_task public.individual_test_tasks%ROWTYPE;
  v_dl_reward integer;
  v_daily_reward integer;
  v_days integer;
  v_required_escrow integer;
  v_new_owner_avail integer;
  v_new_owner_res integer;
BEGIN
  IF v_tester_id IS NULL THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  SELECT * INTO v_card FROM public.cards WHERE id = p_card_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Application card not found';
  END IF;

  IF v_card.owner_id = v_tester_id THEN
    RAISE EXCEPTION 'Self-testing forbidden: لا يمكنك اختبار تطبيقك الشخصي';
  END IF;

  IF v_card.status = 'deleted_violations' THEN
    RAISE EXCEPTION 'Card deleted due to violations';
  END IF;

  IF COALESCE(v_card.is_suspended, false) OR v_card.status = 'suspended' THEN
    RAISE EXCEPTION 'Card is currently suspended';
  END IF;

  -- Return existing task idempotently if already started by this tester
  SELECT * INTO v_existing
  FROM public.individual_test_tasks
  WHERE card_id = p_card_id AND tester_id = v_tester_id
  FOR UPDATE;

  IF FOUND THEN
    RETURN jsonb_build_object(
      'started', true,
      'already_exists', true,
      'task', to_jsonb(v_existing)
    );
  END IF;

  v_tester_wallet := public.ensure_user_wallet(v_tester_id);
  IF NOT public.is_user_active_account() OR v_tester_wallet.is_frozen THEN
    RAISE EXCEPTION 'Account frozen or restricted: حسابك مجمد أو مقيد ولا يمكنك بدء اختبارات جديدة';
  END IF;

  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  v_dl_reward := COALESCE(v_settings.download_proof_reward_stars, 3);
  v_daily_reward := COALESCE(v_settings.daily_proof_reward_stars, 1);
  v_days := COALESCE(v_settings.testing_duration_days, 14);
  v_required_escrow := v_dl_reward + (v_days * v_daily_reward);

  v_owner_wallet := public.ensure_user_wallet(v_card.owner_id);

  IF v_owner_wallet.is_frozen THEN
    UPDATE public.cards
    SET status = 'suspended', is_paused = true
    WHERE id = v_card.id;
    RETURN jsonb_build_object(
      'started', false,
      'insufficient_balance', true,
      'message', 'حساب صاحب التطبيق مجمد حالياً بسبب المخالفات.'
    );
  END IF;

  IF v_owner_wallet.available_stars < v_required_escrow THEN
    UPDATE public.cards
    SET status = 'insufficient_balance',
        insufficient_balance_since = COALESCE(insufficient_balance_since, now()),
        is_paused = true
    WHERE id = v_card.id;

    INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
    VALUES (
      'notif_insuff_' || v_card.id || '_' || to_char(now() AT TIME ZONE 'UTC', 'YYYYMMDDHH24MI'),
      v_card.owner_id,
      'رصيد النجوم غير كافٍ لتشغيل بطاقة «' || v_card.app_name || '»',
      'حاول أحد المختبرين بدء اختبار تطبيقك لكن رصيدك المتاح (' || v_owner_wallet.available_stars || ') أقل من المطلوب (' || v_required_escrow || '). اشحن نجومك باختبار تطبيقات أخرى خلال ' || COALESCE(v_settings.grace_days_before_card_delete, 3) || ' أيام لتجنب حذف البطاقة.',
      'warning',
      false,
      now()
    ) ON CONFLICT DO NOTHING;

    RETURN jsonb_build_object(
      'started', false,
      'insufficient_balance', true,
      'required_stars', v_required_escrow,
      'available_stars', v_owner_wallet.available_stars,
      'message', 'تعذر بدء الاختبار لأن رصيد صاحب التطبيق من النجوم غير كافٍ حالياً، وتم إيقاف البطاقة وتعتيمها لحين توفر الرصيد.'
    );
  END IF;

  -- Lock escrow stars from owner available -> reserved
  UPDATE public.user_wallets
  SET available_stars = available_stars - v_required_escrow,
      reserved_stars = reserved_stars + v_required_escrow,
      updated_at = now()
  WHERE user_id = v_card.owner_id
  RETURNING available_stars, reserved_stars INTO v_new_owner_avail, v_new_owner_res;

  INSERT INTO public.individual_test_tasks (
    card_id,
    app_owner_id,
    tester_id,
    status,
    download_reward_stars,
    daily_reward_stars,
    reserved_stars_total,
    reserved_stars_remaining,
    target_days
  ) VALUES (
    v_card.id,
    v_card.owner_id,
    v_tester_id,
    'pending_steps',
    v_dl_reward,
    v_daily_reward,
    v_required_escrow,
    v_required_escrow,
    v_days
  )
  RETURNING * INTO v_task;

  INSERT INTO public.star_transactions (
    user_id, counterparty_user_id, card_id, task_id, tx_type,
    stars_delta, reserved_delta, balance_after, reserved_after, reason, idempotency_key
  ) VALUES (
    v_card.owner_id,
    v_tester_id,
    v_card.id,
    v_task.id,
    'escrow_reserve',
    -v_required_escrow,
    v_required_escrow,
    v_new_owner_avail,
    v_new_owner_res,
    'حجز نجوم ضمان لاختبار تطبيق «' || v_card.app_name || '»',
    'escrow_reserve_' || v_task.id::text
  );

  UPDATE public.cards
  SET joined_testers_count = COALESCE(joined_testers_count, 0) + 1,
      active_testers_count = COALESCE(active_testers_count, 0) + 1,
      status = CASE WHEN status IN ('available', 'completed') THEN 'testing' ELSE status END,
      insufficient_balance_since = NULL
  WHERE id = v_card.id;

  -- If remaining owner balance can't fund ANOTHER tester, don't kill current tasks, just check
  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_task_start_' || v_task.id::text,
    v_card.owner_id,
    'مختبر جديد بدأ اختبار «' || v_card.app_name || '»',
    'تم حجز ' || v_required_escrow || ' نجمة كضمان لاختبار تطبيقك لمدة ' || v_days || ' يوماً.',
    'info',
    false,
    now()
  ) ON CONFLICT DO NOTHING;

  RETURN jsonb_build_object(
    'started', true,
    'already_exists', false,
    'task', to_jsonb(v_task)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_individual_task_step_atomic(
  p_task_id uuid,
  p_step text
)
RETURNS public.individual_test_tasks
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := public.firebase_uid();
  v_task public.individual_test_tasks%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  SELECT * INTO v_task
  FROM public.individual_test_tasks
  WHERE id = p_task_id AND tester_id = v_uid
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Task not found for current tester';
  END IF;

  IF NOT public.is_user_unfrozen_and_active(v_uid) THEN
    RAISE EXCEPTION 'Account frozen or restricted';
  END IF;

  IF v_task.status IN ('cancelled', 'deleted_card', 'completed') THEN
    RAISE EXCEPTION 'Task is closed and cannot be modified';
  END IF;

  IF p_step = 'google_group' THEN
    UPDATE public.individual_test_tasks
    SET google_group_joined = true,
        google_group_joined_at = COALESCE(google_group_joined_at, now()),
        updated_at = now()
    WHERE id = p_task_id
    RETURNING * INTO v_task;
  ELSIF p_step = 'web_opt_in' THEN
    IF NOT v_task.google_group_joined THEN
      RAISE EXCEPTION 'Sequential guard: يجب الانضمام إلى Google Group أولاً';
    END IF;
    UPDATE public.individual_test_tasks
    SET web_opt_in_completed = true,
        web_opt_in_completed_at = COALESCE(web_opt_in_completed_at, now()),
        updated_at = now()
    WHERE id = p_task_id
    RETURNING * INTO v_task;
  ELSIF p_step = 'play_store_click' THEN
    IF NOT v_task.google_group_joined OR NOT v_task.web_opt_in_completed THEN
      RAISE EXCEPTION 'Sequential guard: يجب إكمال الانضمام للمجموعة والتسجيل كمختبر على الويب قبل فتح رابط المتجر';
    END IF;
    UPDATE public.individual_test_tasks
    SET download_link_clicked = true,
        download_link_clicked_at = COALESCE(download_link_clicked_at, now()),
        status = CASE WHEN status = 'pending_steps' THEN 'awaiting_download_proof' ELSE status END,
        updated_at = now()
    WHERE id = p_task_id
    RETURNING * INTO v_task;
  ELSE
    RAISE EXCEPTION 'Unknown step type: %', p_step;
  END IF;

  RETURN v_task;
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_individual_proof_atomic(
  p_task_id uuid,
  p_proof_kind text,
  p_storage_path text,
  p_file_hash text,
  p_note text DEFAULT NULL
)
RETURNS public.individual_proofs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := public.firebase_uid();
  v_now timestamptz := now();
  v_utc_date date := (v_now AT TIME ZONE 'UTC')::date;
  v_task public.individual_test_tasks%ROWTYPE;
  v_existing public.individual_proofs%ROWTYPE;
  v_proof public.individual_proofs%ROWTYPE;
  v_hash text := lower(trim(COALESCE(p_file_hash, '')));
  v_storage_ok boolean := false;
  v_dup_hash boolean := false;
  v_day_num integer;
  v_next_attempt integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  IF NOT public.is_user_unfrozen_and_active(v_uid) THEN
    RAISE EXCEPTION 'Account frozen or restricted: حسابك مجمد أو مقيد ولا يمكنك رفع إثباتات';
  END IF;

  IF p_proof_kind NOT IN ('download', 'daily') THEN
    RAISE EXCEPTION 'Invalid proof_kind';
  END IF;

  IF v_hash !~ '^[a-f0-9]{64}$' THEN
    RAISE EXCEPTION 'Invalid SHA-256 file hash';
  END IF;

  IF p_storage_path IS NULL
     OR trim(p_storage_path) = ''
     OR p_storage_path ~* '^(data:|blob:|https?://)'
     OR p_storage_path ~ '\.\.'
     OR split_part(p_storage_path, '/', 1) <> v_uid
     OR split_part(p_storage_path, '/', 2) <> p_task_id::text THEN
    RAISE EXCEPTION 'Invalid storage_path: must reside in private proofs bucket under <uid>/<task_id>/';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM storage.objects o
    WHERE o.bucket_id = 'proofs'
      AND o.name = p_storage_path
  ) INTO v_storage_ok;

  IF NOT v_storage_ok THEN
    RAISE EXCEPTION 'Storage file missing: ملف الإثبات غير موجود في حاوية proofs الخاصة';
  END IF;

  SELECT * INTO v_task
  FROM public.individual_test_tasks
  WHERE id = p_task_id AND tester_id = v_uid
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Task not found';
  END IF;

  IF v_task.status IN ('cancelled', 'deleted_card', 'completed', 'paused_insufficient_balance') THEN
    RAISE EXCEPTION 'Task status (%) does not accept new proofs', v_task.status;
  END IF;

  IF NOT (v_task.google_group_joined AND v_task.web_opt_in_completed AND v_task.download_link_clicked) THEN
    RAISE EXCEPTION 'Sequential guard: يجب إكمال خطوات Google Group و Opt-in وفتح رابط Google Play أولاً';
  END IF;

  -- Prevent reusing exact same screenshot hash across proofs on the same task
  SELECT EXISTS (
    SELECT 1 FROM public.individual_proofs
    WHERE task_id = p_task_id
      AND file_hash = v_hash
      AND status <> 'rejected'
  ) INTO v_dup_hash;

  IF v_dup_hash THEN
    RAISE EXCEPTION 'Duplicate screenshot rejected: لا يمكن إعادة استخدام نفس صورة الإثبات أكثر من مرة في نفس المهمة';
  END IF;

  IF p_proof_kind = 'download' THEN
    IF v_task.download_proof_status = 'accepted' THEN
      RAISE EXCEPTION 'Download proof already accepted';
    END IF;

    SELECT * INTO v_existing
    FROM public.individual_proofs
    WHERE task_id = p_task_id AND proof_kind = 'download'
    FOR UPDATE;

    IF FOUND THEN
      IF v_existing.status <> 'rejected' THEN
        RAISE EXCEPTION 'Download proof is currently pending review';
      END IF;
      v_next_attempt := v_existing.attempt_number + 1;
      UPDATE public.individual_proofs
      SET storage_path = p_storage_path,
          file_hash = v_hash,
          tester_note = NULLIF(trim(COALESCE(p_note, '')), ''),
          status = 'pending',
          attempt_number = v_next_attempt,
          rejection_reason = NULL,
          submitted_at = v_now,
          reviewed_at = NULL,
          reviewed_by = NULL,
          updated_at = v_now
      WHERE id = v_existing.id
      RETURNING * INTO v_proof;
    ELSE
      v_next_attempt := 1;
      INSERT INTO public.individual_proofs (
        task_id, card_id, app_owner_id, tester_id, proof_kind, proof_utc_date,
        day_number, storage_path, file_hash, tester_note, status, attempt_number, submitted_at
      ) VALUES (
        p_task_id, v_task.card_id, v_task.app_owner_id, v_uid, 'download', v_utc_date,
        0, p_storage_path, v_hash, NULLIF(trim(COALESCE(p_note, '')), ''), 'pending', 1, v_now
      )
      RETURNING * INTO v_proof;
    END IF;

    UPDATE public.individual_test_tasks
    SET download_proof_status = 'pending',
        status = 'awaiting_download_proof',
        updated_at = v_now
    WHERE id = p_task_id;
  ELSE
    -- Daily proof requires accepted download proof first
    IF v_task.download_proof_status <> 'accepted' OR v_task.testing_started_at IS NULL THEN
      RAISE EXCEPTION 'Download proof required: يجب قبول إثبات التحميل الأول أولاً قبل رفع الإثبات اليومي';
    END IF;

    IF v_task.days_completed >= v_task.target_days THEN
      RAISE EXCEPTION 'All testing days already completed';
    END IF;

    v_day_num := LEAST(
      v_task.target_days,
      GREATEST(1, (v_utc_date - (v_task.testing_started_at AT TIME ZONE 'UTC')::date) + 1)
    );

    SELECT * INTO v_existing
    FROM public.individual_proofs
    WHERE task_id = p_task_id
      AND proof_kind = 'daily'
      AND proof_utc_date = v_utc_date
    FOR UPDATE;

    IF FOUND THEN
      IF v_existing.status <> 'rejected' THEN
        RAISE EXCEPTION 'Daily proof already submitted for today (UTC)';
      END IF;
      v_next_attempt := v_existing.attempt_number + 1;
      UPDATE public.individual_proofs
      SET storage_path = p_storage_path,
          file_hash = v_hash,
          tester_note = NULLIF(trim(COALESCE(p_note, '')), ''),
          status = 'pending',
          attempt_number = v_next_attempt,
          rejection_reason = NULL,
          submitted_at = v_now,
          reviewed_at = NULL,
          reviewed_by = NULL,
          updated_at = v_now
      WHERE id = v_existing.id
      RETURNING * INTO v_proof;
    ELSE
      v_next_attempt := 1;
      INSERT INTO public.individual_proofs (
        task_id, card_id, app_owner_id, tester_id, proof_kind, proof_utc_date,
        day_number, storage_path, file_hash, tester_note, status, attempt_number, submitted_at
      ) VALUES (
        p_task_id, v_task.card_id, v_task.app_owner_id, v_uid, 'daily', v_utc_date,
        v_day_num, p_storage_path, v_hash, NULLIF(trim(COALESCE(p_note, '')), ''), 'pending', 1, v_now
      )
      RETURNING * INTO v_proof;
    END IF;
  END IF;

  INSERT INTO public.individual_proof_attempts (
    proof_id, task_id, attempt_number, proof_kind, storage_path, file_hash, tester_note, status, submitted_at
  ) VALUES (
    v_proof.id, p_task_id, v_proof.attempt_number, p_proof_kind, p_storage_path, v_hash, v_proof.tester_note, 'pending', v_now
  );

  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_proof_sub_' || v_proof.id::text || '_a' || v_proof.attempt_number,
    v_task.app_owner_id,
    CASE WHEN p_proof_kind = 'download' THEN 'إثبات تحميل جديد بانتظار المراجعة' ELSE 'إثبات يومي جديد بانتظار المراجعة' END,
    'قام أحد المختبرين برفع ' || CASE WHEN p_proof_kind = 'download' THEN 'إثبات التحميل الأول' ELSE 'إثبات اليوم ' || COALESCE(v_proof.day_number, 1) END || ' لتطبيقك.',
    'info',
    false,
    v_now
  ) ON CONFLICT DO NOTHING;

  RETURN v_proof;
END;
$$;

CREATE OR REPLACE FUNCTION public.review_individual_proof_atomic(
  p_proof_id uuid,
  p_decision text,
  p_rejection_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_reviewer text := public.firebase_uid();
  v_is_admin boolean := public.is_app_admin();
  v_now timestamptz := now();
  v_proof public.individual_proofs%ROWTYPE;
  v_task public.individual_test_tasks%ROWTYPE;
  v_card public.cards%ROWTYPE;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_tester_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_reason text := NULLIF(trim(COALESCE(p_rejection_reason, '')), '');
  v_reward integer := 0;
  v_actual_escrow_release integer := 0;
  v_new_days_completed integer;
  v_task_completed boolean := false;
  v_comm_bonus integer := 0;
  v_comm_points integer := 0;
BEGIN
  IF v_reviewer IS NULL THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  IF p_decision NOT IN ('accepted', 'rejected') THEN
    RAISE EXCEPTION 'Decision must be accepted or rejected';
  END IF;

  SELECT * INTO v_proof FROM public.individual_proofs WHERE id = p_proof_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Proof not found';
  END IF;

  IF NOT v_is_admin AND v_proof.app_owner_id <> v_reviewer THEN
    RAISE EXCEPTION 'Forbidden: only the app owner or admin can review this proof';
  END IF;

  IF v_proof.status <> 'pending' THEN
    RAISE EXCEPTION 'Proof already reviewed (%)', v_proof.status;
  END IF;

  SELECT * INTO v_task FROM public.individual_test_tasks WHERE id = v_proof.task_id FOR UPDATE;
  SELECT * INTO v_card FROM public.cards WHERE id = v_proof.card_id FOR UPDATE;
  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;

  IF p_decision = 'rejected' THEN
    IF v_reason IS NULL THEN
      RAISE EXCEPTION 'Rejection reason required: يجب كتابة سبب الرفض عند رفض الإثبات';
    END IF;

    UPDATE public.individual_proofs
    SET status = 'rejected',
        rejection_reason = v_reason,
        reviewed_at = v_now,
        reviewed_by = v_reviewer,
        updated_at = v_now
    WHERE id = v_proof.id
    RETURNING * INTO v_proof;

    UPDATE public.individual_proof_attempts
    SET status = 'rejected',
        rejection_reason = v_reason,
        reviewed_at = v_now,
        reviewed_by = v_reviewer
    WHERE proof_id = v_proof.id AND attempt_number = v_proof.attempt_number;

    IF v_proof.proof_kind = 'download' THEN
      UPDATE public.individual_test_tasks
      SET download_proof_status = 'rejected',
          updated_at = v_now
      WHERE id = v_task.id;
    END IF;

    INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
    VALUES (
      'notif_proof_rej_' || v_proof.id::text || '_a' || v_proof.attempt_number,
      v_proof.tester_id,
      'تم رفض الإثبات — يرجى إعادة الرفع',
      'تم رفض إثبات تطبيق «' || v_card.app_name || '» للسبب: ' || v_reason || '. يمكنك رفع لقطة جديدة الآن.',
      'warning',
      false,
      v_now
    ) ON CONFLICT DO NOTHING;

    RETURN jsonb_build_object('proof', to_jsonb(v_proof), 'reward_paid', 0);
  END IF;

  -- ACCEPTED FLOW: Transfer reward from owner's locked escrow to tester's available_stars
  v_owner_wallet := public.ensure_user_wallet(v_proof.app_owner_id);
  v_tester_wallet := public.ensure_user_wallet(v_proof.tester_id);

  IF v_proof.proof_kind = 'download' THEN
    v_reward := CASE WHEN v_task.download_proof_rewarded THEN 0 ELSE v_task.download_reward_stars END;
  ELSE
    v_reward := v_task.daily_reward_stars;
  END IF;

  v_actual_escrow_release := LEAST(v_reward, v_task.reserved_stars_remaining, v_owner_wallet.reserved_stars);

  IF v_actual_escrow_release > 0 THEN
    UPDATE public.user_wallets
    SET reserved_stars = reserved_stars - v_actual_escrow_release,
        total_spent_stars = total_spent_stars + v_actual_escrow_release,
        updated_at = v_now
    WHERE user_id = v_proof.app_owner_id
    RETURNING * INTO v_owner_wallet;

    UPDATE public.user_wallets
    SET available_stars = available_stars + v_actual_escrow_release,
        total_earned_stars = total_earned_stars + v_actual_escrow_release,
        updated_at = v_now
    WHERE user_id = v_proof.tester_id
    RETURNING * INTO v_tester_wallet;

    INSERT INTO public.star_transactions (
      user_id, counterparty_user_id, card_id, task_id, proof_id, tx_type,
      stars_delta, reserved_delta, balance_after, reserved_after, reason, idempotency_key
    ) VALUES
    (
      v_proof.tester_id,
      v_proof.app_owner_id,
      v_proof.card_id,
      v_proof.task_id,
      v_proof.id,
      CASE WHEN v_proof.proof_kind = 'download' THEN 'download_reward' ELSE 'daily_reward' END,
      v_actual_escrow_release,
      0,
      v_tester_wallet.available_stars,
      v_tester_wallet.reserved_stars,
      CASE WHEN v_proof.proof_kind = 'download'
           THEN 'مكافأة إثبات التحميل لتطبيق «' || v_card.app_name || '»'
           ELSE 'مكافأة الإثبات اليومي (' || COALESCE(v_proof.day_number, 1) || ') لتطبيق «' || v_card.app_name || '»' END,
      'proof_reward_in_' || v_proof.id::text
    ),
    (
      v_proof.app_owner_id,
      v_proof.tester_id,
      v_proof.card_id,
      v_proof.task_id,
      v_proof.id,
      'escrow_release',
      0,
      -v_actual_escrow_release,
      v_owner_wallet.available_stars,
      v_owner_wallet.reserved_stars,
      'تحرير نجوم مكافأة مقبولة لتطبيق «' || v_card.app_name || '»',
      'proof_escrow_out_' || v_proof.id::text
    )
    ON CONFLICT (idempotency_key) DO NOTHING;

    INSERT INTO public.star_transfers (
      from_user_id, to_user_id, card_id, task_id, proof_id, transfer_type, stars_amount, reason, idempotency_key
    ) VALUES (
      v_proof.app_owner_id,
      v_proof.tester_id,
      v_proof.card_id,
      v_proof.task_id,
      v_proof.id,
      CASE WHEN v_proof.proof_kind = 'download' THEN 'download_reward' ELSE 'daily_reward' END,
      v_actual_escrow_release,
      'قبول إثبات ' || CASE WHEN v_proof.proof_kind = 'download' THEN 'التحميل' ELSE 'الاختبار اليومي' END,
      'transfer_proof_' || v_proof.id::text
    )
    ON CONFLICT (idempotency_key) DO NOTHING;
  END IF;

  UPDATE public.individual_proofs
  SET status = 'accepted',
      reward_stars_paid = v_actual_escrow_release,
      reviewed_at = v_now,
      reviewed_by = v_reviewer,
      updated_at = v_now
  WHERE id = v_proof.id
  RETURNING * INTO v_proof;

  UPDATE public.individual_proof_attempts
  SET status = 'accepted',
      reviewed_at = v_now,
      reviewed_by = v_reviewer
  WHERE proof_id = v_proof.id AND attempt_number = v_proof.attempt_number;

  IF v_proof.proof_kind = 'download' THEN
    UPDATE public.individual_test_tasks
    SET download_proof_status = 'accepted',
        download_proof_rewarded = true,
        status = 'active',
        testing_started_at = COALESCE(testing_started_at, v_now),
        testing_ends_at = COALESCE(testing_ends_at, v_now + make_interval(days => target_days)),
        last_settled_utc_date = COALESCE(last_settled_utc_date, (v_now AT TIME ZONE 'UTC')::date),
        reserved_stars_remaining = GREATEST(0, reserved_stars_remaining - v_actual_escrow_release),
        total_reward_paid = total_reward_paid + v_actual_escrow_release,
        updated_at = v_now
    WHERE id = v_task.id
    RETURNING * INTO v_task;

    UPDATE public.cards
    SET status = CASE WHEN status = 'available' THEN 'testing' ELSE status END,
        testing_start_date = COALESCE(testing_start_date, v_now)
    WHERE id = v_card.id;
  ELSE
    v_new_days_completed := LEAST(v_task.target_days, v_task.days_completed + 1);
    v_task_completed := (v_new_days_completed >= v_task.target_days);

    UPDATE public.individual_test_tasks
    SET days_completed = v_new_days_completed,
        status = CASE WHEN v_task_completed THEN 'completed' ELSE status END,
        reserved_stars_remaining = GREATEST(0, reserved_stars_remaining - v_actual_escrow_release),
        total_reward_paid = total_reward_paid + v_actual_escrow_release,
        updated_at = v_now
    WHERE id = v_task.id
    RETURNING * INTO v_task;

    UPDATE public.cards
    SET testing_days_count = GREATEST(COALESCE(testing_days_count, 0), v_new_days_completed),
        completed_testers_count = CASE WHEN v_task_completed THEN COALESCE(completed_testers_count, 0) + 1 ELSE COALESCE(completed_testers_count, 0) END,
        active_testers_count = CASE WHEN v_task_completed THEN GREATEST(0, COALESCE(active_testers_count, 0) - 1) ELSE COALESCE(active_testers_count, 0) END,
        status = CASE WHEN v_task_completed AND COALESCE(active_testers_count, 0) <= 1 THEN 'completed' ELSE status END
    WHERE id = v_card.id;

    -- 14-day clean completion reward & verified badge evaluation
    IF v_task_completed AND NOT v_task.commitment_rewarded THEN
      IF v_task.violations_count = 0 THEN
        v_comm_bonus := COALESCE(v_settings.commitment_bonus_stars, 5);
        v_comm_points := COALESCE(v_settings.commitment_points_per_clean_run, 10);

        UPDATE public.user_wallets
        SET available_stars = available_stars + v_comm_bonus,
            total_earned_stars = total_earned_stars + v_comm_bonus,
            commitment_points = commitment_points + v_comm_points,
            updated_at = v_now
        WHERE user_id = v_proof.tester_id
        RETURNING * INTO v_tester_wallet;

        INSERT INTO public.star_transactions (
          user_id, card_id, task_id, tx_type, stars_delta, reserved_delta,
          balance_after, reserved_after, reason, idempotency_key
        ) VALUES (
          v_proof.tester_id,
          v_proof.card_id,
          v_task.id,
          'commitment_bonus',
          v_comm_bonus,
          0,
          v_tester_wallet.available_stars,
          v_tester_wallet.reserved_stars,
          'مكافأة إتمام 14 يوماً بدون مخالفات في تطبيق «' || v_card.app_name || '»',
          'commit_bonus_' || v_task.id::text
        ) ON CONFLICT (idempotency_key) DO NOTHING;

        INSERT INTO public.reviews (
          id, reviewed_user_id, card_id, target_card_id, reviewer_id, reviewer_name, reviewer_avatar, type, rating, reason, comment, created_at
        ) VALUES (
          'rev_commit_' || v_task.id::text,
          v_proof.tester_id,
          v_proof.card_id,
          v_proof.card_id,
          v_proof.app_owner_id,
          v_card.owner_name,
          v_card.owner_avatar,
          'positive',
          5,
          'إتمام 14 يوماً من الاختبار الملتزم بدون أي مخالفة',
          'تقييم إيجابي تلقائي من النظام لاجتياز دورة الاختبار بنجاح تام.',
          v_now
        ) ON CONFLICT (id) DO NOTHING;

        PERFORM public.evaluate_user_commitment_badges(v_proof.tester_id);
      END IF;

      UPDATE public.individual_test_tasks
      SET commitment_rewarded = true
      WHERE id = v_task.id;
    END IF;
  END IF;

  PERFORM public.refresh_owner_cards_balance_status(v_proof.tester_id);

  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_proof_acc_' || v_proof.id::text,
    v_proof.tester_id,
    'تم قبول الإثبات وتحويل +' || v_actual_escrow_release || ' نجوم ⭐',
    CASE WHEN v_task_completed
         THEN 'تهانينا! أكملت 14 يوماً من اختبار «' || v_card.app_name || '» وتمت إضافة المكافأة ونقاط الالتزام إلى رصيدك.'
         ELSE 'تم قبول إثباتك لتطبيق «' || v_card.app_name || '» وتحويل +' || v_actual_escrow_release || ' نجوم إلى محفظتك.' END,
    'success',
    false,
    v_now
  ) ON CONFLICT DO NOTHING;

  RETURN jsonb_build_object(
    'proof', to_jsonb(v_proof),
    'task', to_jsonb(v_task),
    'reward_paid', v_actual_escrow_release,
    'commitment_bonus', v_comm_bonus
  );
END;
$$;

-- Server-authoritative missed-day settlement + 3-day deletion + >3 violation freeze
CREATE OR REPLACE FUNCTION public.settle_missed_testing_days_and_grace_atomic(p_target_user_id text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := COALESCE(p_target_user_id, public.firebase_uid());
  v_utc_today date := (now() AT TIME ZONE 'UTC')::date;
  v_now timestamptz := now();
  v_settings public.star_system_settings%ROWTYPE;
  v_task RECORD;
  v_check_date date;
  v_start_date date;
  v_has_accepted_or_pending boolean;
  v_violation_id uuid;
  v_tester_wallet public.user_wallets%ROWTYPE;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_deducted integer;
  v_penalty_amt integer;
  v_violations_logged integer := 0;
  v_cards_deleted integer := 0;
  v_accounts_frozen integer := 0;
  v_grace_card RECORD;
  v_freeze_user RECORD;
  v_released_total integer;
  v_task_rel RECORD;
BEGIN
  IF v_uid IS NULL AND NOT public.is_app_admin() THEN
    RETURN jsonb_build_object('settled', false);
  END IF;

  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  v_penalty_amt := COALESCE(v_settings.missed_day_penalty_stars, 2);

  -- 1) Check active tasks involving caller (as tester or owner), or all tasks if admin
  FOR v_task IN
    SELECT t.*, c.app_name
    FROM public.individual_test_tasks t
    JOIN public.cards c ON c.id = t.card_id
    WHERE t.status = 'active'
      AND t.testing_started_at IS NOT NULL
      AND c.status <> 'deleted_violations'
      AND (
        p_target_user_id IS NULL AND public.is_app_admin()
        OR t.tester_id = v_uid
        OR t.app_owner_id = v_uid
      )
    FOR UPDATE OF t
  LOOP
    v_start_date := (v_task.testing_started_at AT TIME ZONE 'UTC')::date;
    v_check_date := GREATEST(v_start_date, COALESCE(v_task.last_settled_utc_date + 1, v_start_date));

    WHILE v_check_date < v_utc_today AND v_task.days_completed < v_task.target_days LOOP
      -- Did tester have an accepted or pending daily proof on v_check_date?
      SELECT EXISTS (
        SELECT 1 FROM public.individual_proofs p
        WHERE p.task_id = v_task.id
          AND p.proof_kind = 'daily'
          AND p.proof_utc_date = v_check_date
          AND p.status IN ('accepted', 'pending')
      ) INTO v_has_accepted_or_pending;

      IF NOT v_has_accepted_or_pending THEN
        -- Idempotent insert per (task_id, violation_date, violation_type)
        v_violation_id := NULL;
        INSERT INTO public.user_violations (
          user_id, beneficiary_owner_id, card_id, task_id, violation_date, violation_type, reason
        ) VALUES (
          v_task.tester_id,
          v_task.app_owner_id,
          v_task.card_id,
          v_task.id,
          v_check_date,
          'missed_daily_proof',
          'التغيب عن رفع الإثبات اليومي لتاريخ ' || v_check_date::text || ' في تطبيق «' || v_task.app_name || '»'
        )
        ON CONFLICT (task_id, violation_date, violation_type) DO NOTHING
        RETURNING id INTO v_violation_id;

        IF v_violation_id IS NOT NULL THEN
          v_violations_logged := v_violations_logged + 1;
          v_tester_wallet := public.ensure_user_wallet(v_task.tester_id);
          v_owner_wallet := public.ensure_user_wallet(v_task.app_owner_id);

          v_deducted := LEAST(v_penalty_amt, v_tester_wallet.available_stars);

          UPDATE public.user_wallets
          SET available_stars = available_stars - v_deducted,
              total_penalties_paid = total_penalties_paid + v_deducted,
              violations_count = violations_count + 1,
              updated_at = v_now
          WHERE user_id = v_task.tester_id
          RETURNING * INTO v_tester_wallet;

          IF v_deducted > 0 THEN
            UPDATE public.user_wallets
            SET available_stars = available_stars + v_deducted,
                total_penalties_received = total_penalties_received + v_deducted,
                total_earned_stars = total_earned_stars + v_deducted,
                updated_at = v_now
            WHERE user_id = v_task.app_owner_id
            RETURNING * INTO v_owner_wallet;

            INSERT INTO public.star_transactions (
              user_id, counterparty_user_id, card_id, task_id, tx_type,
              stars_delta, reserved_delta, balance_after, reserved_after, reason, idempotency_key
            ) VALUES
            (
              v_task.tester_id, v_task.app_owner_id, v_task.card_id, v_task.id, 'missed_day_penalty_out',
              -v_deducted, 0, v_tester_wallet.available_stars, v_tester_wallet.reserved_stars,
              'خصم مخالفة يوم مفقود (' || v_check_date::text || ') - ' || v_task.app_name,
              'penalty_out_' || v_violation_id::text
            ),
            (
              v_task.app_owner_id, v_task.tester_id, v_task.card_id, v_task.id, 'missed_day_penalty_in',
              v_deducted, 0, v_owner_wallet.available_stars, v_owner_wallet.reserved_stars,
              'تعويض مخالفة مختبر ليوم (' || v_check_date::text || ') - ' || v_task.app_name,
              'penalty_in_' || v_violation_id::text
            ) ON CONFLICT (idempotency_key) DO NOTHING;

            INSERT INTO public.star_transfers (
              from_user_id, to_user_id, card_id, task_id, transfer_type, stars_amount, reason, idempotency_key
            ) VALUES (
              v_task.tester_id, v_task.app_owner_id, v_task.card_id, v_task.id, 'missed_day_penalty',
              v_deducted, 'تحويل مخالفة التغيب عن الإثبات اليومي (' || v_check_date::text || ')',
              'penalty_xfer_' || v_violation_id::text
            ) ON CONFLICT (idempotency_key) DO NOTHING;
          END IF;

          UPDATE public.user_violations
          SET penalty_stars_deducted = v_deducted,
              penalty_stars_transferred = v_deducted
          WHERE id = v_violation_id;

          UPDATE public.individual_test_tasks
          SET violations_count = violations_count + 1
          WHERE id = v_task.id;

          PERFORM public.refresh_owner_cards_balance_status(v_task.app_owner_id);

          INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
          VALUES
          (
            'notif_viol_tester_' || v_violation_id::text,
            v_task.tester_id,
            'تم تسجيل مخالفة تغيّب يومي (' || v_deducted || ' نجمة)',
            'تغيبت عن رفع الإثبات اليومي لتاريخ ' || v_check_date::text || ' في تطبيق «' || v_task.app_name || '». إجمالي مخالفاتك الآن: ' || v_tester_wallet.violations_count || '.',
            'error',
            false,
            v_now
          ),
          (
            'notif_viol_owner_' || v_violation_id::text,
            v_task.app_owner_id,
            'تعويض مخالفة مختبر (+' || v_deducted || ' نجمة)',
            'تم تحويل ' || v_deducted || ' نجمة إلى رصيدك تعويضاً عن تغيب أحد المختبرين بتاريخ ' || v_check_date::text || ' عن تطبيق «' || v_task.app_name || '».',
            'info',
            false,
            v_now
          ) ON CONFLICT DO NOTHING;
        END IF;
      END IF;

      v_check_date := v_check_date + 1;
    END LOOP;

    UPDATE public.individual_test_tasks
    SET last_settled_utc_date = GREATEST(COALESCE(last_settled_utc_date, v_start_date - 1), v_utc_today - 1),
        updated_at = v_now
    WHERE id = v_task.id;
  END LOOP;

  -- 2) Auto-delete cards stuck in insufficient_balance beyond grace_days_before_card_delete
  FOR v_grace_card IN
    SELECT *
    FROM public.cards
    WHERE status = 'insufficient_balance'
      AND insufficient_balance_since IS NOT NULL
      AND insufficient_balance_since <= (v_now - make_interval(days => COALESCE(v_settings.grace_days_before_card_delete, 3)))
      AND (
        p_target_user_id IS NULL AND public.is_app_admin()
        OR owner_id = v_uid
      )
    FOR UPDATE
  LOOP
    v_released_total := 0;
    FOR v_task_rel IN
      SELECT * FROM public.individual_test_tasks
      WHERE card_id = v_grace_card.id AND reserved_stars_remaining > 0
      FOR UPDATE
    LOOP
      v_released_total := v_released_total + v_task_rel.reserved_stars_remaining;
      UPDATE public.individual_test_tasks
      SET status = 'deleted_card',
          reserved_stars_remaining = 0,
          updated_at = v_now
      WHERE id = v_task_rel.id;
    END LOOP;

    IF v_released_total > 0 THEN
      v_owner_wallet := public.ensure_user_wallet(v_grace_card.owner_id);
      UPDATE public.user_wallets
      SET reserved_stars = GREATEST(0, reserved_stars - v_released_total),
          available_stars = available_stars + LEAST(v_released_total, v_owner_wallet.reserved_stars),
          updated_at = v_now
      WHERE user_id = v_grace_card.owner_id
      RETURNING * INTO v_owner_wallet;

      INSERT INTO public.star_transactions (
        user_id, card_id, tx_type, stars_delta, reserved_delta,
        balance_after, reserved_after, reason, idempotency_key
      ) VALUES (
        v_grace_card.owner_id,
        v_grace_card.id,
        'escrow_release',
        LEAST(v_released_total, v_owner_wallet.reserved_stars + v_released_total),
        -LEAST(v_released_total, v_owner_wallet.reserved_stars + v_released_total),
        v_owner_wallet.available_stars,
        v_owner_wallet.reserved_stars,
        'تحرير ضمانات مهام بطاقة محذوفة بعد انتهاء مهلة الرصيد',
        'grace_release_' || v_grace_card.id
      ) ON CONFLICT (idempotency_key) DO NOTHING;
    END IF;

    UPDATE public.cards
    SET status = 'deleted_violations',
        deleted_reason = 'استمرار نقص رصيد النجوم وعدم تسوية المخالفة لأكثر من ' || COALESCE(v_settings.grace_days_before_card_delete, 3) || ' أيام',
        deleted_at = v_now,
        deleted_by = 'system_auto_grace',
        is_paused = true,
        active_testers_count = 0
    WHERE id = v_grace_card.id;

    UPDATE public.user_wallets
    SET negative_notes_count = negative_notes_count + 1,
        violations_count = violations_count + 1,
        updated_at = v_now
    WHERE user_id = v_grace_card.owner_id;

    UPDATE public.users
    SET negative_notes_count = COALESCE(negative_notes_count, 0) + 1
    WHERE id = v_grace_card.owner_id;

    INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
    VALUES (
      'notif_card_del_grace_' || v_grace_card.id,
      v_grace_card.owner_id,
      'تم حذف بطاقة «' || v_grace_card.app_name || '» تلقائياً',
      'تم نقل بطاقتك إلى حالة الحذف بسبب استمرار نقص رصيد النجوم لأكثر من ' || COALESCE(v_settings.grace_days_before_card_delete, 3) || ' أيام، وسُجلت ملاحظة سلبية على حسابك.',
      'error',
      false,
      v_now
    ) ON CONFLICT DO NOTHING;

    v_cards_deleted := v_cards_deleted + 1;
  END LOOP;

  -- 3) Freeze accounts exceeding max_violations_before_freeze (> 3 by default)
  FOR v_freeze_user IN
    SELECT *
    FROM public.user_wallets
    WHERE is_frozen = false
      AND violations_count > COALESCE(v_settings.max_violations_before_freeze, 3)
      AND (
        p_target_user_id IS NULL AND public.is_app_admin()
        OR user_id = v_uid
      )
    FOR UPDATE
  LOOP
    UPDATE public.user_wallets
    SET is_frozen = true,
        freeze_reason = 'تجاوز الحد المسموح للمخالفات (' || v_freeze_user.violations_count || ' / ' || COALESCE(v_settings.max_violations_before_freeze, 3) || ')',
        frozen_at = v_now,
        frozen_by = 'system_auto_freeze',
        updated_at = v_now
    WHERE user_id = v_freeze_user.user_id;

    INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
    VALUES (
      'notif_acct_freeze_' || v_freeze_user.user_id || '_' || extract(epoch from v_now)::bigint,
      v_freeze_user.user_id,
      'تم تجميد حسابك مؤقتاً بسبب المخالفات',
      'تجاوز حسابك الحد الأقصى المسموح به للمخالفات (' || v_freeze_user.violations_count || ' مخالفات). تواصل مع الإدارة لمراجعة حسابك وفك التجميد.',
      'error',
      false,
      v_now
    ) ON CONFLICT DO NOTHING;

    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
    VALUES (
      'system_auto_freeze',
      'auto_freeze_account',
      v_freeze_user.user_id,
      jsonb_build_object('violations_count', v_freeze_user.violations_count, 'limit', v_settings.max_violations_before_freeze)
    );

    v_accounts_frozen := v_accounts_frozen + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'settled', true,
    'violations_logged', v_violations_logged,
    'cards_deleted', v_cards_deleted,
    'accounts_frozen', v_accounts_frozen
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_my_individual_testing_state()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := public.firebase_uid();
  v_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_tasks jsonb := '[]'::jsonb;
  v_my_proofs jsonb := '[]'::jsonb;
  v_incoming_proofs jsonb := '[]'::jsonb;
  v_transactions jsonb := '[]'::jsonb;
  v_transfers jsonb := '[]'::jsonb;
  v_violations jsonb := '[]'::jsonb;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('authenticated', false);
  END IF;

  PERFORM public.ensure_user_wallet(v_uid);
  PERFORM public.settle_missed_testing_days_and_grace_atomic(v_uid);

  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  SELECT * INTO v_wallet FROM public.user_wallets WHERE user_id = v_uid;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.updated_at DESC), '[]'::jsonb)
  INTO v_tasks
  FROM (
    SELECT t.*,
           c.app_name, c.app_icon_url, c.group_url,
           c.opt_in_url AS web_opt_in_url,
           c.play_store_url AS download_url,
           c.package_name,
           c.owner_name, c.owner_avatar, c.status AS card_status
    FROM public.individual_test_tasks t
    JOIN public.cards c ON c.id = t.card_id
    WHERE t.tester_id = v_uid
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.submitted_at DESC), '[]'::jsonb)
  INTO v_my_proofs
  FROM (
    SELECT p.*,
           c.app_name, c.app_icon_url,
           COALESCE((
             SELECT jsonb_agg(row_to_json(a) ORDER BY a.attempt_number DESC)
             FROM public.individual_proof_attempts a
             WHERE a.proof_id = p.id
           ), '[]'::jsonb) AS attempts
    FROM public.individual_proofs p
    JOIN public.cards c ON c.id = p.card_id
    WHERE p.tester_id = v_uid
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.submitted_at DESC), '[]'::jsonb)
  INTO v_incoming_proofs
  FROM (
    SELECT p.*,
           c.app_name, c.app_icon_url,
           u.name AS tester_name, u.avatar_url AS tester_avatar,
           COALESCE((
             SELECT jsonb_agg(row_to_json(a) ORDER BY a.attempt_number DESC)
             FROM public.individual_proof_attempts a
             WHERE a.proof_id = p.id
           ), '[]'::jsonb) AS attempts
    FROM public.individual_proofs p
    JOIN public.cards c ON c.id = p.card_id
    LEFT JOIN public.users u ON u.id = p.tester_id
    WHERE p.app_owner_id = v_uid
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC), '[]'::jsonb)
  INTO v_transactions
  FROM (
    SELECT * FROM public.star_transactions
    WHERE user_id = v_uid OR counterparty_user_id = v_uid
    ORDER BY created_at DESC
    LIMIT 100
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC), '[]'::jsonb)
  INTO v_transfers
  FROM (
    SELECT t.*,
           fu.name AS from_user_name,
           tu.name AS to_user_name,
           c.app_name
    FROM public.star_transfers t
    LEFT JOIN public.users fu ON fu.id = t.from_user_id
    LEFT JOIN public.users tu ON tu.id = t.to_user_id
    LEFT JOIN public.cards c ON c.id = t.card_id
    WHERE t.from_user_id = v_uid OR t.to_user_id = v_uid
    ORDER BY t.created_at DESC
    LIMIT 100
  ) q;

  SELECT COALESCE(jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC), '[]'::jsonb)
  INTO v_violations
  FROM (
    SELECT v.*, c.app_name, ou.name AS beneficiary_owner_name
    FROM public.user_violations v
    LEFT JOIN public.cards c ON c.id = v.card_id
    LEFT JOIN public.users ou ON ou.id = v.beneficiary_owner_id
    WHERE v.user_id = v_uid
    ORDER BY v.created_at DESC
    LIMIT 100
  ) q;

  RETURN jsonb_build_object(
    'authenticated', true,
    'server_now', now(),
    'server_utc_date', (now() AT TIME ZONE 'UTC')::date,
    'settings', to_jsonb(v_settings),
    'wallet', to_jsonb(v_wallet),
    'tasks', v_tasks,
    'my_proofs', v_my_proofs,
    'incoming_proofs', v_incoming_proofs,
    'transactions', v_transactions,
    'transfers', v_transfers,
    'violations', v_violations
  );
END;
$$;

-- ============================================================================
-- SECTION 9: Admin Governance RPCs
-- ============================================================================

CREATE OR REPLACE FUNCTION public.admin_get_star_dashboard_state()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_settings public.star_system_settings%ROWTYPE;
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  -- Run global settlement across active tasks and grace expiry
  PERFORM public.settle_missed_testing_days_and_grace_atomic(NULL);
  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;

  RETURN jsonb_build_object(
    'settings', to_jsonb(v_settings),
    'wallets', COALESCE((
      SELECT jsonb_agg(row_to_json(q) ORDER BY q.updated_at DESC)
      FROM (
        SELECT w.*, u.name AS user_name, u.email AS user_email, u.avatar_url AS user_avatar,
               u.is_verified_badge, u.user_badges, u.is_banned, u.is_restricted
        FROM public.user_wallets w
        JOIN public.users u ON u.id = w.user_id
      ) q
    ), '[]'::jsonb),
    'pending_proofs', COALESCE((
      SELECT jsonb_agg(row_to_json(q) ORDER BY q.submitted_at ASC)
      FROM (
        SELECT p.*, c.app_name, c.app_icon_url,
               tu.name AS tester_name, tu.avatar_url AS tester_avatar,
               ou.name AS owner_name
        FROM public.individual_proofs p
        JOIN public.cards c ON c.id = p.card_id
        LEFT JOIN public.users tu ON tu.id = p.tester_id
        LEFT JOIN public.users ou ON ou.id = p.app_owner_id
        WHERE p.status = 'pending'
      ) q
    ), '[]'::jsonb),
    'active_tasks', COALESCE((
      SELECT jsonb_agg(row_to_json(q) ORDER BY q.updated_at DESC)
      FROM (
        SELECT t.*, c.app_name, tu.name AS tester_name, ou.name AS owner_name
        FROM public.individual_test_tasks t
        JOIN public.cards c ON c.id = t.card_id
        LEFT JOIN public.users tu ON tu.id = t.tester_id
        LEFT JOIN public.users ou ON ou.id = t.app_owner_id
        ORDER BY t.updated_at DESC
        LIMIT 120
      ) q
    ), '[]'::jsonb),
    'transactions', COALESCE((
      SELECT jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC)
      FROM (
        SELECT st.*, u.name AS user_name, c.app_name
        FROM public.star_transactions st
        LEFT JOIN public.users u ON u.id = st.user_id
        LEFT JOIN public.cards c ON c.id = st.card_id
        ORDER BY st.created_at DESC
        LIMIT 150
      ) q
    ), '[]'::jsonb),
    'transfers', COALESCE((
      SELECT jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC)
      FROM (
        SELECT x.*, fu.name AS from_user_name, tu.name AS to_user_name, c.app_name
        FROM public.star_transfers x
        LEFT JOIN public.users fu ON fu.id = x.from_user_id
        LEFT JOIN public.users tu ON tu.id = x.to_user_id
        LEFT JOIN public.cards c ON c.id = x.card_id
        ORDER BY x.created_at DESC
        LIMIT 150
      ) q
    ), '[]'::jsonb),
    'violations', COALESCE((
      SELECT jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC)
      FROM (
        SELECT v.*, u.name AS user_name, ou.name AS beneficiary_owner_name, c.app_name
        FROM public.user_violations v
        LEFT JOIN public.users u ON u.id = v.user_id
        LEFT JOIN public.users ou ON ou.id = v.beneficiary_owner_id
        LEFT JOIN public.cards c ON c.id = v.card_id
        ORDER BY v.created_at DESC
        LIMIT 150
      ) q
    ), '[]'::jsonb),
    'deleted_cards', COALESCE((
      SELECT jsonb_agg(row_to_json(q) ORDER BY q.deleted_at DESC)
      FROM (
        SELECT * FROM public.cards
        WHERE status = 'deleted_violations'
        ORDER BY deleted_at DESC NULLS LAST
      ) q
    ), '[]'::jsonb),
    'audit_logs', COALESCE((
      SELECT jsonb_agg(row_to_json(q) ORDER BY q.created_at DESC)
      FROM (
        SELECT a.*, u.name AS actor_name
        FROM public.admin_audit_logs a
        LEFT JOIN public.users u ON u.id = a.actor_id
        ORDER BY a.created_at DESC
        LIMIT 150
      ) q
    ), '[]'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_unfreeze_user_atomic(
  p_target_user_id text,
  p_note text DEFAULT NULL
)
RETURNS public.user_wallets
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin text := public.firebase_uid();
  v_wallet public.user_wallets%ROWTYPE;
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  v_wallet := public.ensure_user_wallet(p_target_user_id);

  UPDATE public.user_wallets
  SET is_frozen = false,
      freeze_reason = NULL,
      frozen_at = NULL,
      frozen_by = NULL,
      violations_count = 0,
      updated_at = now()
  WHERE user_id = p_target_user_id
  RETURNING * INTO v_wallet;

  PERFORM public.refresh_owner_cards_balance_status(p_target_user_id);

  INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
  VALUES (
    COALESCE(v_admin, 'admin'),
    'unfreeze_user',
    p_target_user_id,
    jsonb_build_object('note', COALESCE(p_note, 'فك تجميد الحساب من الإدارة وتصفير عداد المخالفات'))
  );

  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_unfreeze_' || p_target_user_id || '_' || extract(epoch from now())::bigint,
    p_target_user_id,
    'تم فك تجميد حسابك ✅',
    'قامت الإدارة بفك تجميد حسابك وإعادة تفعيل صلاحياتك.' || COALESCE(' ملاحظة: ' || NULLIF(trim(p_note), ''), ''),
    'success',
    false,
    now()
  );

  RETURN v_wallet;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_restore_card_atomic(
  p_card_id text,
  p_note text DEFAULT NULL
)
RETURNS public.cards
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin text := public.firebase_uid();
  v_card public.cards%ROWTYPE;
  v_wallet public.user_wallets%ROWTYPE;
  v_settings public.star_system_settings%ROWTYPE;
  v_req integer;
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  SELECT * INTO v_card FROM public.cards WHERE id = p_card_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Card not found';
  END IF;

  SELECT * INTO v_settings FROM public.star_system_settings WHERE id = 1;
  v_wallet := public.ensure_user_wallet(v_card.owner_id);
  v_req := COALESCE(v_settings.download_proof_reward_stars, 3)
         + (COALESCE(v_settings.testing_duration_days, 14) * COALESCE(v_settings.daily_proof_reward_stars, 1));

  UPDATE public.cards
  SET status = CASE WHEN v_wallet.available_stars >= v_req THEN 'available' ELSE 'insufficient_balance' END,
      insufficient_balance_since = CASE WHEN v_wallet.available_stars >= v_req THEN NULL ELSE now() END,
      deleted_reason = NULL,
      deleted_at = NULL,
      deleted_by = NULL,
      is_paused = (v_wallet.available_stars < v_req),
      is_suspended = false
  WHERE id = p_card_id
  RETURNING * INTO v_card;

  INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, target_card_id, details)
  VALUES (
    COALESCE(v_admin, 'admin'),
    'restore_deleted_card',
    v_card.owner_id,
    v_card.id,
    jsonb_build_object('note', COALESCE(p_note, 'استعادة بطاقة محذوفة إدارياً'), 'new_status', v_card.status)
  );

  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_restore_' || v_card.id || '_' || extract(epoch from now())::bigint,
    v_card.owner_id,
    'تمت استعادة بطاقة «' || v_card.app_name || '»',
    'قامت الإدارة باستعادة بطاقتك المحذوفة.' || CASE WHEN v_card.status = 'insufficient_balance' THEN ' يرجى شحن نجومك لتفعيلها فوراً.' ELSE '' END,
    'info',
    false,
    now()
  );

  RETURN v_card;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_adjust_user_stars_atomic(
  p_target_user_id text,
  p_delta integer,
  p_reason text
)
RETURNS public.user_wallets
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin text := public.firebase_uid();
  v_wallet public.user_wallets%ROWTYPE;
  v_clean_reason text := COALESCE(NULLIF(trim(p_reason), ''), 'تعديل إداري لرصيد النجوم');
  v_new_balance integer;
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: admin access required';
  END IF;

  IF p_delta = 0 THEN
    RAISE EXCEPTION 'Delta cannot be zero';
  END IF;

  v_wallet := public.ensure_user_wallet(p_target_user_id);
  v_new_balance := GREATEST(0, v_wallet.available_stars + p_delta);

  UPDATE public.user_wallets
  SET available_stars = v_new_balance,
      total_earned_stars = CASE WHEN p_delta > 0 THEN total_earned_stars + p_delta ELSE total_earned_stars END,
      updated_at = now()
  WHERE user_id = p_target_user_id
  RETURNING * INTO v_wallet;

  INSERT INTO public.star_transactions (
    user_id, tx_type, stars_delta, reserved_delta, balance_after, reserved_after, reason
  ) VALUES (
    p_target_user_id, 'admin_adjustment', p_delta, 0, v_wallet.available_stars, v_wallet.reserved_stars, v_clean_reason
  );

  INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, details)
  VALUES (
    COALESCE(v_admin, 'admin'),
    'adjust_user_stars',
    p_target_user_id,
    jsonb_build_object('delta', p_delta, 'reason', v_clean_reason, 'balance_after', v_wallet.available_stars)
  );

  PERFORM public.refresh_owner_cards_balance_status(p_target_user_id);

  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_admin_stars_' || p_target_user_id || '_' || extract(epoch from now())::bigint,
    p_target_user_id,
    CASE WHEN p_delta > 0 THEN 'تمت إضافة +' || p_delta || ' نجوم من الإدارة ⭐' ELSE 'تعديل إداري على رصيد النجوم' END,
    v_clean_reason || ' — رصيدك الحالي: ' || v_wallet.available_stars || ' نجمة.',
    CASE WHEN p_delta > 0 THEN 'success' ELSE 'warning' END,
    false,
    now()
  );

  RETURN v_wallet;
END;
$$;

-- ============================================================================
-- SECTION 10: Update delete_card_with_cascade_atomic & UID Reconciliation
-- ============================================================================

CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic(p_card_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid text := public.firebase_uid();
  v_is_admin boolean := public.is_app_admin();
  v_clean_card_id text := trim(COALESCE(p_card_id, ''));
  v_card public.cards%ROWTYPE;
  v_task RECORD;
  v_released_total integer := 0;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_affected_group_ids uuid[];
  v_fingerprint_ids uuid[];
  v_gid uuid;
  v_remaining integer;
  v_previous_icon text := '';
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Firebase authentication required';
  END IF;

  IF v_clean_card_id = '' THEN
    RAISE EXCEPTION 'Application ID is required';
  END IF;

  SELECT * INTO v_card FROM public.cards WHERE id = v_clean_card_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'deleted', true,
      'already_missing', true,
      'card_id', v_clean_card_id,
      'app_id', v_clean_card_id,
      'released_stars', 0,
      'previous_icon_url', ''
    );
  END IF;

  IF NOT v_is_admin AND v_card.owner_id IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION 'Forbidden: only the card owner or admin can delete this card';
  END IF;

  v_previous_icon := COALESCE(v_card.app_icon_url, '');

  -- Release any unspent reserved escrow stars back to owner before deleting tasks/card
  FOR v_task IN
    SELECT * FROM public.individual_test_tasks
    WHERE card_id = v_clean_card_id AND reserved_stars_remaining > 0
    FOR UPDATE
  LOOP
    v_released_total := v_released_total + v_task.reserved_stars_remaining;
  END LOOP;

  IF v_released_total > 0 THEN
    v_owner_wallet := public.ensure_user_wallet(v_card.owner_id);
    UPDATE public.user_wallets
    SET reserved_stars = GREATEST(0, reserved_stars - v_released_total),
        available_stars = available_stars + LEAST(v_released_total, v_owner_wallet.reserved_stars),
        updated_at = now()
    WHERE user_id = v_card.owner_id
    RETURNING * INTO v_owner_wallet;

    INSERT INTO public.star_transactions (
      user_id, card_id, tx_type, stars_delta, reserved_delta,
      balance_after, reserved_after, reason
    ) VALUES (
      v_card.owner_id, NULL, 'escrow_release', v_released_total, -v_released_total,
      v_owner_wallet.available_stars, v_owner_wallet.reserved_stars,
      'استرداد نجوم الضمان المحجوزة عند حذف بطاقة «' || v_card.app_name || '»'
    );
  END IF;

  -- Clean up any residual legacy group links safely (group_members uses app_id)
  IF to_regclass('public.group_members') IS NOT NULL THEN
    SELECT
      ARRAY_AGG(DISTINCT gm.group_id),
      ARRAY_AGG(DISTINCT gm.fingerprint_id) FILTER (WHERE gm.fingerprint_id IS NOT NULL)
    INTO v_affected_group_ids, v_fingerprint_ids
    FROM public.group_members gm
    WHERE gm.app_id = v_card.id;

    IF v_affected_group_ids IS NOT NULL AND array_length(v_affected_group_ids, 1) > 0 THEN
      PERFORM 1
      FROM public.test_groups tg
      WHERE tg.id = ANY(v_affected_group_ids)
      ORDER BY tg.id
      FOR UPDATE;
    END IF;
  END IF;

  IF to_regclass('public.group_private_messages') IS NOT NULL THEN
    DELETE FROM public.group_private_messages WHERE app_id = v_card.id;
  END IF;
  IF to_regclass('public.group_daily_proof_attempts') IS NOT NULL AND to_regclass('public.group_daily_proofs') IS NOT NULL THEN
    DELETE FROM public.group_daily_proof_attempts
    WHERE proof_id IN (SELECT id FROM public.group_daily_proofs WHERE app_id = v_card.id);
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

  IF to_regclass('public.exchange_requests') IS NOT NULL THEN
    DELETE FROM public.exchange_requests WHERE card_id = v_card.id OR tester_card_id = v_card.id;
  END IF;
  IF to_regclass('public.shared_sessions') IS NOT NULL THEN
    DELETE FROM public.shared_sessions WHERE card_id = v_card.id OR card_id_a = v_card.id OR card_id_b = v_card.id;
  END IF;
  IF to_regclass('public.daily_proofs') IS NOT NULL THEN
    DELETE FROM public.daily_proofs WHERE card_id = v_card.id;
  END IF;
  IF to_regclass('public.reviews') IS NOT NULL THEN
    DELETE FROM public.reviews WHERE card_id = v_card.id OR target_card_id = v_card.id;
  END IF;

  DELETE FROM public.cards WHERE id = v_card.id;

  IF v_is_admin THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, target_card_id, details)
    VALUES (
      v_uid,
      'admin_delete_card',
      v_card.owner_id,
      v_card.id,
      jsonb_build_object('app_name', v_card.app_name, 'released_stars', v_released_total)
    );
  END IF;

  RETURN jsonb_build_object(
    'deleted', true,
    'already_missing', false,
    'card_id', v_card.id,
    'app_id', v_card.id,
    'previous_icon_url', v_previous_icon,
    'released_stars', v_released_total
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.reconcile_firebase_uid_by_verified_email()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_jwt jsonb := COALESCE(auth.jwt(), '{}'::jsonb);
  v_jwt_email text := lower(trim(COALESCE(v_jwt ->> 'email', '')));
  v_jwt_verified boolean := COALESCE((v_jwt ->> 'email_verified')::boolean, false);
  v_old_ids text[];
  v_old_id text;
  v_caller_row public.users%ROWTYPE;
  v_caller_exists boolean := false;
  v_old_rec public.users%ROWTYPE;
  v_final_row public.users%ROWTYPE;
  v_merged_admin boolean := false;
  v_merged_banned boolean := false;
  v_merged_restricted boolean := false;
  v_merged_verified_badge boolean := false;
  v_merged_badges jsonb := '[]'::jsonb;
  v_merged_staff_role text := 'user';
  v_merged_staff_perms jsonb := '{}'::jsonb;
  v_merged_neg_notes integer := 0;
  v_merged_trust_score integer := 100;
  v_min_created timestamptz;
  v_best_name text;
  v_best_avatar text;
  v_canonical_email text;
  v_old_wallet public.user_wallets%ROWTYPE;
  v_new_wallet public.user_wallets%ROWTYPE;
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

  SELECT * INTO v_caller_row FROM public.users WHERE id = v_caller;
  v_caller_exists := FOUND;

  IF v_old_ids IS NULL OR array_length(v_old_ids, 1) IS NULL THEN
    IF v_caller_exists THEN
      RETURN to_jsonb(v_caller_row);
    END IF;
    RETURN NULL;
  END IF;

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
    COALESCE(bool_or(u.is_verified_badge), false),
    COALESCE(SUM(COALESCE(u.negative_notes_count, 0)), 0)::integer,
    COALESCE(MIN(COALESCE(u.trust_score, 100)), 100)::integer,
    MIN(u.created_at)
  INTO
    v_merged_admin,
    v_merged_banned,
    v_merged_restricted,
    v_merged_verified_badge,
    v_merged_neg_notes,
    v_merged_trust_score,
    v_min_created
  FROM public.users u
  WHERE u.id = v_caller OR u.id = ANY(v_old_ids);

  SELECT COALESCE(jsonb_agg(DISTINCT badge_val), '[]'::jsonb)
  INTO v_merged_badges
  FROM (
    SELECT jsonb_array_elements_text(
      CASE WHEN jsonb_typeof(u.user_badges) = 'array' THEN u.user_badges ELSE '[]'::jsonb END
    ) AS badge_val
    FROM public.users u
    WHERE u.id = v_caller OR u.id = ANY(v_old_ids)
  ) b
  WHERE trim(COALESCE(badge_val, '')) <> '';

  SELECT COALESCE((
    SELECT u.staff_role
    FROM public.users u
    WHERE (u.id = v_caller OR u.id = ANY(v_old_ids))
      AND u.staff_role IN ('supervisor', 'moderator')
    ORDER BY (u.id = v_caller) DESC, u.is_admin DESC, u.created_at ASC
    LIMIT 1
  ), 'user') INTO v_merged_staff_role;

  SELECT COALESCE((
    SELECT jsonb_object_agg(k, true)
    FROM (
      SELECT DISTINCT kv.key AS k
      FROM public.users u,
           jsonb_each(CASE WHEN jsonb_typeof(u.staff_permissions) = 'object' THEN u.staff_permissions ELSE '{}'::jsonb END) AS kv
      WHERE (u.id = v_caller OR u.id = ANY(v_old_ids))
        AND kv.value = 'true'::jsonb
    ) perms
  ), '{}'::jsonb) INTO v_merged_staff_perms;

  IF v_merged_staff_role = 'user' THEN
    v_merged_staff_perms := '{}'::jsonb;
  END IF;

  v_canonical_email := COALESCE(NULLIF(trim(v_old_rec.email), ''), v_jwt_email);
  v_best_name := COALESCE(
    NULLIF(NULLIF(trim(v_caller_row.name), ''), 'مطور TestHub'),
    NULLIF(NULLIF(trim(v_old_rec.name), ''), 'مطور TestHub'),
    NULLIF(trim(v_jwt ->> 'name'), ''),
    'مطور TestHub'
  );
  v_best_avatar := COALESCE(
    NULLIF(trim(v_caller_row.avatar_url), ''),
    NULLIF(trim(v_old_rec.avatar_url), ''),
    ''
  );

  -- Clear email on old rows first so idx_users_email_unique does not raise 23505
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
        is_verified_badge = v_merged_verified_badge,
        user_badges = v_merged_badges,
        staff_role = v_merged_staff_role,
        staff_permissions = v_merged_staff_perms,
        negative_notes_count = v_merged_neg_notes,
        trust_score = v_merged_trust_score,
        created_at = COALESCE(v_min_created, created_at),
        updated_at = now()
    WHERE id = v_caller;
  ELSE
    INSERT INTO public.users (
      id, email, name, avatar_url, is_email_verified,
      is_admin, is_banned, is_restricted,
      is_verified_badge, user_badges, staff_role, staff_permissions,
      trust_score, negative_notes_count, created_at, updated_at
    ) VALUES (
      v_caller, v_canonical_email, v_best_name, v_best_avatar, true,
      v_merged_admin, v_merged_banned, v_merged_restricted,
      v_merged_verified_badge, v_merged_badges, v_merged_staff_role, v_merged_staff_perms,
      v_merged_trust_score, v_merged_neg_notes, COALESCE(v_min_created, now()), now()
    ) ON CONFLICT (id) DO NOTHING;
  END IF;

  -- Merge legacy wallets before reparenting child records
  v_new_wallet := public.ensure_user_wallet(v_caller);
  FOREACH v_old_id IN ARRAY v_old_ids LOOP
    SELECT * INTO v_old_wallet FROM public.user_wallets WHERE user_id = v_old_id;
    IF FOUND THEN
      UPDATE public.user_wallets
      SET available_stars = available_stars + v_old_wallet.available_stars,
          reserved_stars = reserved_stars + v_old_wallet.reserved_stars,
          total_earned_stars = total_earned_stars + v_old_wallet.total_earned_stars,
          total_spent_stars = total_spent_stars + v_old_wallet.total_spent_stars,
          total_penalties_paid = total_penalties_paid + v_old_wallet.total_penalties_paid,
          total_penalties_received = total_penalties_received + v_old_wallet.total_penalties_received,
          violations_count = violations_count + v_old_wallet.violations_count,
          commitment_points = commitment_points + v_old_wallet.commitment_points,
          negative_notes_count = negative_notes_count + v_old_wallet.negative_notes_count,
          is_frozen = is_frozen OR v_old_wallet.is_frozen,
          freeze_reason = COALESCE(freeze_reason, v_old_wallet.freeze_reason),
          updated_at = now()
      WHERE user_id = v_caller;

      DELETE FROM public.user_wallets WHERE user_id = v_old_id;
    END IF;
  END LOOP;

  UPDATE public.cards SET owner_id = v_caller WHERE owner_id = ANY(v_old_ids);

  DELETE FROM public.individual_test_tasks t
  WHERE (t.tester_id = ANY(v_old_ids) AND (t.app_owner_id = v_caller OR t.app_owner_id = ANY(v_old_ids)))
     OR (t.tester_id = v_caller AND t.app_owner_id = ANY(v_old_ids));
  DELETE FROM public.individual_test_tasks t
  WHERE t.tester_id = ANY(v_old_ids)
    AND EXISTS (
      SELECT 1 FROM public.individual_test_tasks ex
      WHERE ex.card_id = t.card_id AND ex.tester_id = v_caller
    );
  UPDATE public.individual_test_tasks SET tester_id = v_caller WHERE tester_id = ANY(v_old_ids);
  UPDATE public.individual_test_tasks SET app_owner_id = v_caller WHERE app_owner_id = ANY(v_old_ids);

  DELETE FROM public.individual_proofs p
  WHERE (p.tester_id = ANY(v_old_ids) AND (p.app_owner_id = v_caller OR p.app_owner_id = ANY(v_old_ids)))
     OR (p.tester_id = v_caller AND p.app_owner_id = ANY(v_old_ids));
  UPDATE public.individual_proofs SET tester_id = v_caller WHERE tester_id = ANY(v_old_ids);
  UPDATE public.individual_proofs SET app_owner_id = v_caller WHERE app_owner_id = ANY(v_old_ids);
  UPDATE public.individual_proofs SET reviewed_by = v_caller WHERE reviewed_by = ANY(v_old_ids);

  UPDATE public.star_transactions SET user_id = v_caller WHERE user_id = ANY(v_old_ids);
  UPDATE public.star_transactions SET counterparty_user_id = v_caller WHERE counterparty_user_id = ANY(v_old_ids);

  DELETE FROM public.star_transfers x
  WHERE (x.from_user_id = ANY(v_old_ids) AND (x.to_user_id = v_caller OR x.to_user_id = ANY(v_old_ids)))
     OR (x.from_user_id = v_caller AND x.to_user_id = ANY(v_old_ids));
  UPDATE public.star_transfers SET from_user_id = v_caller WHERE from_user_id = ANY(v_old_ids);
  UPDATE public.star_transfers SET to_user_id = v_caller WHERE to_user_id = ANY(v_old_ids);

  UPDATE public.user_violations SET user_id = v_caller WHERE user_id = ANY(v_old_ids);
  UPDATE public.user_violations SET beneficiary_owner_id = v_caller WHERE beneficiary_owner_id = ANY(v_old_ids);
  UPDATE public.admin_audit_logs SET target_user_id = v_caller WHERE target_user_id = ANY(v_old_ids);
  UPDATE public.notifications SET user_id = v_caller WHERE user_id = ANY(v_old_ids);
  UPDATE public.reviews SET reviewed_user_id = v_caller WHERE reviewed_user_id = ANY(v_old_ids);
  UPDATE public.reviews SET reviewer_id = v_caller WHERE reviewer_id = ANY(v_old_ids);

  DELETE FROM public.users WHERE id = ANY(v_old_ids);

  SELECT * INTO v_final_row FROM public.users WHERE id = v_caller;
  RETURN to_jsonb(v_final_row);
END;
$$;

-- ============================================================================
-- SECTION 11: RPC Grants & Realtime Publication
-- ============================================================================

REVOKE ALL ON FUNCTION public.firebase_uid() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.firebase_uid() TO anon, authenticated;

REVOKE ALL ON FUNCTION public.is_app_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_app_admin() TO anon, authenticated;

REVOKE ALL ON FUNCTION public.is_user_unfrozen_and_active(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_user_unfrozen_and_active(text) TO anon, authenticated;

-- Internal helpers (must NOT be directly callable by clients)
REVOKE ALL ON FUNCTION public.ensure_user_wallet(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.refresh_owner_cards_balance_status(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.evaluate_user_commitment_badges(text) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.get_star_system_settings() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_star_system_settings() TO anon, authenticated;

REVOKE ALL ON FUNCTION public.admin_update_star_system_settings(integer, integer, integer, integer, integer, integer, integer, integer, integer, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_update_star_system_settings(integer, integer, integer, integer, integer, integer, integer, integer, integer, jsonb) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.publish_individual_card_atomic(text, text, text, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.publish_individual_card_atomic(text, text, text, text, text, text, text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.start_individual_test_task_atomic(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.start_individual_test_task_atomic(text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.record_individual_task_step_atomic(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_individual_task_step_atomic(uuid, text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.submit_individual_proof_atomic(uuid, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_individual_proof_atomic(uuid, text, text, text, text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.review_individual_proof_atomic(uuid, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.review_individual_proof_atomic(uuid, text, text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.settle_missed_testing_days_and_grace_atomic(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.settle_missed_testing_days_and_grace_atomic(text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.get_my_individual_testing_state() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_my_individual_testing_state() TO anon, authenticated;

REVOKE ALL ON FUNCTION public.admin_get_star_dashboard_state() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_get_star_dashboard_state() TO anon, authenticated;

REVOKE ALL ON FUNCTION public.admin_unfreeze_user_atomic(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_unfreeze_user_atomic(text, text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.admin_restore_card_atomic(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_restore_card_atomic(text, text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.admin_adjust_user_stars_atomic(text, integer, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_adjust_user_stars_atomic(text, integer, text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.delete_card_with_cascade_atomic(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.delete_card_with_cascade_atomic(text) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.reconcile_firebase_uid_by_verified_email() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reconcile_firebase_uid_by_verified_email() TO anon, authenticated;

ALTER TABLE public.user_wallets REPLICA IDENTITY FULL;
ALTER TABLE public.individual_test_tasks REPLICA IDENTITY FULL;
ALTER TABLE public.individual_proofs REPLICA IDENTITY FULL;
ALTER TABLE public.star_transactions REPLICA IDENTITY FULL;
ALTER TABLE public.star_transfers REPLICA IDENTITY FULL;
ALTER TABLE public.user_violations REPLICA IDENTITY FULL;
ALTER TABLE public.star_system_settings REPLICA IDENTITY FULL;

DO $$
DECLARE
  v_tbl text;
BEGIN
  FOR v_tbl IN SELECT unnest(ARRAY[
    'user_wallets',
    'individual_test_tasks',
    'individual_proofs',
    'star_transactions',
    'star_transfers',
    'user_violations',
    'star_system_settings'
  ]) LOOP
    IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
       AND NOT EXISTS (
         SELECT 1 FROM pg_publication_tables
         WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = v_tbl
       ) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', v_tbl);
    END IF;
  END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';
