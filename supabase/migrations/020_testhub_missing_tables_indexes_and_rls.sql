-- ============================================================================
-- TestHub Migration 020: All Missing Tables, Columns, Indexes & RLS Policies
-- ============================================================================
-- Strictly Idempotent (IF NOT EXISTS / DROP POLICY IF EXISTS / ON CONFLICT)
-- Zero modifications to src/ and zero destructive DROP TABLE / TRUNCATE / DELETE.
-- Extracts and guarantees every table, column, index, and RLS policy required
-- by src/ across the core platform, UI settings, and individual star economy:
--   - public.users
--   - public.cards
--   - public.reviews
--   - public.notifications
--   - public.app_ui_settings
--   - public.star_system_settings
--   - public.user_wallets
--   - public.individual_test_tasks
--   - public.individual_proofs
--   - public.individual_proof_attempts
--   - public.star_transactions
--   - public.star_transfers
--   - public.user_violations
--   - public.admin_audit_logs
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ============================================================================
-- SECTION 1: RLS Helper Functions Prerequisite
-- ============================================================================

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
-- SECTION 2: Core Tables & Missing Columns
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.users (
  id text PRIMARY KEY,
  email text NOT NULL DEFAULT '',
  name text NOT NULL DEFAULT 'مطور TestHub',
  avatar_url text NOT NULL DEFAULT '',
  is_email_verified boolean NOT NULL DEFAULT false,
  is_admin boolean NOT NULL DEFAULT false,
  is_banned boolean NOT NULL DEFAULT false,
  is_restricted boolean NOT NULL DEFAULT false,
  is_verified_badge boolean NOT NULL DEFAULT false,
  user_badges jsonb NOT NULL DEFAULT '[]'::jsonb,
  staff_role text NOT NULL DEFAULT 'user',
  staff_permissions jsonb NOT NULL DEFAULT '{}'::jsonb,
  trust_score integer NOT NULL DEFAULT 100,
  negative_notes_count integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.users
  ADD COLUMN IF NOT EXISTS email text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS name text NOT NULL DEFAULT 'مطور TestHub',
  ADD COLUMN IF NOT EXISTS avatar_url text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS is_email_verified boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS is_admin boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS is_banned boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS is_restricted boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS is_verified_badge boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS staff_role text NOT NULL DEFAULT 'user',
  ADD COLUMN IF NOT EXISTS staff_permissions jsonb NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS trust_score integer NOT NULL DEFAULT 100,
  ADD COLUMN IF NOT EXISTS negative_notes_count integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();

DO $$
DECLARE
  v_data_type text;
BEGIN
  SELECT c.data_type INTO v_data_type
  FROM information_schema.columns c
  WHERE c.table_schema = 'public' AND c.table_name = 'users' AND c.column_name = 'user_badges';

  IF v_data_type IS NULL THEN
    ALTER TABLE public.users ADD COLUMN user_badges jsonb NOT NULL DEFAULT '[]'::jsonb;
  ELSIF v_data_type = 'ARRAY' THEN
    ALTER TABLE public.users ALTER COLUMN user_badges DROP DEFAULT;
    ALTER TABLE public.users ALTER COLUMN user_badges TYPE jsonb USING COALESCE(to_jsonb(user_badges), '[]'::jsonb);
    UPDATE public.users SET user_badges = '[]'::jsonb WHERE user_badges IS NULL;
    ALTER TABLE public.users ALTER COLUMN user_badges SET DEFAULT '[]'::jsonb;
    ALTER TABLE public.users ALTER COLUMN user_badges SET NOT NULL;
  END IF;
END $$;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_users_staff_role' AND conrelid = 'public.users'::regclass
  ) THEN
    ALTER TABLE public.users
      ADD CONSTRAINT chk_users_staff_role
      CHECK (staff_role IN ('user', 'supervisor', 'moderator')) NOT VALID;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.has_staff_permission(p_perm text)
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
      AND COALESCE(u.is_banned, false) = false
      AND COALESCE(u.is_restricted, false) = false
      AND COALESCE(u.staff_role, 'user') IN ('supervisor', 'moderator')
      AND COALESCE((u.staff_permissions ->> p_perm)::boolean, false) = true
  );
$$;

CREATE TABLE IF NOT EXISTS public.cards (
  id text PRIMARY KEY,
  local_code text,
  local_url text,
  shareable_url text,
  owner_id text NOT NULL,
  owner_name text NOT NULL DEFAULT '',
  owner_avatar text NOT NULL DEFAULT '',
  app_icon_url text NOT NULL DEFAULT '',
  app_name text NOT NULL DEFAULT '',
  package_name text,
  status text NOT NULL DEFAULT 'available',
  reward_stars_snapshot integer NOT NULL DEFAULT 17,
  download_reward_snapshot integer NOT NULL DEFAULT 3,
  daily_reward_snapshot integer NOT NULL DEFAULT 1,
  required_testers_count integer NOT NULL DEFAULT 14,
  joined_testers_count integer NOT NULL DEFAULT 0,
  active_testers_count integer NOT NULL DEFAULT 0,
  completed_testers_count integer NOT NULL DEFAULT 0,
  testing_days_count integer NOT NULL DEFAULT 0,
  max_daily_days integer NOT NULL DEFAULT 14,
  testing_start_date timestamptz,
  day14_notified boolean NOT NULL DEFAULT false,
  insufficient_balance_since timestamptz,
  deleted_reason text,
  deleted_at timestamptz,
  deleted_by text,
  group_url text NOT NULL DEFAULT '',
  opt_in_url text NOT NULL DEFAULT '',
  play_store_url text NOT NULL DEFAULT '',
  is_group_only boolean NOT NULL DEFAULT false,
  is_paused boolean NOT NULL DEFAULT false,
  is_pinned boolean NOT NULL DEFAULT false,
  is_suspended boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.cards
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
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_cards_individual_status' AND conrelid = 'public.cards'::regclass
  ) THEN
    ALTER TABLE public.cards
      ADD CONSTRAINT chk_cards_individual_status
      CHECK (status IN ('available', 'testing', 'completed', 'insufficient_balance', 'suspended', 'deleted_violations')) NOT VALID;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.reviews (
  id text PRIMARY KEY,
  reviewed_user_id text NOT NULL,
  card_id text,
  target_card_id text,
  reviewer_id text NOT NULL,
  reviewer_name text NOT NULL DEFAULT 'مطور',
  reviewer_avatar text NOT NULL DEFAULT '',
  type text NOT NULL DEFAULT 'positive',
  rating integer NOT NULL DEFAULT 5,
  reason text NOT NULL DEFAULT 'تقييم عام',
  comment text,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.reviews
  ADD COLUMN IF NOT EXISTS card_id text,
  ADD COLUMN IF NOT EXISTS target_card_id text,
  ADD COLUMN IF NOT EXISTS reason text NOT NULL DEFAULT 'تقييم عام',
  ADD COLUMN IF NOT EXISTS comment text;

CREATE TABLE IF NOT EXISTS public.notifications (
  id text PRIMARY KEY,
  user_id text NOT NULL,
  title text NOT NULL,
  body text NOT NULL DEFAULT '',
  type text NOT NULL DEFAULT 'info',
  is_read boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.app_ui_settings (
  id text PRIMARY KEY,
  border_color text NOT NULL DEFAULT '#3b82f6',
  border_width integer NOT NULL DEFAULT 2,
  background_color text NULL DEFAULT '#172033',
  text_color text NULL DEFAULT '#ffffff',
  accent_color text NULL DEFAULT '#fef3c7',
  is_enabled boolean NOT NULL DEFAULT false,
  marquee_text text NOT NULL DEFAULT '',
  duration_seconds integer NOT NULL DEFAULT 20,
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by text NULL
);

ALTER TABLE public.app_ui_settings
  ADD COLUMN IF NOT EXISTS background_color text DEFAULT '#172033',
  ADD COLUMN IF NOT EXISTS text_color text DEFAULT '#ffffff',
  ADD COLUMN IF NOT EXISTS accent_color text DEFAULT '#fef3c7',
  ADD COLUMN IF NOT EXISTS is_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS marquee_text text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS duration_seconds integer NOT NULL DEFAULT 20,
  ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS updated_by text NULL;

INSERT INTO public.app_ui_settings (id, border_color, border_width)
VALUES ('group_card_frame', '#3b82f6', 2)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.app_ui_settings (id, border_color, border_width, background_color, text_color, accent_color)
VALUES ('group_name_badge', '#f59e0b', 2, '#3b1704', '#ffffff', '#fef3c7')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.app_ui_settings (
  id, is_enabled, marquee_text, text_color, background_color, border_color, border_width, duration_seconds
) VALUES (
  'announcement_marquee', false, '', '#ffffff', '#172033', '#6366f1', 1, 20
)
ON CONFLICT (id) DO NOTHING;

-- ============================================================================
-- SECTION 3: Missing Individual Star Economy Tables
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

INSERT INTO public.user_wallets (user_id)
SELECT u.id FROM public.users u
ON CONFLICT (user_id) DO NOTHING;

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

CREATE TABLE IF NOT EXISTS public.admin_audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id text NOT NULL,
  action_type text NOT NULL,
  target_user_id text,
  target_card_id text,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- ============================================================================
-- SECTION 4: All Indexes (Core + Star System + Query Optimization)
-- ============================================================================

CREATE UNIQUE INDEX IF NOT EXISTS idx_users_email_unique
  ON public.users (LOWER(email))
  WHERE email IS NOT NULL AND TRIM(email) <> '';

CREATE INDEX IF NOT EXISTS idx_users_staff_role
  ON public.users (staff_role)
  WHERE staff_role IN ('supervisor', 'moderator');

CREATE INDEX IF NOT EXISTS idx_cards_owner_id
  ON public.cards (owner_id);

CREATE INDEX IF NOT EXISTS idx_cards_individual_status_created
  ON public.cards (status, is_pinned DESC, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_cards_owner_status
  ON public.cards (owner_id, status);

CREATE INDEX IF NOT EXISTS idx_reviews_reviewed_user_id
  ON public.reviews (reviewed_user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_reviews_card_id
  ON public.reviews (COALESCE(card_id, target_card_id));

CREATE INDEX IF NOT EXISTS idx_notifications_user_id
  ON public.notifications (user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_notifications_user_unread
  ON public.notifications (user_id, is_read)
  WHERE is_read = false;

CREATE INDEX IF NOT EXISTS idx_user_wallets_frozen_violations
  ON public.user_wallets (is_frozen, violations_count, updated_at DESC);

CREATE INDEX IF NOT EXISTS idx_ind_tasks_tester_status
  ON public.individual_test_tasks (tester_id, status, updated_at DESC);

CREATE INDEX IF NOT EXISTS idx_ind_tasks_owner_status
  ON public.individual_test_tasks (app_owner_id, status, updated_at DESC);

CREATE INDEX IF NOT EXISTS idx_ind_tasks_card
  ON public.individual_test_tasks (card_id, status);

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

CREATE INDEX IF NOT EXISTS idx_ind_proofs_pending_queue
  ON public.individual_proofs (status, submitted_at ASC)
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS idx_ind_proofs_storage_path
  ON public.individual_proofs (storage_path);

CREATE INDEX IF NOT EXISTS idx_ind_proof_attempts_proof_attempt
  ON public.individual_proof_attempts (proof_id, attempt_number DESC);

CREATE INDEX IF NOT EXISTS idx_ind_proof_attempts_task
  ON public.individual_proof_attempts (task_id, submitted_at DESC);

CREATE INDEX IF NOT EXISTS idx_star_tx_user_created
  ON public.star_transactions (user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_star_tx_counterparty_created
  ON public.star_transactions (counterparty_user_id, created_at DESC)
  WHERE counterparty_user_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_star_tx_created
  ON public.star_transactions (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_star_transfers_participants
  ON public.star_transfers (from_user_id, to_user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_star_transfers_to_user_created
  ON public.star_transfers (to_user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_star_transfers_created
  ON public.star_transfers (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_user_violations_user_created
  ON public.user_violations (user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_user_violations_created
  ON public.user_violations (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_admin_audit_logs_created
  ON public.admin_audit_logs (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_admin_audit_logs_target_user
  ON public.admin_audit_logs (target_user_id, created_at DESC)
  WHERE target_user_id IS NOT NULL;

-- ============================================================================
-- SECTION 5: Row-Level Security (RLS) & Table Privileges
-- ============================================================================

-- public.users
ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS users_select_authenticated ON public.users;
CREATE POLICY users_select_authenticated ON public.users
  FOR SELECT TO authenticated
  USING (public.firebase_uid() IS NOT NULL);

DROP POLICY IF EXISTS users_insert_self ON public.users;
CREATE POLICY users_insert_self ON public.users
  FOR INSERT TO authenticated
  WITH CHECK (
    id = public.firebase_uid()
    AND (
      public.is_app_admin()
      OR (
        COALESCE(is_admin, false) = false
        AND COALESCE(is_banned, false) = false
        AND COALESCE(is_restricted, false) = false
        AND COALESCE(is_verified_badge, false) = false
        AND COALESCE(user_badges, '[]'::jsonb) = '[]'::jsonb
        AND COALESCE(staff_role, 'user') = 'user'
        AND COALESCE(staff_permissions, '{}'::jsonb) = '{}'::jsonb
      )
    )
  );

DROP POLICY IF EXISTS users_update_self_or_admin ON public.users;
CREATE POLICY users_update_self_or_admin ON public.users
  FOR UPDATE TO authenticated
  USING (
    id = public.firebase_uid()
    OR public.is_app_admin()
    OR (
      public.has_staff_permission('moderate_users')
      AND id <> public.firebase_uid()
      AND COALESCE(is_admin, false) = false
    )
  )
  WITH CHECK (
    public.is_app_admin()
    OR (
      id = public.firebase_uid()
      AND is_admin IS NOT DISTINCT FROM (SELECT u.is_admin FROM public.users u WHERE u.id = users.id)
      AND is_banned IS NOT DISTINCT FROM (SELECT u.is_banned FROM public.users u WHERE u.id = users.id)
      AND is_restricted IS NOT DISTINCT FROM (SELECT u.is_restricted FROM public.users u WHERE u.id = users.id)
      AND is_verified_badge IS NOT DISTINCT FROM (SELECT u.is_verified_badge FROM public.users u WHERE u.id = users.id)
      AND user_badges IS NOT DISTINCT FROM (SELECT u.user_badges FROM public.users u WHERE u.id = users.id)
      AND staff_role IS NOT DISTINCT FROM (SELECT u.staff_role FROM public.users u WHERE u.id = users.id)
      AND staff_permissions IS NOT DISTINCT FROM (SELECT u.staff_permissions FROM public.users u WHERE u.id = users.id)
      AND trust_score IS NOT DISTINCT FROM (SELECT u.trust_score FROM public.users u WHERE u.id = users.id)
      AND negative_notes_count IS NOT DISTINCT FROM (SELECT u.negative_notes_count FROM public.users u WHERE u.id = users.id)
    )
    OR (
      public.has_staff_permission('moderate_users')
      AND id <> public.firebase_uid()
      AND COALESCE((SELECT u.is_admin FROM public.users u WHERE u.id = users.id), false) = false
      AND is_admin IS NOT DISTINCT FROM (SELECT u.is_admin FROM public.users u WHERE u.id = users.id)
      AND is_verified_badge IS NOT DISTINCT FROM (SELECT u.is_verified_badge FROM public.users u WHERE u.id = users.id)
      AND user_badges IS NOT DISTINCT FROM (SELECT u.user_badges FROM public.users u WHERE u.id = users.id)
      AND staff_role IS NOT DISTINCT FROM (SELECT u.staff_role FROM public.users u WHERE u.id = users.id)
      AND staff_permissions IS NOT DISTINCT FROM (SELECT u.staff_permissions FROM public.users u WHERE u.id = users.id)
      AND trust_score IS NOT DISTINCT FROM (SELECT u.trust_score FROM public.users u WHERE u.id = users.id)
      AND negative_notes_count IS NOT DISTINCT FROM (SELECT u.negative_notes_count FROM public.users u WHERE u.id = users.id)
    )
  );

DROP POLICY IF EXISTS users_delete_admin_only ON public.users;
CREATE POLICY users_delete_admin_only ON public.users
  FOR DELETE TO authenticated
  USING (public.is_app_admin());

-- public.cards
ALTER TABLE public.cards ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS cards_select_public_or_owner ON public.cards;
CREATE POLICY cards_select_public_or_owner ON public.cards
  FOR SELECT TO anon, authenticated
  USING (
    public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
    OR owner_id = public.firebase_uid()
    OR (
      COALESCE(status, 'available') <> 'deleted_violations'
      AND COALESCE(is_suspended, false) = false
      AND COALESCE(is_group_only, false) = false
    )
  );

DROP POLICY IF EXISTS cards_insert_owner ON public.cards;
CREATE POLICY cards_insert_owner ON public.cards
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

DROP POLICY IF EXISTS cards_update_owner_or_admin ON public.cards;
CREATE POLICY cards_update_owner_or_admin ON public.cards
  FOR UPDATE TO authenticated
  USING (
    owner_id = public.firebase_uid()
    OR public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
  )
  WITH CHECK (
    owner_id = public.firebase_uid()
    OR public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
  );

DROP POLICY IF EXISTS cards_delete_owner_or_admin ON public.cards;
CREATE POLICY cards_delete_owner_or_admin ON public.cards
  FOR DELETE TO authenticated
  USING (
    owner_id = public.firebase_uid()
    OR public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
  );

-- public.reviews
ALTER TABLE public.reviews ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS reviews_select_public ON public.reviews;
CREATE POLICY reviews_select_public ON public.reviews
  FOR SELECT TO anon, authenticated
  USING (true);

DROP POLICY IF EXISTS reviews_insert_reviewer ON public.reviews;
CREATE POLICY reviews_insert_reviewer ON public.reviews
  FOR INSERT TO authenticated
  WITH CHECK (
    reviewer_id = public.firebase_uid()
    AND reviewed_user_id <> reviewer_id
    AND type IN ('positive', 'negative')
  );

DROP POLICY IF EXISTS reviews_delete_admin_or_card_owner ON public.reviews;
CREATE POLICY reviews_delete_admin_or_card_owner ON public.reviews
  FOR DELETE TO authenticated
  USING (
    public.is_app_admin()
    OR EXISTS (
      SELECT 1 FROM public.cards c
      WHERE c.id = COALESCE(reviews.card_id, reviews.target_card_id)
        AND c.owner_id = public.firebase_uid()
    )
  );

-- public.notifications
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS notifications_select_recipient ON public.notifications;
CREATE POLICY notifications_select_recipient ON public.notifications
  FOR SELECT TO authenticated
  USING (user_id = public.firebase_uid() OR public.is_app_admin());

DROP POLICY IF EXISTS notifications_insert_authenticated ON public.notifications;
DROP POLICY IF EXISTS notifications_insert_self_or_admin ON public.notifications;
CREATE POLICY notifications_insert_self_or_admin ON public.notifications
  FOR INSERT TO authenticated
  WITH CHECK (
    user_id = public.firebase_uid()
    OR public.is_app_admin()
    OR public.has_staff_permission('manage_cards')
    OR public.has_staff_permission('moderate_users')
  );

DROP POLICY IF EXISTS notifications_update_recipient ON public.notifications;
CREATE POLICY notifications_update_recipient ON public.notifications
  FOR UPDATE TO authenticated
  USING (user_id = public.firebase_uid() OR public.is_app_admin());

DROP POLICY IF EXISTS notifications_delete_recipient ON public.notifications;
CREATE POLICY notifications_delete_recipient ON public.notifications
  FOR DELETE TO authenticated
  USING (user_id = public.firebase_uid() OR public.is_app_admin());

-- public.app_ui_settings
ALTER TABLE public.app_ui_settings ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS app_ui_settings_select_all ON public.app_ui_settings;
CREATE POLICY app_ui_settings_select_all ON public.app_ui_settings
  FOR SELECT TO anon, authenticated
  USING (true);

DROP POLICY IF EXISTS app_ui_settings_insert_admin ON public.app_ui_settings;
CREATE POLICY app_ui_settings_insert_admin ON public.app_ui_settings
  FOR INSERT TO authenticated
  WITH CHECK (public.is_app_admin() OR public.has_staff_permission('manage_ui'));

DROP POLICY IF EXISTS app_ui_settings_update_admin ON public.app_ui_settings;
CREATE POLICY app_ui_settings_update_admin ON public.app_ui_settings
  FOR UPDATE TO authenticated
  USING (public.is_app_admin() OR public.has_staff_permission('manage_ui'))
  WITH CHECK (public.is_app_admin() OR public.has_staff_permission('manage_ui'));

-- public.star_system_settings
ALTER TABLE public.star_system_settings ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS star_system_settings_select_all ON public.star_system_settings;
CREATE POLICY star_system_settings_select_all ON public.star_system_settings
  FOR SELECT TO anon, authenticated
  USING (true);

DROP POLICY IF EXISTS star_system_settings_admin_update ON public.star_system_settings;
CREATE POLICY star_system_settings_admin_update ON public.star_system_settings
  FOR UPDATE TO authenticated
  USING (public.is_app_admin())
  WITH CHECK (public.is_app_admin());

-- public.user_wallets
ALTER TABLE public.user_wallets ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS user_wallets_select_own_or_admin ON public.user_wallets;
CREATE POLICY user_wallets_select_own_or_admin ON public.user_wallets
  FOR SELECT TO authenticated
  USING (user_id = public.firebase_uid() OR public.is_app_admin());

-- public.individual_test_tasks
ALTER TABLE public.individual_test_tasks ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS ind_tasks_select_participant_or_admin ON public.individual_test_tasks;
CREATE POLICY ind_tasks_select_participant_or_admin ON public.individual_test_tasks
  FOR SELECT TO authenticated
  USING (
    tester_id = public.firebase_uid()
    OR app_owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );

-- public.individual_proofs
ALTER TABLE public.individual_proofs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS ind_proofs_select_participant_or_admin ON public.individual_proofs;
CREATE POLICY ind_proofs_select_participant_or_admin ON public.individual_proofs
  FOR SELECT TO authenticated
  USING (
    tester_id = public.firebase_uid()
    OR app_owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );

-- public.individual_proof_attempts
ALTER TABLE public.individual_proof_attempts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS ind_proof_attempts_select_participant_or_admin ON public.individual_proof_attempts;
CREATE POLICY ind_proof_attempts_select_participant_or_admin ON public.individual_proof_attempts
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.individual_proofs p
      WHERE p.id = individual_proof_attempts.proof_id
        AND (
          p.tester_id = public.firebase_uid()
          OR p.app_owner_id = public.firebase_uid()
          OR public.is_app_admin()
        )
    )
  );

-- public.star_transactions
ALTER TABLE public.star_transactions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS star_transactions_select_own_or_admin ON public.star_transactions;
CREATE POLICY star_transactions_select_own_or_admin ON public.star_transactions
  FOR SELECT TO authenticated
  USING (
    user_id = public.firebase_uid()
    OR counterparty_user_id = public.firebase_uid()
    OR public.is_app_admin()
  );

-- public.star_transfers
ALTER TABLE public.star_transfers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS star_transfers_select_participant_or_admin ON public.star_transfers;
CREATE POLICY star_transfers_select_participant_or_admin ON public.star_transfers
  FOR SELECT TO authenticated
  USING (
    from_user_id = public.firebase_uid()
    OR to_user_id = public.firebase_uid()
    OR public.is_app_admin()
  );

-- public.user_violations
ALTER TABLE public.user_violations ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS user_violations_select_participant_or_admin ON public.user_violations;
CREATE POLICY user_violations_select_participant_or_admin ON public.user_violations
  FOR SELECT TO authenticated
  USING (
    user_id = public.firebase_uid()
    OR beneficiary_owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );

-- public.admin_audit_logs
ALTER TABLE public.admin_audit_logs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS admin_audit_logs_select_admin ON public.admin_audit_logs;
CREATE POLICY admin_audit_logs_select_admin ON public.admin_audit_logs
  FOR SELECT TO authenticated
  USING (public.is_app_admin());

-- Table Grants
REVOKE ALL ON TABLE public.star_system_settings FROM PUBLIC;
GRANT SELECT ON TABLE public.star_system_settings TO anon, authenticated;

REVOKE ALL ON TABLE public.user_wallets FROM PUBLIC;
GRANT SELECT ON TABLE public.user_wallets TO authenticated;

REVOKE ALL ON TABLE public.individual_test_tasks FROM PUBLIC;
GRANT SELECT ON TABLE public.individual_test_tasks TO authenticated;

REVOKE ALL ON TABLE public.individual_proofs FROM PUBLIC;
GRANT SELECT ON TABLE public.individual_proofs TO authenticated;

REVOKE ALL ON TABLE public.individual_proof_attempts FROM PUBLIC;
GRANT SELECT ON TABLE public.individual_proof_attempts TO authenticated;

REVOKE ALL ON TABLE public.star_transactions FROM PUBLIC;
GRANT SELECT ON TABLE public.star_transactions TO authenticated;

REVOKE ALL ON TABLE public.star_transfers FROM PUBLIC;
GRANT SELECT ON TABLE public.star_transfers TO authenticated;

REVOKE ALL ON TABLE public.user_violations FROM PUBLIC;
GRANT SELECT ON TABLE public.user_violations TO authenticated;

REVOKE ALL ON TABLE public.admin_audit_logs FROM PUBLIC;
GRANT SELECT ON TABLE public.admin_audit_logs TO authenticated;

REVOKE ALL ON TABLE public.app_ui_settings FROM PUBLIC;
GRANT SELECT ON TABLE public.app_ui_settings TO anon;
GRANT SELECT, INSERT, UPDATE ON TABLE public.app_ui_settings TO authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.users TO authenticated;
GRANT SELECT ON TABLE public.cards TO anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.cards TO authenticated;
GRANT SELECT ON TABLE public.reviews TO anon;
GRANT SELECT, INSERT, DELETE ON TABLE public.reviews TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.notifications TO authenticated;

REVOKE ALL ON FUNCTION public.firebase_uid() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.firebase_uid() TO anon, authenticated;
REVOKE ALL ON FUNCTION public.is_app_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_app_admin() TO anon, authenticated;
REVOKE ALL ON FUNCTION public.has_staff_permission(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.has_staff_permission(text) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
