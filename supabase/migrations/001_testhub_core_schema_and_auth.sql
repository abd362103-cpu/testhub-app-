-- ============================================================================
-- TestHub Comprehensive Schema, Backfill, Constraints, Atomic RPCs, RLS & Storage
-- Compatible with Firebase Authentication + Supabase Third-Party Auth (JWT sub = text)
-- Non-destructive & Idempotent: safely upgrades existing camelCase or partial tables
-- without deleting or overwriting existing data.
-- ============================================================================

-- 1. Helper Functions for Firebase Third-Party Auth JWT Claims
-- NOTE: Never call auth.uid() on Firebase UIDs because Firebase UIDs are 28-char
-- alphanumeric strings (not UUIDs), which causes Postgres uuid cast errors.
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

-- 2. Users Table + Non-Destructive Legacy Backfill
CREATE TABLE IF NOT EXISTS public.users (
  id text PRIMARY KEY,
  email text NOT NULL DEFAULT '',
  name text NOT NULL DEFAULT 'مطور TestHub',
  avatar_url text NOT NULL DEFAULT '',
  is_email_verified boolean NOT NULL DEFAULT false,
  is_admin boolean NOT NULL DEFAULT false,
  is_banned boolean NOT NULL DEFAULT false,
  is_restricted boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.users ADD COLUMN IF NOT EXISTS email text NOT NULL DEFAULT '';
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS name text NOT NULL DEFAULT 'مطور TestHub';
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS avatar_url text NOT NULL DEFAULT '';
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS is_email_verified boolean NOT NULL DEFAULT false;
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS is_admin boolean NOT NULL DEFAULT false;
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS is_banned boolean NOT NULL DEFAULT false;
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS is_restricted boolean NOT NULL DEFAULT false;
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();

DO $$
DECLARE
  col_name text;
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'users' AND column_name = 'avatarUrl') THEN
    EXECUTE 'UPDATE public.users SET avatar_url = COALESCE(NULLIF(avatar_url, ''''), "avatarUrl"::text, '''') WHERE "avatarUrl" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'users' AND column_name = 'isEmailVerified') THEN
    EXECUTE 'UPDATE public.users SET is_email_verified = COALESCE(is_email_verified, false) OR COALESCE("isEmailVerified"::boolean, false) WHERE "isEmailVerified" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'users' AND column_name = 'createdAt') THEN
    EXECUTE 'UPDATE public.users SET created_at = COALESCE(NULLIF("createdAt"::text, '''')::timestamptz, created_at, now()) WHERE "createdAt" IS NOT NULL';
  END IF;

  FOREACH col_name IN ARRAY ARRAY['avatarUrl', 'isEmailVerified', 'createdAt', 'role', 'permissions'] LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'users' AND column_name = col_name AND is_nullable = 'NO') THEN
      EXECUTE format('ALTER TABLE public.users ALTER COLUMN %I DROP NOT NULL', col_name);
    END IF;
  END LOOP;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS idx_users_email_unique
  ON public.users (LOWER(email))
  WHERE email IS NOT NULL AND TRIM(email) <> '';

CREATE OR REPLACE FUNCTION public.is_app_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = public.firebase_uid()
      AND u.is_admin = true
  );
$$;

CREATE OR REPLACE FUNCTION public.is_user_active_account()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.firebase_uid() IS NOT NULL
    AND NOT EXISTS (
      SELECT 1
      FROM public.users u
      WHERE u.id = public.firebase_uid()
        AND (u.is_banned = true OR u.is_restricted = true)
    );
$$;

-- 3. Cards Table + Non-Destructive Legacy Backfill
CREATE TABLE IF NOT EXISTS public.cards (
  id text PRIMARY KEY,
  local_code text,
  local_url text,
  shareable_url text,
  owner_id text NOT NULL,
  owner_name text NOT NULL DEFAULT '',
  owner_avatar text NOT NULL DEFAULT '',
  app_icon_url text NOT NULL DEFAULT '',
  app_name text NOT NULL,
  required_testers_count integer NOT NULL DEFAULT 12,
  joined_testers_count integer NOT NULL DEFAULT 0,
  testing_days_count integer NOT NULL DEFAULT 0,
  testing_start_date timestamptz,
  day14_notified boolean NOT NULL DEFAULT false,
  group_url text NOT NULL,
  opt_in_url text NOT NULL,
  play_store_url text NOT NULL,
  is_paused boolean NOT NULL DEFAULT false,
  is_pinned boolean NOT NULL DEFAULT false,
  is_suspended boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS local_code text;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS local_url text;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS shareable_url text;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS owner_id text;
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS owner_name text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS owner_avatar text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS app_icon_url text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS app_name text NOT NULL DEFAULT '';
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS required_testers_count integer NOT NULL DEFAULT 12;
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
ALTER TABLE public.cards ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

DO $$
DECLARE
  col_name text;
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'localCode') THEN
    EXECUTE 'UPDATE public.cards SET local_code = COALESCE(NULLIF(local_code, ''''), "localCode"::text) WHERE "localCode" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'localUrl') THEN
    EXECUTE 'UPDATE public.cards SET local_url = COALESCE(NULLIF(local_url, ''''), "localUrl"::text) WHERE "localUrl" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'shareableUrl') THEN
    EXECUTE 'UPDATE public.cards SET shareable_url = COALESCE(NULLIF(shareable_url, ''''), "shareableUrl"::text) WHERE "shareableUrl" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'ownerId') THEN
    EXECUTE 'UPDATE public.cards SET owner_id = COALESCE(NULLIF(owner_id, ''''), "ownerId"::text) WHERE "ownerId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'ownerName') THEN
    EXECUTE 'UPDATE public.cards SET owner_name = COALESCE(NULLIF(owner_name, ''''), "ownerName"::text, '''') WHERE "ownerName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'ownerAvatar') THEN
    EXECUTE 'UPDATE public.cards SET owner_avatar = COALESCE(NULLIF(owner_avatar, ''''), "ownerAvatar"::text, '''') WHERE "ownerAvatar" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'appIcon') THEN
    EXECUTE 'UPDATE public.cards SET app_icon_url = COALESCE(NULLIF(app_icon_url, ''''), "appIcon"::text, '''') WHERE "appIcon" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'appName') THEN
    EXECUTE 'UPDATE public.cards SET app_name = COALESCE(NULLIF(app_name, ''''), "appName"::text, '''') WHERE "appName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'requiredTestersCount') THEN
    EXECUTE 'UPDATE public.cards SET required_testers_count = COALESCE("requiredTestersCount"::integer, required_testers_count, 12) WHERE "requiredTestersCount" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'joinedTestersCount') THEN
    EXECUTE 'UPDATE public.cards SET joined_testers_count = GREATEST(COALESCE(joined_testers_count, 0), COALESCE("joinedTestersCount"::integer, 0)) WHERE "joinedTestersCount" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'testingDaysCount') THEN
    EXECUTE 'UPDATE public.cards SET testing_days_count = GREATEST(COALESCE(testing_days_count, 0), COALESCE("testingDaysCount"::integer, 0)) WHERE "testingDaysCount" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'testingStartDate') THEN
    EXECUTE 'UPDATE public.cards SET testing_start_date = COALESCE(testing_start_date, NULLIF("testingStartDate"::text, '''')::timestamptz) WHERE "testingStartDate" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'day14Notified') THEN
    EXECUTE 'UPDATE public.cards SET day14_notified = COALESCE(day14_notified, false) OR COALESCE("day14Notified"::boolean, false) WHERE "day14Notified" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'groupUrl') THEN
    EXECUTE 'UPDATE public.cards SET group_url = COALESCE(NULLIF(group_url, ''''), "groupUrl"::text, '''') WHERE "groupUrl" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'webOptInUrl') THEN
    EXECUTE 'UPDATE public.cards SET opt_in_url = COALESCE(NULLIF(opt_in_url, ''''), "webOptInUrl"::text, '''') WHERE "webOptInUrl" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'downloadUrl') THEN
    EXECUTE 'UPDATE public.cards SET play_store_url = COALESCE(NULLIF(play_store_url, ''''), "downloadUrl"::text, '''') WHERE "downloadUrl" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'isPaused') THEN
    EXECUTE 'UPDATE public.cards SET is_paused = COALESCE(is_paused, false) OR COALESCE("isPaused"::boolean, false) WHERE "isPaused" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = 'createdAt') THEN
    EXECUTE 'UPDATE public.cards SET created_at = COALESCE(NULLIF("createdAt"::text, '''')::timestamptz, created_at, now()) WHERE "createdAt" IS NOT NULL';
  END IF;

  FOREACH col_name IN ARRAY ARRAY[
    'localCode', 'localUrl', 'shareableUrl', 'ownerId', 'ownerName', 'ownerAvatar',
    'appIcon', 'appName', 'requiredTestersCount', 'joinedTestersCount', 'testingDaysCount',
    'testingStartDate', 'day14Notified', 'groupUrl', 'webOptInUrl', 'downloadUrl',
    'isPaused', 'createdAt'
  ] LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'cards' AND column_name = col_name AND is_nullable = 'NO') THEN
      EXECUTE format('ALTER TABLE public.cards ALTER COLUMN %I DROP NOT NULL', col_name);
    END IF;
  END LOOP;
END $$;

CREATE INDEX IF NOT EXISTS idx_cards_owner_id ON public.cards (owner_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_cards_local_code_unique
  ON public.cards (UPPER(local_code))
  WHERE local_code IS NOT NULL AND TRIM(local_code) <> '';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'chk_cards_required_testers_range'
  ) THEN
    ALTER TABLE public.cards
      ADD CONSTRAINT chk_cards_required_testers_range
      CHECK (required_testers_count BETWEEN 12 AND 20) NOT VALID;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'chk_cards_joined_non_negative'
  ) THEN
    ALTER TABLE public.cards
      ADD CONSTRAINT chk_cards_joined_non_negative
      CHECK (joined_testers_count >= 0) NOT VALID;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'fk_cards_owner'
  ) THEN
    ALTER TABLE public.cards
      ADD CONSTRAINT fk_cards_owner
      FOREIGN KEY (owner_id) REFERENCES public.users(id) ON DELETE CASCADE NOT VALID;
  END IF;
END $$;

-- 4. Exchange Requests Table + Non-Destructive Legacy Backfill
CREATE TABLE IF NOT EXISTS public.exchange_requests (
  id text PRIMARY KEY,
  card_id text NOT NULL,
  card_app_name text NOT NULL DEFAULT '',
  card_app_icon text NOT NULL DEFAULT '',
  owner_id text NOT NULL,
  tester_id text NOT NULL,
  tester_name text NOT NULL DEFAULT '',
  tester_avatar text NOT NULL DEFAULT '',
  tester_card_id text,
  tester_local_link text,
  tester_card_app_name text,
  tester_card_app_icon text,
  initial_proof_photo_url text,
  tester_steps jsonb,
  tester_tasks_completed boolean NOT NULL DEFAULT false,
  owner_steps jsonb,
  owner_tasks_completed boolean NOT NULL DEFAULT false,
  is_completed_tasks boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'pending',
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS card_id text NOT NULL DEFAULT '';
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS card_app_name text NOT NULL DEFAULT '';
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS card_app_icon text NOT NULL DEFAULT '';
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS owner_id text NOT NULL DEFAULT '';
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS tester_id text NOT NULL DEFAULT '';
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS tester_name text NOT NULL DEFAULT '';
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS tester_avatar text NOT NULL DEFAULT '';
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS tester_card_id text;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS tester_local_link text;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS tester_card_app_name text;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS tester_card_app_icon text;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS initial_proof_photo_url text;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS tester_steps jsonb;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS tester_tasks_completed boolean NOT NULL DEFAULT false;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS owner_steps jsonb;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS owner_tasks_completed boolean NOT NULL DEFAULT false;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS is_completed_tasks boolean NOT NULL DEFAULT false;
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'pending';
ALTER TABLE public.exchange_requests ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

DO $$
DECLARE
  col_name text;
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'cardId') THEN
    EXECUTE 'UPDATE public.exchange_requests SET card_id = COALESCE(NULLIF(card_id, ''''), "cardId"::text, '''') WHERE "cardId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'cardAppName') THEN
    EXECUTE 'UPDATE public.exchange_requests SET card_app_name = COALESCE(NULLIF(card_app_name, ''''), "cardAppName"::text, '''') WHERE "cardAppName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'cardAppIcon') THEN
    EXECUTE 'UPDATE public.exchange_requests SET card_app_icon = COALESCE(NULLIF(card_app_icon, ''''), "cardAppIcon"::text, '''') WHERE "cardAppIcon" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'ownerId') THEN
    EXECUTE 'UPDATE public.exchange_requests SET owner_id = COALESCE(NULLIF(owner_id, ''''), "ownerId"::text, '''') WHERE "ownerId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'testerId') THEN
    EXECUTE 'UPDATE public.exchange_requests SET tester_id = COALESCE(NULLIF(tester_id, ''''), "testerId"::text, '''') WHERE "testerId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'testerName') THEN
    EXECUTE 'UPDATE public.exchange_requests SET tester_name = COALESCE(NULLIF(tester_name, ''''), "testerName"::text, '''') WHERE "testerName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'testerAvatar') THEN
    EXECUTE 'UPDATE public.exchange_requests SET tester_avatar = COALESCE(NULLIF(tester_avatar, ''''), "testerAvatar"::text, '''') WHERE "testerAvatar" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'testerCardId') THEN
    EXECUTE 'UPDATE public.exchange_requests SET tester_card_id = COALESCE(NULLIF(tester_card_id, ''''), "testerCardId"::text) WHERE "testerCardId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'testerLocalLink') THEN
    EXECUTE 'UPDATE public.exchange_requests SET tester_local_link = COALESCE(NULLIF(tester_local_link, ''''), "testerLocalLink"::text) WHERE "testerLocalLink" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'testerCardAppName') THEN
    EXECUTE 'UPDATE public.exchange_requests SET tester_card_app_name = COALESCE(NULLIF(tester_card_app_name, ''''), "testerCardAppName"::text) WHERE "testerCardAppName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'testerCardAppIcon') THEN
    EXECUTE 'UPDATE public.exchange_requests SET tester_card_app_icon = COALESCE(NULLIF(tester_card_app_icon, ''''), "testerCardAppIcon"::text) WHERE "testerCardAppIcon" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'initialProofPhotoUrl') THEN
    EXECUTE 'UPDATE public.exchange_requests SET initial_proof_photo_url = COALESCE(NULLIF(initial_proof_photo_url, ''''), "initialProofPhotoUrl"::text) WHERE "initialProofPhotoUrl" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = 'createdAt') THEN
    EXECUTE 'UPDATE public.exchange_requests SET created_at = COALESCE(NULLIF("createdAt"::text, '''')::timestamptz, created_at, now()) WHERE "createdAt" IS NOT NULL';
  END IF;

  FOREACH col_name IN ARRAY ARRAY[
    'cardId', 'cardAppName', 'cardAppIcon', 'ownerId', 'testerId', 'testerName',
    'testerAvatar', 'testerCardId', 'testerLocalLink', 'testerCardAppName',
    'testerCardAppIcon', 'initialProofPhotoUrl', 'createdAt'
  ] LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'exchange_requests' AND column_name = col_name AND is_nullable = 'NO') THEN
      EXECUTE format('ALTER TABLE public.exchange_requests ALTER COLUMN %I DROP NOT NULL', col_name);
    END IF;
  END LOOP;
END $$;

CREATE INDEX IF NOT EXISTS idx_exchange_requests_owner_id ON public.exchange_requests (owner_id);
CREATE INDEX IF NOT EXISTS idx_exchange_requests_tester_id ON public.exchange_requests (tester_id);
CREATE INDEX IF NOT EXISTS idx_exchange_requests_card_id ON public.exchange_requests (card_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_exchange_requests_active_unique
  ON public.exchange_requests (card_id, tester_id)
  WHERE status IN ('pending', 'accepted') AND card_id <> '' AND tester_id <> '';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'chk_exchange_requests_status'
  ) THEN
    ALTER TABLE public.exchange_requests
      ADD CONSTRAINT chk_exchange_requests_status
      CHECK (status IN ('pending', 'accepted', 'rejected')) NOT VALID;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'chk_exchange_requests_distinct_users'
  ) THEN
    ALTER TABLE public.exchange_requests
      ADD CONSTRAINT chk_exchange_requests_distinct_users
      CHECK (owner_id <> tester_id) NOT VALID;
  END IF;
END $$;

-- 5. Shared Sessions Table + Non-Destructive Legacy Backfill
CREATE TABLE IF NOT EXISTS public.shared_sessions (
  id text PRIMARY KEY,
  exchange_request_id text,
  card_id text,
  card_id_a text NOT NULL,
  dev_a_id text NOT NULL,
  dev_a_name text NOT NULL DEFAULT '',
  dev_a_avatar text NOT NULL DEFAULT '',
  dev_a_app_name text NOT NULL DEFAULT '',
  dev_a_app_icon text NOT NULL DEFAULT '',
  card_id_b text NOT NULL DEFAULT '',
  dev_b_id text NOT NULL,
  dev_b_name text NOT NULL DEFAULT '',
  dev_b_avatar text NOT NULL DEFAULT '',
  dev_b_app_name text NOT NULL DEFAULT '',
  dev_b_app_icon text NOT NULL DEFAULT '',
  tester_id text,
  dev_a_steps jsonb,
  dev_a_tasks_completed boolean NOT NULL DEFAULT false,
  dev_b_steps jsonb,
  dev_b_tasks_completed boolean NOT NULL DEFAULT false,
  is_completed_tasks boolean NOT NULL DEFAULT false,
  start_date timestamptz NOT NULL DEFAULT now(),
  day_counter integer NOT NULL DEFAULT 1,
  rating_by_a integer,
  rating_by_b integer,
  evaluated_by_a boolean NOT NULL DEFAULT false,
  evaluated_by_b boolean NOT NULL DEFAULT false,
  evaluation_a jsonb,
  evaluation_b jsonb,
  status text NOT NULL DEFAULT 'active',
  exited_by text,
  notes jsonb NOT NULL DEFAULT '[]'::jsonb,
  session_data jsonb,
  last_updated timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS exchange_request_id text;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS card_id text;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS card_id_a text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_a_id text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_a_name text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_a_avatar text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_a_app_name text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_a_app_icon text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS card_id_b text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_b_id text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_b_name text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_b_avatar text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_b_app_name text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_b_app_icon text NOT NULL DEFAULT '';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS tester_id text;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_a_steps jsonb;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_a_tasks_completed boolean NOT NULL DEFAULT false;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_b_steps jsonb;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS dev_b_tasks_completed boolean NOT NULL DEFAULT false;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS is_completed_tasks boolean NOT NULL DEFAULT false;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS start_date timestamptz NOT NULL DEFAULT now();
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS day_counter integer NOT NULL DEFAULT 1;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS rating_by_a integer;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS rating_by_b integer;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS evaluated_by_a boolean NOT NULL DEFAULT false;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS evaluated_by_b boolean NOT NULL DEFAULT false;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS evaluation_a jsonb;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS evaluation_b jsonb;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'active';
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS exited_by text;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS notes jsonb NOT NULL DEFAULT '[]'::jsonb;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS session_data jsonb;
ALTER TABLE public.shared_sessions ADD COLUMN IF NOT EXISTS last_updated timestamptz NOT NULL DEFAULT now();

DO $$
DECLARE
  col_name text;
  notes_type text;
BEGIN
  SELECT data_type INTO notes_type
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'notes';

  IF notes_type = 'json' THEN
    ALTER TABLE public.shared_sessions ALTER COLUMN notes TYPE jsonb USING notes::jsonb;
  ELSIF notes_type = 'text' THEN
    ALTER TABLE public.shared_sessions ALTER COLUMN notes TYPE jsonb USING COALESCE(NULLIF(notes, '')::jsonb, '[]'::jsonb);
  END IF;

  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'exchangeRequestId') THEN
    EXECUTE 'UPDATE public.shared_sessions SET exchange_request_id = COALESCE(NULLIF(exchange_request_id, ''''), "exchangeRequestId"::text) WHERE "exchangeRequestId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'cardIdA') THEN
    EXECUTE 'UPDATE public.shared_sessions SET card_id_a = COALESCE(NULLIF(card_id_a, ''''), "cardIdA"::text, ''''), card_id = COALESCE(NULLIF(card_id, ''''), "cardIdA"::text) WHERE "cardIdA" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devAId') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_a_id = COALESCE(NULLIF(dev_a_id, ''''), "devAId"::text, '''') WHERE "devAId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devAName') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_a_name = COALESCE(NULLIF(dev_a_name, ''''), "devAName"::text, '''') WHERE "devAName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devAAvatar') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_a_avatar = COALESCE(NULLIF(dev_a_avatar, ''''), "devAAvatar"::text, '''') WHERE "devAAvatar" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devAAppName') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_a_app_name = COALESCE(NULLIF(dev_a_app_name, ''''), "devAAppName"::text, '''') WHERE "devAAppName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devAAppIcon') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_a_app_icon = COALESCE(NULLIF(dev_a_app_icon, ''''), "devAAppIcon"::text, '''') WHERE "devAAppIcon" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'cardIdB') THEN
    EXECUTE 'UPDATE public.shared_sessions SET card_id_b = COALESCE(NULLIF(card_id_b, ''''), "cardIdB"::text, '''') WHERE "cardIdB" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devBId') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_b_id = COALESCE(NULLIF(dev_b_id, ''''), "devBId"::text, ''''), tester_id = COALESCE(NULLIF(tester_id, ''''), "devBId"::text) WHERE "devBId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devBName') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_b_name = COALESCE(NULLIF(dev_b_name, ''''), "devBName"::text, '''') WHERE "devBName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devBAvatar') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_b_avatar = COALESCE(NULLIF(dev_b_avatar, ''''), "devBAvatar"::text, '''') WHERE "devBAvatar" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devBAppName') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_b_app_name = COALESCE(NULLIF(dev_b_app_name, ''''), "devBAppName"::text, '''') WHERE "devBAppName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'devBAppIcon') THEN
    EXECUTE 'UPDATE public.shared_sessions SET dev_b_app_icon = COALESCE(NULLIF(dev_b_app_icon, ''''), "devBAppIcon"::text, '''') WHERE "devBAppIcon" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'startDate') THEN
    EXECUTE 'UPDATE public.shared_sessions SET start_date = COALESCE(NULLIF("startDate"::text, '''')::timestamptz, start_date, now()) WHERE "startDate" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'dayCounter') THEN
    EXECUTE 'UPDATE public.shared_sessions SET day_counter = GREATEST(COALESCE(day_counter, 1), COALESCE("dayCounter"::integer, 1)) WHERE "dayCounter" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'ratingByA') THEN
    EXECUTE 'UPDATE public.shared_sessions SET rating_by_a = COALESCE(rating_by_a, "ratingByA"::integer) WHERE "ratingByA" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'ratingByB') THEN
    EXECUTE 'UPDATE public.shared_sessions SET rating_by_b = COALESCE(rating_by_b, "ratingByB"::integer) WHERE "ratingByB" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'evaluatedByA') THEN
    EXECUTE 'UPDATE public.shared_sessions SET evaluated_by_a = COALESCE(evaluated_by_a, false) OR COALESCE("evaluatedByA"::boolean, false) WHERE "evaluatedByA" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'evaluatedByB') THEN
    EXECUTE 'UPDATE public.shared_sessions SET evaluated_by_b = COALESCE(evaluated_by_b, false) OR COALESCE("evaluatedByB"::boolean, false) WHERE "evaluatedByB" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'evaluationA') THEN
    EXECUTE 'UPDATE public.shared_sessions SET evaluation_a = COALESCE(evaluation_a, "evaluationA"::jsonb) WHERE "evaluationA" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'evaluationB') THEN
    EXECUTE 'UPDATE public.shared_sessions SET evaluation_b = COALESCE(evaluation_b, "evaluationB"::jsonb) WHERE "evaluationB" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'exitedBy') THEN
    EXECUTE 'UPDATE public.shared_sessions SET exited_by = COALESCE(NULLIF(exited_by, ''''), "exitedBy"::text) WHERE "exitedBy" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = 'lastUpdated') THEN
    EXECUTE 'UPDATE public.shared_sessions SET last_updated = COALESCE(NULLIF("lastUpdated"::text, '''')::timestamptz, last_updated, now()) WHERE "lastUpdated" IS NOT NULL';
  END IF;

  FOREACH col_name IN ARRAY ARRAY[
    'exchangeRequestId', 'cardIdA', 'devAId', 'devAName', 'devAAvatar', 'devAAppName', 'devAAppIcon',
    'cardIdB', 'devBId', 'devBName', 'devBAvatar', 'devBAppName', 'devBAppIcon', 'startDate',
    'dayCounter', 'ratingByA', 'ratingByB', 'evaluatedByA', 'evaluatedByB', 'evaluationA',
    'evaluationB', 'exitedBy', 'lastUpdated'
  ] LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'shared_sessions' AND column_name = col_name AND is_nullable = 'NO') THEN
      EXECUTE format('ALTER TABLE public.shared_sessions ALTER COLUMN %I DROP NOT NULL', col_name);
    END IF;
  END LOOP;
END $$;

CREATE INDEX IF NOT EXISTS idx_shared_sessions_devs ON public.shared_sessions (dev_a_id, dev_b_id);
CREATE INDEX IF NOT EXISTS idx_shared_sessions_cards ON public.shared_sessions (card_id_a, card_id_b);
CREATE UNIQUE INDEX IF NOT EXISTS idx_shared_sessions_request_unique
  ON public.shared_sessions (exchange_request_id)
  WHERE exchange_request_id IS NOT NULL AND TRIM(exchange_request_id) <> '' AND status <> 'exited';

-- 6. Daily Proofs Table + Non-Destructive Legacy Backfill
CREATE TABLE IF NOT EXISTS public.daily_proofs (
  id text PRIMARY KEY,
  card_id text NOT NULL,
  session_id text,
  tester_id text NOT NULL,
  tester_name text NOT NULL DEFAULT 'مختبر',
  tester_avatar text NOT NULL DEFAULT '',
  photo_url text NOT NULL,
  date_key text NOT NULL,
  notes text,
  status text NOT NULL DEFAULT 'submitted',
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS card_id text NOT NULL DEFAULT '';
ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS session_id text;
ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS tester_id text NOT NULL DEFAULT '';
ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS tester_name text NOT NULL DEFAULT 'مختبر';
ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS tester_avatar text NOT NULL DEFAULT '';
ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS photo_url text NOT NULL DEFAULT '';
ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS date_key text NOT NULL DEFAULT '';
ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS notes text;
ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'submitted';
ALTER TABLE public.daily_proofs ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

DO $$
DECLARE
  col_name text;
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'daily_proofs' AND column_name = 'cardId') THEN
    EXECUTE 'UPDATE public.daily_proofs SET card_id = COALESCE(NULLIF(card_id, ''''), "cardId"::text, '''') WHERE "cardId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'daily_proofs' AND column_name = 'sessionId') THEN
    EXECUTE 'UPDATE public.daily_proofs SET session_id = COALESCE(NULLIF(session_id, ''''), "sessionId"::text) WHERE "sessionId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'daily_proofs' AND column_name = 'testerId') THEN
    EXECUTE 'UPDATE public.daily_proofs SET tester_id = COALESCE(NULLIF(tester_id, ''''), "testerId"::text, '''') WHERE "testerId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'daily_proofs' AND column_name = 'testerName') THEN
    EXECUTE 'UPDATE public.daily_proofs SET tester_name = COALESCE(NULLIF(tester_name, ''''), "testerName"::text, ''مختبر'') WHERE "testerName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'daily_proofs' AND column_name = 'testerAvatar') THEN
    EXECUTE 'UPDATE public.daily_proofs SET tester_avatar = COALESCE(NULLIF(tester_avatar, ''''), "testerAvatar"::text, '''') WHERE "testerAvatar" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'daily_proofs' AND column_name = 'photoUrl') THEN
    EXECUTE 'UPDATE public.daily_proofs SET photo_url = COALESCE(NULLIF(photo_url, ''''), "photoUrl"::text, '''') WHERE "photoUrl" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'daily_proofs' AND column_name = 'dateKey') THEN
    EXECUTE 'UPDATE public.daily_proofs SET date_key = COALESCE(NULLIF(date_key, ''''), "dateKey"::text, '''') WHERE "dateKey" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'daily_proofs' AND column_name = 'createdAt') THEN
    EXECUTE 'UPDATE public.daily_proofs SET created_at = COALESCE(NULLIF("createdAt"::text, '''')::timestamptz, created_at, now()) WHERE "createdAt" IS NOT NULL';
  END IF;

  FOREACH col_name IN ARRAY ARRAY[
    'cardId', 'sessionId', 'testerId', 'testerName', 'testerAvatar', 'photoUrl', 'dateKey', 'createdAt'
  ] LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'daily_proofs' AND column_name = col_name AND is_nullable = 'NO') THEN
      EXECUTE format('ALTER TABLE public.daily_proofs ALTER COLUMN %I DROP NOT NULL', col_name);
    END IF;
  END LOOP;
END $$;

CREATE INDEX IF NOT EXISTS idx_daily_proofs_card_id ON public.daily_proofs (card_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_daily_proofs_unique_per_day
  ON public.daily_proofs (card_id, tester_id, date_key)
  WHERE card_id <> '' AND tester_id <> '' AND date_key <> '';

-- 7. Reviews Table + Non-Destructive Legacy Backfill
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

ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS reviewed_user_id text NOT NULL DEFAULT '';
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS card_id text;
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS target_card_id text;
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS reviewer_id text NOT NULL DEFAULT '';
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS reviewer_name text NOT NULL DEFAULT 'مطور';
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS reviewer_avatar text NOT NULL DEFAULT '';
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS type text NOT NULL DEFAULT 'positive';
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS rating integer NOT NULL DEFAULT 5;
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS reason text NOT NULL DEFAULT 'تقييم عام';
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS comment text;
ALTER TABLE public.reviews ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

DO $$
DECLARE
  col_name text;
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'reviews' AND column_name = 'targetUserId') THEN
    EXECUTE 'UPDATE public.reviews SET reviewed_user_id = COALESCE(NULLIF(reviewed_user_id, ''''), "targetUserId"::text, '''') WHERE "targetUserId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'reviews' AND column_name = 'targetCardId') THEN
    EXECUTE 'UPDATE public.reviews SET target_card_id = COALESCE(NULLIF(target_card_id, ''''), "targetCardId"::text), card_id = COALESCE(NULLIF(card_id, ''''), "targetCardId"::text) WHERE "targetCardId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'reviews' AND column_name = 'reviewerId') THEN
    EXECUTE 'UPDATE public.reviews SET reviewer_id = COALESCE(NULLIF(reviewer_id, ''''), "reviewerId"::text, '''') WHERE "reviewerId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'reviews' AND column_name = 'reviewerName') THEN
    EXECUTE 'UPDATE public.reviews SET reviewer_name = COALESCE(NULLIF(reviewer_name, ''''), "reviewerName"::text, ''مطور'') WHERE "reviewerName" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'reviews' AND column_name = 'reviewerAvatar') THEN
    EXECUTE 'UPDATE public.reviews SET reviewer_avatar = COALESCE(NULLIF(reviewer_avatar, ''''), "reviewerAvatar"::text, '''') WHERE "reviewerAvatar" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'reviews' AND column_name = 'createdAt') THEN
    EXECUTE 'UPDATE public.reviews SET created_at = COALESCE(NULLIF("createdAt"::text, '''')::timestamptz, created_at, now()) WHERE "createdAt" IS NOT NULL';
  END IF;

  UPDATE public.reviews
  SET rating = CASE WHEN type = 'negative' THEN 1 ELSE 5 END
  WHERE rating IS NULL;

  FOREACH col_name IN ARRAY ARRAY[
    'targetUserId', 'targetCardId', 'reviewerId', 'reviewerName', 'reviewerAvatar', 'createdAt'
  ] LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'reviews' AND column_name = col_name AND is_nullable = 'NO') THEN
      EXECUTE format('ALTER TABLE public.reviews ALTER COLUMN %I DROP NOT NULL', col_name);
    END IF;
  END LOOP;
END $$;

CREATE INDEX IF NOT EXISTS idx_reviews_reviewed_user_id ON public.reviews (reviewed_user_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_reviews_unique_per_target
  ON public.reviews (reviewer_id, reviewed_user_id, COALESCE(card_id, target_card_id, ''))
  WHERE reviewer_id <> '' AND reviewed_user_id <> '';

-- 8. Notifications Table + Non-Destructive Legacy Backfill
CREATE TABLE IF NOT EXISTS public.notifications (
  id text PRIMARY KEY,
  user_id text NOT NULL,
  title text NOT NULL,
  body text NOT NULL DEFAULT '',
  type text NOT NULL DEFAULT 'info',
  is_read boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS user_id text NOT NULL DEFAULT '';
ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS title text NOT NULL DEFAULT '';
ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS body text NOT NULL DEFAULT '';
ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS type text NOT NULL DEFAULT 'info';
ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS is_read boolean NOT NULL DEFAULT false;
ALTER TABLE public.notifications ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

DO $$
DECLARE
  col_name text;
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'notifications' AND column_name = 'recipientId') THEN
    EXECUTE 'UPDATE public.notifications SET user_id = COALESCE(NULLIF(user_id, ''''), "recipientId"::text, '''') WHERE "recipientId" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'notifications' AND column_name = 'message') THEN
    EXECUTE 'UPDATE public.notifications SET body = COALESCE(NULLIF(body, ''''), message::text, '''') WHERE message IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'notifications' AND column_name = 'isRead') THEN
    EXECUTE 'UPDATE public.notifications SET is_read = COALESCE(is_read, false) OR COALESCE("isRead"::boolean, false) WHERE "isRead" IS NOT NULL';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'notifications' AND column_name = 'createdAt') THEN
    EXECUTE 'UPDATE public.notifications SET created_at = COALESCE(NULLIF("createdAt"::text, '''')::timestamptz, created_at, now()) WHERE "createdAt" IS NOT NULL';
  END IF;

  FOREACH col_name IN ARRAY ARRAY['recipientId', 'message', 'isRead', 'createdAt', 'playSound'] LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'notifications' AND column_name = col_name AND is_nullable = 'NO') THEN
      EXECUTE format('ALTER TABLE public.notifications ALTER COLUMN %I DROP NOT NULL', col_name);
    END IF;
  END LOOP;
END $$;

CREATE INDEX IF NOT EXISTS idx_notifications_user_id ON public.notifications (user_id, created_at DESC);

-- 9. Atomic RPC Functions (Exact names & parameter signatures used in supabaseDataService.ts)
CREATE OR REPLACE FUNCTION public.accept_exchange_atomic(p_request_id text)
RETURNS SETOF public.exchange_requests
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_req public.exchange_requests%ROWTYPE;
  v_caller text := public.firebase_uid();
  v_new_count integer;
BEGIN
  IF v_caller IS NULL AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Unauthorized: authentication required';
  END IF;

  SELECT * INTO v_req
  FROM public.exchange_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Exchange request % not found', p_request_id;
  END IF;

  IF v_caller IS DISTINCT FROM v_req.owner_id AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: only card owner can accept this request';
  END IF;

  IF v_req.status = 'rejected' THEN
    RAISE EXCEPTION 'Cannot accept a rejected exchange request';
  END IF;

  IF v_req.status = 'pending' THEN
    UPDATE public.exchange_requests
    SET status = 'accepted'
    WHERE id = p_request_id
    RETURNING * INTO v_req;

    UPDATE public.cards
    SET joined_testers_count = COALESCE(joined_testers_count, 0) + 1,
        testing_start_date = CASE
          WHEN COALESCE(joined_testers_count, 0) + 1 >= 12 AND testing_start_date IS NULL
            THEN now()
          ELSE testing_start_date
        END,
        testing_days_count = CASE
          WHEN COALESCE(joined_testers_count, 0) + 1 >= 12 AND COALESCE(testing_days_count, 0) = 0
            THEN 1
          ELSE testing_days_count
        END
    WHERE id = v_req.card_id
    RETURNING joined_testers_count INTO v_new_count;
  END IF;

  RETURN NEXT v_req;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_shared_session_atomic(
  p_request_id text,
  p_session jsonb
)
RETURNS SETOF public.shared_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_req public.exchange_requests%ROWTYPE;
  v_existing public.shared_sessions%ROWTYPE;
  v_created public.shared_sessions%ROWTYPE;
  v_caller text := public.firebase_uid();
  v_card_b text := COALESCE(NULLIF(p_session->>'cardIdB', ''), '');
  v_dev_a text := COALESCE(p_session->>'devAId', '');
  v_dev_b text := COALESCE(p_session->>'devBId', '');
BEGIN
  IF v_caller IS NULL AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Unauthorized: authentication required';
  END IF;

  SELECT * INTO v_req
  FROM public.exchange_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Exchange request % not found', p_request_id;
  END IF;

  IF v_caller IS DISTINCT FROM v_req.owner_id
     AND v_caller IS DISTINCT FROM v_req.tester_id
     AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: caller is not a participant in this exchange';
  END IF;

  IF v_req.status <> 'accepted' THEN
    RAISE EXCEPTION 'Exchange request % must be accepted before creating a shared session', p_request_id;
  END IF;

  SELECT * INTO v_existing
  FROM public.shared_sessions s
  WHERE s.status <> 'exited'
    AND (
      s.exchange_request_id = p_request_id
      OR (
        (s.card_id_a = v_req.card_id OR s.card_id_b = v_req.card_id OR (v_card_b <> '' AND (s.card_id_a = v_card_b OR s.card_id_b = v_card_b)))
        AND (
          (s.dev_a_id = v_req.owner_id AND s.dev_b_id = v_req.tester_id)
          OR (s.dev_a_id = v_req.tester_id AND s.dev_b_id = v_req.owner_id)
        )
      )
    )
  LIMIT 1;

  IF FOUND THEN
    RETURN NEXT v_existing;
    RETURN;
  END IF;

  INSERT INTO public.shared_sessions (
    id,
    exchange_request_id,
    card_id,
    card_id_a,
    dev_a_id,
    dev_a_name,
    dev_a_avatar,
    dev_a_app_name,
    dev_a_app_icon,
    card_id_b,
    dev_b_id,
    dev_b_name,
    dev_b_avatar,
    dev_b_app_name,
    dev_b_app_icon,
    tester_id,
    dev_a_steps,
    dev_a_tasks_completed,
    dev_b_steps,
    dev_b_tasks_completed,
    is_completed_tasks,
    start_date,
    day_counter,
    status,
    notes,
    session_data,
    last_updated
  )
  VALUES (
    p_session->>'id',
    p_request_id,
    COALESCE(p_session->>'cardIdA', v_req.card_id),
    COALESCE(p_session->>'cardIdA', v_req.card_id),
    v_dev_a,
    COALESCE(p_session->>'devAName', ''),
    COALESCE(p_session->>'devAAvatar', ''),
    COALESCE(p_session->>'devAAppName', ''),
    COALESCE(p_session->>'devAAppIcon', ''),
    v_card_b,
    v_dev_b,
    COALESCE(p_session->>'devBName', ''),
    COALESCE(p_session->>'devBAvatar', ''),
    COALESCE(p_session->>'devBAppName', ''),
    COALESCE(p_session->>'devBAppIcon', ''),
    v_dev_b,
    p_session->'devASteps',
    COALESCE((p_session->>'devATasksCompleted')::boolean, false),
    p_session->'devBSteps',
    COALESCE((p_session->>'devBTasksCompleted')::boolean, false),
    COALESCE((p_session->>'isCompletedTasks')::boolean, false),
    COALESCE((p_session->>'startDate')::timestamptz, now()),
    COALESCE((p_session->>'dayCounter')::integer, 1),
    COALESCE(p_session->>'status', 'active'),
    COALESCE(p_session->'notes', '[]'::jsonb),
    p_session,
    COALESCE((p_session->>'lastUpdated')::timestamptz, now())
  )
  RETURNING * INTO v_created;

  IF v_card_b <> '' THEN
    UPDATE public.cards
    SET joined_testers_count = COALESCE(joined_testers_count, 0) + 1,
        testing_start_date = CASE
          WHEN COALESCE(joined_testers_count, 0) + 1 >= 12 AND testing_start_date IS NULL
            THEN now()
          ELSE testing_start_date
        END,
        testing_days_count = CASE
          WHEN COALESCE(joined_testers_count, 0) + 1 >= 12 AND COALESCE(testing_days_count, 0) = 0
            THEN 1
          ELSE testing_days_count
        END
    WHERE id = v_card_b;
  END IF;

  RETURN NEXT v_created;
END;
$$;

CREATE OR REPLACE FUNCTION public.append_shared_note_atomic(
  p_session_id text,
  p_note jsonb
)
RETURNS SETOF public.shared_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_session public.shared_sessions%ROWTYPE;
  v_caller text := public.firebase_uid();
  v_notes jsonb;
  v_now timestamptz := now();
  v_updated_data jsonb;
BEGIN
  IF v_caller IS NULL AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Unauthorized: authentication required';
  END IF;

  SELECT * INTO v_session
  FROM public.shared_sessions
  WHERE id = p_session_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Shared session % not found', p_session_id;
  END IF;

  IF v_caller IS DISTINCT FROM v_session.dev_a_id
     AND v_caller IS DISTINCT FROM v_session.dev_b_id
     AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: caller is not a member of session %', p_session_id;
  END IF;

  v_notes := COALESCE(
    v_session.notes::jsonb,
    v_session.session_data->'notes',
    '[]'::jsonb
  ) || jsonb_build_array(p_note);

  v_updated_data := CASE
    WHEN v_session.session_data IS NOT NULL THEN
      jsonb_set(
        jsonb_set(v_session.session_data, '{notes}', v_notes, true),
        '{lastUpdated}',
        to_jsonb(v_now),
        true
      )
    ELSE NULL
  END;

  UPDATE public.shared_sessions
  SET notes = v_notes,
      session_data = COALESCE(v_updated_data, session_data),
      last_updated = v_now
  WHERE id = p_session_id
  RETURNING * INTO v_session;

  RETURN NEXT v_session;
END;
$$;

CREATE OR REPLACE FUNCTION public.exit_shared_session_atomic(p_session_id text)
RETURNS SETOF public.shared_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_session public.shared_sessions%ROWTYPE;
  v_caller text := public.firebase_uid();
BEGIN
  IF v_caller IS NULL AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Unauthorized: authentication required';
  END IF;

  SELECT * INTO v_session
  FROM public.shared_sessions
  WHERE id = p_session_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Shared session % not found', p_session_id;
  END IF;

  IF v_caller IS DISTINCT FROM v_session.dev_a_id
     AND v_caller IS DISTINCT FROM v_session.dev_b_id
     AND NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: caller is not a member of session %', p_session_id;
  END IF;

  IF v_session.status <> 'exited' THEN
    UPDATE public.shared_sessions
    SET status = 'exited',
        exited_by = v_caller,
        last_updated = now(),
        session_data = CASE
          WHEN session_data IS NOT NULL THEN
            jsonb_set(
              jsonb_set(session_data, '{status}', '"exited"'::jsonb, true),
              '{exitedBy}',
              to_jsonb(v_caller),
              true
            )
          ELSE NULL
        END
    WHERE id = p_session_id
    RETURNING * INTO v_session;

    IF v_session.card_id_a IS NOT NULL AND v_session.card_id_a <> '' THEN
      UPDATE public.cards
      SET joined_testers_count = GREATEST(0, COALESCE(joined_testers_count, 0) - 1)
      WHERE id = v_session.card_id_a;
    END IF;

    IF v_session.card_id_b IS NOT NULL AND v_session.card_id_b <> '' THEN
      UPDATE public.cards
      SET joined_testers_count = GREATEST(0, COALESCE(joined_testers_count, 0) - 1)
      WHERE id = v_session.card_id_b;
    END IF;

    IF v_session.exchange_request_id IS NOT NULL AND v_session.exchange_request_id <> '' THEN
      UPDATE public.exchange_requests
      SET status = 'rejected'
      WHERE id = v_session.exchange_request_id;
    END IF;
  END IF;

  RETURN NEXT v_session;
END;
$$;

REVOKE ALL ON FUNCTION public.accept_exchange_atomic(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_shared_session_atomic(text, jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.append_shared_note_atomic(text, jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.exit_shared_session_atomic(text) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.firebase_uid() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_app_admin() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_user_active_account() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.accept_exchange_atomic(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_shared_session_atomic(text, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.append_shared_note_atomic(text, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.exit_shared_session_atomic(text) TO authenticated;

-- 10. Enable Row Level Security (RLS) on All Tables
ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cards ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.exchange_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shared_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.daily_proofs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reviews ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

-- Drop legacy overly-permissive policies if present
DO $$
DECLARE
  pol record;
BEGIN
  FOR pol IN
    SELECT schemaname, tablename, policyname
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN ('users', 'cards', 'exchange_requests', 'shared_sessions', 'daily_proofs', 'reviews', 'notifications')
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON %I.%I', pol.policyname, pol.schemaname, pol.tablename);
  END LOOP;
END $$;

-- Users RLS
CREATE POLICY users_select_authenticated ON public.users
  FOR SELECT USING (public.firebase_uid() IS NOT NULL);

CREATE POLICY users_insert_self ON public.users
  FOR INSERT WITH CHECK (
    id = public.firebase_uid()
    AND (
      public.is_app_admin()
      OR (
        is_admin = COALESCE((SELECT u.is_admin FROM public.users u WHERE u.id = public.firebase_uid()), false)
        AND is_banned = COALESCE((SELECT u.is_banned FROM public.users u WHERE u.id = public.firebase_uid()), false)
        AND is_restricted = COALESCE((SELECT u.is_restricted FROM public.users u WHERE u.id = public.firebase_uid()), false)
      )
    )
  );

CREATE POLICY users_update_self_or_admin ON public.users
  FOR UPDATE USING (
    id = public.firebase_uid() OR public.is_app_admin()
  )
  WITH CHECK (
    public.is_app_admin()
    OR (
      id = public.firebase_uid()
      AND is_admin = (SELECT u.is_admin FROM public.users u WHERE u.id = public.firebase_uid())
      AND is_banned = (SELECT u.is_banned FROM public.users u WHERE u.id = public.firebase_uid())
      AND is_restricted = (SELECT u.is_restricted FROM public.users u WHERE u.id = public.firebase_uid())
    )
  );

CREATE POLICY users_delete_admin_only ON public.users
  FOR DELETE USING (public.is_app_admin());

-- Cards RLS
CREATE POLICY cards_select_public_or_owner ON public.cards
  FOR SELECT USING (
    COALESCE(is_suspended, false) = false
    OR owner_id = public.firebase_uid()
    OR public.is_app_admin()
  );

CREATE POLICY cards_insert_owner ON public.cards
  FOR INSERT WITH CHECK (
    owner_id = public.firebase_uid()
    AND public.is_user_active_account()
    AND joined_testers_count = 0
  );

CREATE POLICY cards_update_owner_or_admin ON public.cards
  FOR UPDATE USING (
    owner_id = public.firebase_uid() OR public.is_app_admin()
  )
  WITH CHECK (
    owner_id = public.firebase_uid() OR public.is_app_admin()
  );

CREATE POLICY cards_delete_owner_or_admin ON public.cards
  FOR DELETE USING (
    owner_id = public.firebase_uid() OR public.is_app_admin()
  );

-- Exchange Requests RLS
CREATE POLICY exchange_requests_select_participants ON public.exchange_requests
  FOR SELECT USING (
    owner_id = public.firebase_uid()
    OR tester_id = public.firebase_uid()
    OR public.is_app_admin()
  );

CREATE POLICY exchange_requests_insert_tester ON public.exchange_requests
  FOR INSERT WITH CHECK (
    tester_id = public.firebase_uid()
    AND owner_id <> tester_id
    AND status = 'pending'
    AND public.is_user_active_account()
  );

CREATE POLICY exchange_requests_update_participants ON public.exchange_requests
  FOR UPDATE USING (
    owner_id = public.firebase_uid()
    OR tester_id = public.firebase_uid()
    OR public.is_app_admin()
  );

CREATE POLICY exchange_requests_delete_participants ON public.exchange_requests
  FOR DELETE USING (
    owner_id = public.firebase_uid()
    OR tester_id = public.firebase_uid()
    OR public.is_app_admin()
  );

-- Shared Sessions RLS
CREATE POLICY shared_sessions_select_participants ON public.shared_sessions
  FOR SELECT USING (
    dev_a_id = public.firebase_uid()
    OR dev_b_id = public.firebase_uid()
    OR public.is_app_admin()
  );

CREATE POLICY shared_sessions_insert_participants ON public.shared_sessions
  FOR INSERT WITH CHECK (
    (dev_a_id = public.firebase_uid() OR dev_b_id = public.firebase_uid())
    AND dev_a_id <> dev_b_id
  );

CREATE POLICY shared_sessions_update_participants ON public.shared_sessions
  FOR UPDATE USING (
    dev_a_id = public.firebase_uid()
    OR dev_b_id = public.firebase_uid()
    OR public.is_app_admin()
  );

CREATE POLICY shared_sessions_delete_participants ON public.shared_sessions
  FOR DELETE USING (
    dev_a_id = public.firebase_uid()
    OR dev_b_id = public.firebase_uid()
    OR public.is_app_admin()
  );

-- Daily Proofs RLS
CREATE POLICY daily_proofs_select_authorized ON public.daily_proofs
  FOR SELECT USING (
    tester_id = public.firebase_uid()
    OR public.is_app_admin()
    OR EXISTS (
      SELECT 1 FROM public.cards c
      WHERE c.id = daily_proofs.card_id AND c.owner_id = public.firebase_uid()
    )
    OR EXISTS (
      SELECT 1 FROM public.shared_sessions s
      WHERE (s.card_id_a = daily_proofs.card_id OR s.card_id_b = daily_proofs.card_id)
        AND (s.dev_a_id = public.firebase_uid() OR s.dev_b_id = public.firebase_uid())
    )
  );

CREATE POLICY daily_proofs_insert_tester ON public.daily_proofs
  FOR INSERT WITH CHECK (
    tester_id = public.firebase_uid()
    AND status = 'submitted'
    AND public.is_user_active_account()
  );

CREATE POLICY daily_proofs_update_owner_only ON public.daily_proofs
  FOR UPDATE USING (
    public.is_app_admin()
    OR EXISTS (
      SELECT 1 FROM public.cards c
      WHERE c.id = daily_proofs.card_id AND c.owner_id = public.firebase_uid()
    )
  );

CREATE POLICY daily_proofs_delete_authorized ON public.daily_proofs
  FOR DELETE USING (
    tester_id = public.firebase_uid()
    OR public.is_app_admin()
    OR EXISTS (
      SELECT 1 FROM public.cards c
      WHERE c.id = daily_proofs.card_id AND c.owner_id = public.firebase_uid()
    )
  );

-- Reviews RLS
CREATE POLICY reviews_select_public ON public.reviews
  FOR SELECT USING (true);

CREATE POLICY reviews_insert_reviewer ON public.reviews
  FOR INSERT WITH CHECK (
    reviewer_id = public.firebase_uid()
    AND reviewed_user_id <> reviewer_id
    AND type IN ('positive', 'negative')
  );

CREATE POLICY reviews_delete_admin_or_card_owner ON public.reviews
  FOR DELETE USING (
    public.is_app_admin()
    OR EXISTS (
      SELECT 1 FROM public.cards c
      WHERE c.id = COALESCE(reviews.card_id, reviews.target_card_id)
        AND c.owner_id = public.firebase_uid()
    )
  );

-- Notifications RLS
CREATE POLICY notifications_select_recipient ON public.notifications
  FOR SELECT USING (
    user_id = public.firebase_uid() OR public.is_app_admin()
  );

CREATE POLICY notifications_insert_authenticated ON public.notifications
  FOR INSERT WITH CHECK (public.firebase_uid() IS NOT NULL);

CREATE POLICY notifications_update_recipient ON public.notifications
  FOR UPDATE USING (
    user_id = public.firebase_uid() OR public.is_app_admin()
  );

CREATE POLICY notifications_delete_recipient ON public.notifications
  FOR DELETE USING (
    user_id = public.firebase_uid() OR public.is_app_admin()
  );

-- 11. Storage Buckets & Per-User Folder Isolation Policies
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES
  ('public-assets', 'public-assets', true, 5242880, ARRAY['image/jpeg', 'image/png', 'image/webp']),
  ('proofs', 'proofs', true, 5242880, ARRAY['image/jpeg', 'image/png', 'image/webp']),
  ('chat-uploads', 'chat-uploads', true, 5242880, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO UPDATE SET
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "testhub_storage_public_read" ON storage.objects;
DROP POLICY IF EXISTS "testhub_storage_auth_upload" ON storage.objects;
DROP POLICY IF EXISTS "testhub_storage_owner_update" ON storage.objects;
DROP POLICY IF EXISTS "testhub_storage_owner_delete" ON storage.objects;

CREATE POLICY "testhub_storage_public_read" ON storage.objects
  FOR SELECT USING (bucket_id IN ('public-assets', 'proofs', 'chat-uploads'));

CREATE POLICY "testhub_storage_auth_upload" ON storage.objects
  FOR INSERT WITH CHECK (
    bucket_id IN ('public-assets', 'proofs', 'chat-uploads')
    AND public.firebase_uid() IS NOT NULL
    AND (storage.foldername(name))[1] = public.firebase_uid()
  );

CREATE POLICY "testhub_storage_owner_update" ON storage.objects
  FOR UPDATE USING (
    bucket_id IN ('public-assets', 'proofs', 'chat-uploads')
    AND (
      (storage.foldername(name))[1] = public.firebase_uid()
      OR public.is_app_admin()
    )
  );

CREATE POLICY "testhub_storage_owner_delete" ON storage.objects
  FOR DELETE USING (
    bucket_id IN ('public-assets', 'proofs', 'chat-uploads')
    AND (
      (storage.foldername(name))[1] = public.firebase_uid()
      OR public.is_app_admin()
    )
  );

-- 12. Ensure Realtime Publication Includes Core Tables
DO $$
DECLARE
  tbl text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    FOREACH tbl IN ARRAY ARRAY[
      'users', 'cards', 'exchange_requests', 'shared_sessions', 'daily_proofs', 'reviews', 'notifications'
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

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  public.users,
  public.cards,
  public.exchange_requests,
  public.shared_sessions,
  public.daily_proofs,
  public.reviews,
  public.notifications
TO anon, authenticated;

NOTIFY pgrst, 'reload schema';