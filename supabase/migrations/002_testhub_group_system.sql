-- ============================================================================
-- TestHub Group Testing System — Phase 1 Database Foundation Migration
-- Date: 2026-11-17
-- Safe, Idempotent, Atomic, Firebase-UID (TEXT) + RLS & Storage Hardened
--
-- Scope (Phase 1 ONLY):
--   - Tables: test_groups, app_fingerprints, group_members, group_apps,
--             group_app_tasks, group_daily_proofs
--   - Normalization & SHA-256 App Fingerprinting (survives Day-15 cleanup)
--   - Helper Functions & Server-Side Lifecycle Guards (Triggers)
--   - Atomic RPCs (Waiting creation, Concurrency-safe 15-member Join &
--     Auto-Activation, Safe Public Preview RPC, Strict Private Member RPC)
--   - Strict RLS & Private Storage Bucket ('group-proofs') Isolation
-- ============================================================================

-- ============================================================================
-- SECTION 0: Prerequisite Helpers & Safe Compatibility Functions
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

CREATE OR REPLACE FUNCTION public.set_row_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

-- ============================================================================
-- SECTION 1: Non-Destructive Compatibility Flag on Existing Cards Table
-- ============================================================================

ALTER TABLE public.cards
  ADD COLUMN IF NOT EXISTS is_group_only boolean NOT NULL DEFAULT false;

-- ============================================================================
-- SECTION 2: Core Phase 1 Tables (All Firebase UIDs are TEXT)
-- ============================================================================

-- 2.1 test_groups: 15-developer synchronized testing groups
CREATE TABLE IF NOT EXISTS public.test_groups (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  public_id text NOT NULL UNIQUE DEFAULT ('GRP-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10))),
  status text NOT NULL DEFAULT 'waiting',
  capacity integer NOT NULL DEFAULT 15,
  member_count integer NOT NULL DEFAULT 0,
  apps_count integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  activated_at timestamptz,
  started_at timestamptz,
  ends_at timestamptz,
  cleanup_at timestamptz,
  cleaned_at timestamptz,
  created_by text,
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT chk_test_groups_status
    CHECK (status IN ('waiting', 'active', 'completed', 'cleaning', 'cleaned')),
  CONSTRAINT chk_test_groups_capacity_fixed_15
    CHECK (capacity = 15),
  CONSTRAINT chk_test_groups_member_count_bounds
    CHECK (member_count >= 0 AND member_count <= 15),
  CONSTRAINT chk_test_groups_apps_count_bounds
    CHECK (apps_count >= 0 AND apps_count <= 15),
  CONSTRAINT chk_test_groups_active_requires_15_members
    CHECK (status <> 'active' OR (member_count = 15 AND apps_count = 15)),
  CONSTRAINT chk_test_groups_activation_timestamps
    CHECK (
      (status = 'waiting' AND activated_at IS NULL AND started_at IS NULL AND ends_at IS NULL AND cleanup_at IS NULL)
      OR (
        status IN ('active', 'completed', 'cleaning', 'cleaned')
        AND activated_at IS NOT NULL
        AND started_at IS NOT NULL
        AND started_at = activated_at
        AND ends_at = started_at + interval '14 days'
        AND cleanup_at = started_at + interval '15 days'
      )
    )
);

-- 2.2 app_fingerprints: Persistent SHA-256 anti-republishing ledger (survives Day-15 cleanup)
CREATE TABLE IF NOT EXISTS public.app_fingerprints (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  firebase_uid text NOT NULL,
  app_id text,
  package_name text,
  google_group_url_hash text NOT NULL,
  web_opt_in_url_hash text NOT NULL,
  play_store_url_hash text NOT NULL,
  app_fingerprint text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT chk_app_fingerprints_uid_non_empty
    CHECK (char_length(trim(firebase_uid)) > 0),
  CONSTRAINT chk_app_fingerprints_hashes_sha256
    CHECK (
      google_group_url_hash ~ '^[a-fA-F0-9]{64}$'
      AND web_opt_in_url_hash ~ '^[a-fA-F0-9]{64}$'
      AND play_store_url_hash ~ '^[a-fA-F0-9]{64}$'
      AND app_fingerprint ~ '^[a-fA-F0-9]{64}$'
    ),
  CONSTRAINT uq_app_fingerprints_fingerprint
    UNIQUE (app_fingerprint)
);

-- 2.3 group_members: Strict 15-member, 1-app-per-member relational join table
CREATE TABLE IF NOT EXISTS public.group_members (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  group_id uuid NOT NULL REFERENCES public.test_groups(id) ON DELETE CASCADE,
  firebase_uid text NOT NULL,
  app_id text NOT NULL REFERENCES public.cards(id) ON DELETE RESTRICT,
  fingerprint_id uuid NOT NULL REFERENCES public.app_fingerprints(id) ON DELETE RESTRICT,
  joined_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT chk_group_members_uid_non_empty
    CHECK (char_length(trim(firebase_uid)) > 0),
  CONSTRAINT chk_group_members_app_id_non_empty
    CHECK (char_length(trim(app_id)) > 0),
  CONSTRAINT uq_group_members_group_uid
    UNIQUE (group_id, firebase_uid),
  CONSTRAINT uq_group_members_group_app
    UNIQUE (group_id, app_id),
  CONSTRAINT uq_group_members_group_fingerprint
    UNIQUE (group_id, fingerprint_id)
);

-- 2.4 group_apps: Private member-only app details/links isolated until group activation
CREATE TABLE IF NOT EXISTS public.group_apps (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  group_id uuid NOT NULL REFERENCES public.test_groups(id) ON DELETE CASCADE,
  member_id uuid NOT NULL REFERENCES public.group_members(id) ON DELETE CASCADE,
  owner_uid text NOT NULL,
  app_id text NOT NULL,
  app_name text NOT NULL,
  app_icon_url text NOT NULL DEFAULT '',
  package_name text NOT NULL DEFAULT '',
  google_group_url text NOT NULL,
  web_opt_in_url text NOT NULL,
  play_store_url text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT uq_group_apps_member UNIQUE (member_id),
  CONSTRAINT uq_group_apps_group_app UNIQUE (group_id, app_id),
  CONSTRAINT uq_group_apps_group_owner UNIQUE (group_id, owner_uid),
  CONSTRAINT fk_group_apps_member_owner
    FOREIGN KEY (group_id, owner_uid) REFERENCES public.group_members(group_id, firebase_uid) ON DELETE CASCADE,
  CONSTRAINT fk_group_apps_member_app
    FOREIGN KEY (group_id, app_id) REFERENCES public.group_members(group_id, app_id) ON DELETE CASCADE
);

-- 2.5 group_app_tasks: 14 testing tasks per member (never own app)
CREATE TABLE IF NOT EXISTS public.group_app_tasks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  group_id uuid NOT NULL REFERENCES public.test_groups(id) ON DELETE CASCADE,
  app_owner_uid text NOT NULL,
  tester_uid text NOT NULL,
  app_id text NOT NULL,
  google_group_joined boolean NOT NULL DEFAULT false,
  web_opt_in_completed boolean NOT NULL DEFAULT false,
  app_download_verified boolean NOT NULL DEFAULT false,
  google_group_completed_at timestamptz,
  web_opt_in_completed_at timestamptz,
  download_verified_at timestamptz,
  status text NOT NULL DEFAULT 'pending',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT chk_group_app_tasks_no_self_test
    CHECK (tester_uid <> app_owner_uid),
  CONSTRAINT chk_group_app_tasks_status
    CHECK (status IN ('pending', 'in_progress', 'completed')),
  CONSTRAINT chk_group_app_tasks_completed_requires_all_steps
    CHECK (
      status <> 'completed'
      OR (google_group_joined = true AND web_opt_in_completed = true AND app_download_verified = true)
    ),
  CONSTRAINT uq_group_app_tasks_unique_assignment
    UNIQUE (group_id, tester_uid, app_id),
  CONSTRAINT fk_group_app_tasks_tester_member
    FOREIGN KEY (group_id, tester_uid) REFERENCES public.group_members(group_id, firebase_uid) ON DELETE CASCADE,
  CONSTRAINT fk_group_app_tasks_owner_member
    FOREIGN KEY (group_id, app_owner_uid) REFERENCES public.group_members(group_id, firebase_uid) ON DELETE CASCADE,
  CONSTRAINT fk_group_app_tasks_app_member
    FOREIGN KEY (group_id, app_id) REFERENCES public.group_members(group_id, app_id) ON DELETE CASCADE
);

-- 2.6 group_daily_proofs: Daily testing proof records backed by private Storage + SHA-256
CREATE TABLE IF NOT EXISTS public.group_daily_proofs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  group_id uuid NOT NULL REFERENCES public.test_groups(id) ON DELETE CASCADE,
  tester_uid text NOT NULL,
  app_owner_uid text NOT NULL,
  app_id text NOT NULL,
  proof_date date NOT NULL DEFAULT (now() AT TIME ZONE 'UTC')::date,
  storage_path text NOT NULL,
  public_url text,
  file_hash text NOT NULL,
  verification_status text NOT NULL DEFAULT 'pending',
  verified_at timestamptz,
  rejection_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT chk_group_daily_proofs_no_self_proof
    CHECK (tester_uid <> app_owner_uid),
  CONSTRAINT chk_group_daily_proofs_storage_path_real
    CHECK (
      char_length(trim(storage_path)) >= 10
      AND storage_path !~* '^data:'
      AND storage_path !~* '^https?://'
      AND storage_path !~ '\.\.'
    ),
  CONSTRAINT chk_group_daily_proofs_no_base64_public_url
    CHECK (COALESCE(public_url, '') !~* '^data:'),
  CONSTRAINT chk_group_daily_proofs_file_hash_sha256
    CHECK (file_hash ~ '^[a-fA-F0-9]{64}$'),
  CONSTRAINT chk_group_daily_proofs_status
    CHECK (verification_status IN ('pending', 'verified', 'rejected')),
  CONSTRAINT uq_group_daily_proofs_per_day
    UNIQUE (group_id, tester_uid, app_id, proof_date),
  CONSTRAINT fk_group_daily_proofs_tester_member
    FOREIGN KEY (group_id, tester_uid) REFERENCES public.group_members(group_id, firebase_uid) ON DELETE CASCADE,
  CONSTRAINT fk_group_daily_proofs_owner_member
    FOREIGN KEY (group_id, app_owner_uid) REFERENCES public.group_members(group_id, firebase_uid) ON DELETE CASCADE,
  CONSTRAINT fk_group_daily_proofs_app_member
    FOREIGN KEY (group_id, app_id) REFERENCES public.group_members(group_id, app_id) ON DELETE CASCADE
);

-- ============================================================================
-- SECTION 3: Performance & Uniqueness Indexes
-- ============================================================================

-- test_groups indexes
CREATE INDEX IF NOT EXISTS idx_test_groups_status ON public.test_groups (status);
CREATE INDEX IF NOT EXISTS idx_test_groups_created_at ON public.test_groups (created_at);
CREATE INDEX IF NOT EXISTS idx_test_groups_activated_at ON public.test_groups (activated_at);
CREATE INDEX IF NOT EXISTS idx_test_groups_started_at ON public.test_groups (started_at);
CREATE INDEX IF NOT EXISTS idx_test_groups_ends_at ON public.test_groups (ends_at);
CREATE INDEX IF NOT EXISTS idx_test_groups_cleanup_at ON public.test_groups (cleanup_at);
CREATE INDEX IF NOT EXISTS idx_test_groups_waiting_queue
  ON public.test_groups (created_at ASC, id ASC)
  WHERE status = 'waiting';

-- app_fingerprints indexes & uniqueness guarantees
CREATE INDEX IF NOT EXISTS idx_app_fingerprints_uid ON public.app_fingerprints (firebase_uid);
CREATE INDEX IF NOT EXISTS idx_app_fingerprints_package_name ON public.app_fingerprints (package_name);
CREATE INDEX IF NOT EXISTS idx_app_fingerprints_fingerprint ON public.app_fingerprints (app_fingerprint);
CREATE INDEX IF NOT EXISTS idx_app_fingerprints_group_hash ON public.app_fingerprints (google_group_url_hash);
CREATE UNIQUE INDEX IF NOT EXISTS idx_app_fingerprints_package_unique
  ON public.app_fingerprints (LOWER(trim(package_name)))
  WHERE package_name IS NOT NULL AND trim(package_name) <> '';
CREATE UNIQUE INDEX IF NOT EXISTS idx_app_fingerprints_play_hash_unique
  ON public.app_fingerprints (play_store_url_hash);
CREATE UNIQUE INDEX IF NOT EXISTS idx_app_fingerprints_optin_hash_unique
  ON public.app_fingerprints (web_opt_in_url_hash);

-- group_members indexes
CREATE INDEX IF NOT EXISTS idx_group_members_group_id ON public.group_members (group_id);
CREATE INDEX IF NOT EXISTS idx_group_members_firebase_uid ON public.group_members (firebase_uid);
CREATE INDEX IF NOT EXISTS idx_group_members_app_id ON public.group_members (app_id);
CREATE INDEX IF NOT EXISTS idx_group_members_fingerprint_id ON public.group_members (fingerprint_id);
CREATE INDEX IF NOT EXISTS idx_group_members_created_at ON public.group_members (created_at);

-- group_apps indexes
CREATE INDEX IF NOT EXISTS idx_group_apps_group_id ON public.group_apps (group_id);
CREATE INDEX IF NOT EXISTS idx_group_apps_owner_uid ON public.group_apps (owner_uid);
CREATE INDEX IF NOT EXISTS idx_group_apps_app_id ON public.group_apps (app_id);

-- group_app_tasks indexes
CREATE INDEX IF NOT EXISTS idx_group_app_tasks_group_id ON public.group_app_tasks (group_id);
CREATE INDEX IF NOT EXISTS idx_group_app_tasks_tester_uid ON public.group_app_tasks (tester_uid);
CREATE INDEX IF NOT EXISTS idx_group_app_tasks_app_owner_uid ON public.group_app_tasks (app_owner_uid);
CREATE INDEX IF NOT EXISTS idx_group_app_tasks_app_id ON public.group_app_tasks (app_id);
CREATE INDEX IF NOT EXISTS idx_group_app_tasks_status ON public.group_app_tasks (status);
CREATE INDEX IF NOT EXISTS idx_group_app_tasks_created_at ON public.group_app_tasks (created_at);

-- group_daily_proofs indexes
CREATE INDEX IF NOT EXISTS idx_group_daily_proofs_group_id ON public.group_daily_proofs (group_id);
CREATE INDEX IF NOT EXISTS idx_group_daily_proofs_tester_uid ON public.group_daily_proofs (tester_uid);
CREATE INDEX IF NOT EXISTS idx_group_daily_proofs_app_owner_uid ON public.group_daily_proofs (app_owner_uid);
CREATE INDEX IF NOT EXISTS idx_group_daily_proofs_app_id ON public.group_daily_proofs (app_id);
CREATE INDEX IF NOT EXISTS idx_group_daily_proofs_proof_date ON public.group_daily_proofs (proof_date);
CREATE INDEX IF NOT EXISTS idx_group_daily_proofs_status ON public.group_daily_proofs (verification_status);
CREATE INDEX IF NOT EXISTS idx_group_daily_proofs_created_at ON public.group_daily_proofs (created_at);

-- ============================================================================
-- SECTION 4: URL Canonicalization & SHA-256 Fingerprinting Functions
-- ============================================================================

CREATE OR REPLACE FUNCTION public.extract_android_package_name(
  p_play_store_url text,
  p_web_opt_in_url text DEFAULT NULL
)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_candidate text;
  v_match text[];
BEGIN
  FOREACH v_candidate IN ARRAY ARRAY[p_play_store_url, p_web_opt_in_url] LOOP
    IF v_candidate IS NULL OR trim(v_candidate) = '' THEN
      CONTINUE;
    END IF;

    v_match := regexp_match(v_candidate, '[?&]id=([a-zA-Z0-9._-]+)', 'i');
    IF v_match IS NOT NULL AND v_match[1] IS NOT NULL THEN
      RETURN lower(trim(v_match[1]));
    END IF;

    v_match := regexp_match(v_candidate, '/apps/testing/([a-zA-Z0-9._-]+)', 'i');
    IF v_match IS NOT NULL AND v_match[1] IS NOT NULL THEN
      RETURN lower(trim(v_match[1]));
    END IF;
  END LOOP;

  RETURN '';
END;
$$;

CREATE OR REPLACE FUNCTION public.normalize_app_url(
  p_url text,
  p_kind text DEFAULT 'generic'
)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_raw text := trim(COALESCE(p_url, ''));
  v_no_frag text;
  v_scheme_host text;
  v_host text;
  v_rest text;
  v_path text;
  v_query text;
  v_pkg text;
  v_group_slug text[];
  v_param text;
  v_kept_params text[] := ARRAY[]::text[];
BEGIN
  IF v_raw = '' THEN
    RETURN '';
  END IF;

  -- Remove fragment and internal whitespace/control characters
  v_no_frag := regexp_replace(v_raw, '#.*$', '');
  v_no_frag := regexp_replace(v_no_frag, '\s+', '', 'g');

  -- Ensure scheme exists and normalize http -> https
  IF v_no_frag ~* '^https?://' THEN
    v_no_frag := regexp_replace(v_no_frag, '^https?://', 'https://', 'i');
  ELSE
    v_no_frag := 'https://' || v_no_frag;
  END IF;

  -- Split host and remainder
  v_scheme_host := regexp_replace(v_no_frag, '^https://([^/?]+).*$' , '\1');
  v_host := lower(regexp_replace(v_scheme_host, '^www\.', '', 'i'));
  v_rest := regexp_replace(v_no_frag, '^https://[^/?]+', '');

  IF position('?' IN v_rest) > 0 THEN
    v_path := split_part(v_rest, '?', 1);
    v_query := split_part(v_rest, '?', 2);
  ELSE
    v_path := v_rest;
    v_query := '';
  END IF;

  -- Collapse duplicate slashes and strip trailing slash
  v_path := regexp_replace(COALESCE(v_path, ''), '/+', '/', 'g');
  v_path := regexp_replace(v_path, '/+$', '');

  -- Kind-specific canonicalization
  IF p_kind = 'play_store' OR (v_host = 'play.google.com' AND v_path ~* '^/store/apps/details') THEN
    v_pkg := public.extract_android_package_name(v_no_frag, NULL);
    IF v_pkg <> '' THEN
      RETURN 'https://play.google.com/store/apps/details?id=' || v_pkg;
    END IF;
  END IF;

  IF p_kind = 'web_opt_in' OR (v_host = 'play.google.com' AND v_path ~* '^/apps/testing/') THEN
    v_pkg := public.extract_android_package_name(NULL, v_no_frag);
    IF v_pkg <> '' THEN
      RETURN 'https://play.google.com/apps/testing/' || v_pkg;
    END IF;
  END IF;

  IF p_kind = 'google_group' OR v_host = 'groups.google.com' THEN
    -- Normalize Google Groups multi-account path /u/0/g/<slug> -> /g/<slug>
    v_path := regexp_replace(lower(v_path), '^/u/[0-9]+/', '/');
    v_group_slug := regexp_match(v_path, '^/(?:a/([^/]+)/)?g/([^/]+)');
    IF v_group_slug IS NOT NULL THEN
      IF v_group_slug[1] IS NOT NULL AND v_group_slug[1] <> '' THEN
        RETURN 'https://groups.google.com/a/' || v_group_slug[1] || '/g/' || v_group_slug[2];
      ELSE
        RETURN 'https://groups.google.com/g/' || v_group_slug[2];
      END IF;
    END IF;
    -- Fallback for groups.google.com paths: drop query tracking params
    RETURN 'https://' || v_host || lower(v_path);
  END IF;

  -- Generic canonical URL: drop noisy localization/tracking params, keep sorted remaining params
  IF v_query <> '' THEN
    FOR v_param IN
      SELECT unnest(string_to_array(v_query, '&')) AS p ORDER BY 1
    LOOP
      CONTINUE WHEN v_param = ''
        OR v_param ~* '^(hl|gl|pli|utm_[^=]*|fbclid|gclid|si|referrer|pcampaignid)=';
      v_kept_params := array_append(v_kept_params, v_param);
    END LOOP;
  END IF;

  IF array_length(v_kept_params, 1) > 0 THEN
    RETURN 'https://' || v_host || lower(v_path) || '?' || array_to_string(v_kept_params, '&');
  END IF;

  RETURN 'https://' || v_host || lower(v_path);
END;
$$;

CREATE OR REPLACE FUNCTION public.compute_app_fingerprint(
  p_google_group_url text,
  p_web_opt_in_url text,
  p_play_store_url text,
  p_package_name text DEFAULT NULL
)
RETURNS TABLE (
  package_name text,
  google_group_url_hash text,
  web_opt_in_url_hash text,
  play_store_url_hash text,
  app_fingerprint text
)
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_norm_group text := public.normalize_app_url(p_google_group_url, 'google_group');
  v_norm_optin text := public.normalize_app_url(p_web_opt_in_url, 'web_opt_in');
  v_norm_play  text := public.normalize_app_url(p_play_store_url, 'play_store');
  v_extracted_pkg text := public.extract_android_package_name(v_norm_play, v_norm_optin);
  v_explicit_pkg  text := lower(trim(COALESCE(p_package_name, '')));
  v_final_pkg     text;
  v_group_hash    text;
  v_optin_hash    text;
  v_play_hash     text;
  v_fp            text;
BEGIN
  IF v_norm_group = '' OR v_norm_optin = '' OR v_norm_play = '' THEN
    RAISE EXCEPTION 'All three app URLs (google_group, web_opt_in, play_store) are required for fingerprinting';
  END IF;

  v_final_pkg := COALESCE(NULLIF(v_extracted_pkg, ''), NULLIF(v_explicit_pkg, ''), '');
  v_group_hash := encode(sha256(convert_to(v_norm_group, 'UTF8')), 'hex');
  v_optin_hash := encode(sha256(convert_to(v_norm_optin, 'UTF8')), 'hex');
  v_play_hash  := encode(sha256(convert_to(v_norm_play, 'UTF8')), 'hex');

  IF v_final_pkg <> '' THEN
    v_fp := encode(sha256(convert_to('pkg:' || v_final_pkg, 'UTF8')), 'hex');
  ELSE
    v_fp := encode(sha256(convert_to('urls:' || v_play_hash || '|' || v_optin_hash || '|' || v_group_hash, 'UTF8')), 'hex');
  END IF;

  RETURN QUERY SELECT v_final_pkg, v_group_hash, v_optin_hash, v_play_hash, v_fp;
END;
$$;

-- ============================================================================
-- SECTION 5: Group Membership, Time & Access Control Helper Functions
-- ============================================================================

CREATE OR REPLACE FUNCTION public.is_group_member(
  p_group_id uuid,
  p_firebase_uid text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_target text := COALESCE(NULLIF(trim(p_firebase_uid), ''), v_caller);
BEGIN
  IF p_group_id IS NULL OR v_target IS NULL THEN
    RETURN false;
  END IF;

  IF p_firebase_uid IS NOT NULL AND trim(p_firebase_uid) <> '' THEN
    IF v_caller IS DISTINCT FROM trim(p_firebase_uid)
       AND NOT public.is_app_admin()
       AND COALESCE(current_setting('testhub.internal_call', true), '') <> 'on' THEN
      RETURN false;
    END IF;
  END IF;

  RETURN EXISTS (
    SELECT 1
    FROM public.group_members gm
    WHERE gm.group_id = p_group_id
      AND gm.firebase_uid = v_target
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.is_group_member_text(
  p_group_id_text text,
  p_firebase_uid text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_group_id_text IS NULL
     OR trim(p_group_id_text) !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' THEN
    RETURN false;
  END IF;

  RETURN public.is_group_member(trim(p_group_id_text)::uuid, p_firebase_uid);
END;
$$;

CREATE OR REPLACE FUNCTION public.is_group_active(p_group_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.test_groups g
    WHERE g.id = p_group_id
      AND g.status = 'active'
      AND g.member_count = 15
      AND g.activated_at IS NOT NULL
  );
$$;

CREATE OR REPLACE FUNCTION public.is_group_before_cleanup(p_group_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.test_groups g
    WHERE g.id = p_group_id
      AND g.status IN ('waiting', 'active', 'completed')
      AND g.cleaned_at IS NULL
      AND (g.cleanup_at IS NULL OR now() < g.cleanup_at)
  );
$$;

CREATE OR REPLACE FUNCTION public.get_group_counts(p_group_id uuid)
RETURNS TABLE (
  member_count integer,
  apps_count integer
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
BEGIN
  IF p_group_id IS NULL THEN
    RETURN QUERY SELECT 0, 0;
    RETURN;
  END IF;

  IF NOT public.is_app_admin()
     AND COALESCE(current_setting('testhub.internal_call', true), '') <> 'on'
     AND NOT public.is_group_member(p_group_id, v_caller)
     AND NOT public.is_group_active(p_group_id) THEN
    RAISE EXCEPTION 'Forbidden: insufficient permission to inspect waiting group counts';
  END IF;

  RETURN QUERY
  SELECT
    COUNT(*)::integer AS member_count,
    COUNT(DISTINCT gm.app_id)::integer AS apps_count
  FROM public.group_members gm
  WHERE gm.group_id = p_group_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.calculate_group_elapsed_days(p_started_at timestamptz)
RETURNS integer
LANGUAGE sql
STABLE
AS $$
  SELECT CASE
    WHEN p_started_at IS NULL THEN 0
    ELSE LEAST(
      14,
      GREATEST(0, FLOOR(EXTRACT(EPOCH FROM (now() - p_started_at)) / 86400)::integer)
    )
  END;
$$;

CREATE OR REPLACE FUNCTION public.check_app_duplicate(
  p_google_group_url text,
  p_web_opt_in_url text,
  p_play_store_url text,
  p_package_name text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_fp record;
BEGIN
  IF v_caller IS NULL AND COALESCE(current_setting('testhub.internal_call', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Unauthorized: authentication required';
  END IF;

  SELECT * INTO v_fp
  FROM public.compute_app_fingerprint(
    p_google_group_url,
    p_web_opt_in_url,
    p_play_store_url,
    p_package_name
  );

  RETURN EXISTS (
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
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.can_access_group_private_data(p_group_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.firebase_uid() IS NOT NULL
    AND public.is_user_active_account()
    AND public.is_group_member(p_group_id, public.firebase_uid())
    AND public.is_group_before_cleanup(p_group_id);
$$;

CREATE OR REPLACE FUNCTION public.can_access_group_card(
  p_card_id text,
  p_firebase_uid text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_target text := COALESCE(NULLIF(trim(p_firebase_uid), ''), v_caller);
BEGIN
  IF p_card_id IS NULL OR v_target IS NULL THEN
    RETURN false;
  END IF;

  IF p_firebase_uid IS NOT NULL AND trim(p_firebase_uid) <> '' THEN
    IF v_caller IS DISTINCT FROM trim(p_firebase_uid)
       AND NOT public.is_app_admin() THEN
      RETURN false;
    END IF;
  END IF;

  RETURN EXISTS (
    SELECT 1
    FROM public.group_members gm_target
    JOIN public.test_groups tg ON tg.id = gm_target.group_id
    JOIN public.group_members gm_caller ON gm_caller.group_id = tg.id
    WHERE gm_target.app_id = p_card_id
      AND gm_caller.firebase_uid = v_target
      AND tg.status IN ('active', 'completed')
  );
END;
$$;

-- ============================================================================
-- SECTION 6: Server-Side Database Triggers (Anti-Tamper & Lifecycle Guards)
-- ============================================================================

-- 6.1 test_groups lifecycle guard
CREATE OR REPLACE FUNCTION public.trg_test_groups_lifecycle_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_actual_members integer;
  v_actual_apps integer;
BEGIN
  IF NEW.capacity <> 15 THEN
    RAISE EXCEPTION 'Group capacity is immutable and fixed at 15';
  END IF;

  -- Prevent tampering with immutable group metadata once created
  IF NEW.public_id IS DISTINCT FROM OLD.public_id THEN
    RAISE EXCEPTION 'Group public_id cannot be modified';
  END IF;

  -- Once no longer waiting, group cannot reopen or re-activate or change timestamps
  IF OLD.status <> 'waiting' THEN
    IF NEW.status = 'waiting' THEN
      RAISE EXCEPTION 'Cannot reopen an active or completed group for joining';
    END IF;

    IF OLD.status IN ('completed', 'cleaning', 'cleaned') AND NEW.status = 'active' THEN
      RAISE EXCEPTION 'Group cannot become active again after completion/cleanup';
    END IF;

    IF NEW.activated_at IS DISTINCT FROM OLD.activated_at
       OR NEW.started_at IS DISTINCT FROM OLD.started_at
       OR NEW.ends_at IS DISTINCT FROM OLD.ends_at
       OR NEW.cleanup_at IS DISTINCT FROM OLD.cleanup_at THEN
      RAISE EXCEPTION 'Group start/activation schedule is immutable once activated';
    END IF;

    -- Allowed forward transitions only
    IF NEW.status IS DISTINCT FROM OLD.status THEN
      IF NOT (
        (OLD.status = 'active' AND NEW.status = 'completed')
        OR (OLD.status = 'completed' AND NEW.status = 'cleaning')
        OR (OLD.status = 'cleaning' AND NEW.status = 'cleaned')
      ) THEN
        RAISE EXCEPTION 'Invalid group lifecycle transition from % to %', OLD.status, NEW.status;
      END IF;
    END IF;
  ELSE
    -- Transition from waiting -> active
    IF NEW.status = 'active' THEN
      SELECT COUNT(*)::integer, COUNT(DISTINCT gm.app_id)::integer
      INTO v_actual_members, v_actual_apps
      FROM public.group_members gm
      WHERE gm.group_id = NEW.id;

      IF v_actual_members <> 15 OR v_actual_apps <> 15 OR NEW.member_count <> 15 OR NEW.apps_count <> 15 THEN
        RAISE EXCEPTION 'Cannot activate group % before 15 members and 15 apps have joined (current: %, %)',
          NEW.id, v_actual_members, v_actual_apps;
      END IF;

      IF NEW.activated_at IS NULL THEN
        NEW.activated_at := now();
      END IF;
      NEW.started_at := NEW.activated_at;
      NEW.ends_at := NEW.started_at + interval '14 days';
      NEW.cleanup_at := NEW.started_at + interval '15 days';
    ELSIF NEW.status <> 'waiting' THEN
      RAISE EXCEPTION 'Waiting group can only transition directly to active when full';
    END IF;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_test_groups_lifecycle_guard ON public.test_groups;
CREATE TRIGGER trg_test_groups_lifecycle_guard
  BEFORE UPDATE ON public.test_groups
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_test_groups_lifecycle_guard();

-- 6.2 group_members capacity & waiting-status enforcement guard
CREATE OR REPLACE FUNCTION public.trg_group_members_before_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_group public.test_groups%ROWTYPE;
  v_current_count integer;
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

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_group_members_before_insert ON public.group_members;
CREATE TRIGGER trg_group_members_before_insert
  BEFORE INSERT ON public.group_members
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_group_members_before_insert();

DROP TRIGGER IF EXISTS trg_group_members_updated_at ON public.group_members;
CREATE TRIGGER trg_group_members_updated_at
  BEFORE UPDATE ON public.group_members
  FOR EACH ROW
  EXECUTE FUNCTION public.set_row_updated_at();

DROP TRIGGER IF EXISTS trg_app_fingerprints_updated_at ON public.app_fingerprints;
CREATE TRIGGER trg_app_fingerprints_updated_at
  BEFORE UPDATE ON public.app_fingerprints
  FOR EACH ROW
  EXECUTE FUNCTION public.set_row_updated_at();

DROP TRIGGER IF EXISTS trg_group_apps_updated_at ON public.group_apps;
CREATE TRIGGER trg_group_apps_updated_at
  BEFORE UPDATE ON public.group_apps
  FOR EACH ROW
  EXECUTE FUNCTION public.set_row_updated_at();

-- 6.3 group_app_tasks anti-tamper guard (prevents client self-completion)
CREATE OR REPLACE FUNCTION public.trg_group_app_tasks_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_has_verified_proof boolean := false;
BEGIN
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

DROP TRIGGER IF EXISTS trg_group_app_tasks_guard ON public.group_app_tasks;
CREATE TRIGGER trg_group_app_tasks_guard
  BEFORE UPDATE ON public.group_app_tasks
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_group_app_tasks_guard();

-- 6.4 group_daily_proofs anti-spoof & real-storage-file guard
CREATE OR REPLACE FUNCTION public.trg_group_daily_proofs_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_group public.test_groups%ROWTYPE;
  v_storage_exists boolean := false;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF COALESCE(current_setting('testhub.internal_call', true), '') <> 'on'
       AND NOT public.is_app_admin() THEN
      IF v_caller IS NULL OR NEW.tester_uid IS DISTINCT FROM v_caller THEN
        RAISE EXCEPTION 'Forbidden: proof tester_uid must match verified Firebase UID';
      END IF;
    END IF;

    SELECT * INTO v_group
    FROM public.test_groups
    WHERE id = NEW.group_id;

    IF NOT FOUND OR v_group.status <> 'active' OR NOT public.is_group_before_cleanup(NEW.group_id) THEN
      RAISE EXCEPTION 'Daily proofs can only be submitted for active groups before cleanup';
    END IF;

    -- Must start with tester's verified Firebase UID and target group_id folders and exist in private storage bucket
    IF split_part(NEW.storage_path, '/', 1) <> NEW.tester_uid
       OR split_part(NEW.storage_path, '/', 2) <> NEW.group_id::text THEN
      RAISE EXCEPTION 'Invalid storage_path: must reside under <tester_firebase_uid>/<group_id>/ folder';
    END IF;

    SELECT EXISTS (
      SELECT 1
      FROM storage.objects o
      WHERE o.bucket_id = 'group-proofs'
        AND o.name = NEW.storage_path
    ) INTO v_storage_exists;

    IF NOT v_storage_exists THEN
      RAISE EXCEPTION 'Proof rejected: referenced file does not exist in private group-proofs storage bucket';
    END IF;

    -- Never accept client-supplied pre-verified/rejected status on upload (fail closed)
    IF COALESCE(current_setting('testhub.internal_proof_verify', true), '') <> 'on' THEN
      IF NEW.verification_status IS DISTINCT FROM 'pending'
         OR NEW.verified_at IS NOT NULL
         OR NEW.rejection_reason IS NOT NULL THEN
        RAISE EXCEPTION 'Forbidden: new proof records cannot be pre-verified by client';
      END IF;
    END IF;

    NEW.proof_date := COALESCE(NEW.proof_date, (now() AT TIME ZONE 'UTC')::date);
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.group_id IS DISTINCT FROM OLD.group_id
       OR NEW.tester_uid IS DISTINCT FROM OLD.tester_uid
       OR NEW.app_owner_uid IS DISTINCT FROM OLD.app_owner_uid
       OR NEW.app_id IS DISTINCT FROM OLD.app_id
       OR NEW.proof_date IS DISTINCT FROM OLD.proof_date
       OR NEW.storage_path IS DISTINCT FROM OLD.storage_path
       OR NEW.file_hash IS DISTINCT FROM OLD.file_hash THEN
      RAISE EXCEPTION 'Immutable proof fields cannot be modified after submission';
    END IF;

    IF (NEW.verification_status IS DISTINCT FROM OLD.verification_status
        OR NEW.verified_at IS DISTINCT FROM OLD.verified_at)
       AND COALESCE(current_setting('testhub.internal_proof_verify', true), '') <> 'on'
       AND NOT public.is_app_admin() THEN
      RAISE EXCEPTION 'Forbidden: only server verification or admin may update proof verification_status';
    END IF;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_group_daily_proofs_guard ON public.group_daily_proofs;
CREATE TRIGGER trg_group_daily_proofs_guard
  BEFORE INSERT OR UPDATE ON public.group_daily_proofs
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_group_daily_proofs_guard();

-- ============================================================================
-- SECTION 7: Atomic & Secure RPC Operations
-- ============================================================================

-- 7.1 Internal Activation Function (NEVER directly callable by untrusted clients)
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

  -- Idempotency: if already active/completed/cleaning/cleaned, return existing immutable row without re-activating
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

  -- Activate once with unified DB server timestamps (14 days test + Day 15 cleanup)
  UPDATE public.test_groups
  SET status = 'active',
      member_count = 15,
      apps_count = 15,
      activated_at = v_now,
      started_at = v_now,
      ends_at = v_now + interval '14 days',
      cleanup_at = v_now + interval '15 days'
  WHERE id = p_group_id
    AND status = 'waiting'
  RETURNING * INTO v_group;

  -- Generate 14 tasks per member (every other app, NEVER own app; idempotent ON CONFLICT DO NOTHING)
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

  -- Automatically provision a new open waiting group ready for incoming developers
  PERFORM pg_advisory_xact_lock(hashtext('testhub_waiting_group_queue'));
  IF NOT EXISTS (
    SELECT 1
    FROM public.test_groups wg
    WHERE wg.status = 'waiting'
      AND wg.id <> p_group_id
  ) THEN
    INSERT INTO public.test_groups (status, capacity, member_count, apps_count, created_by)
    VALUES ('waiting', 15, 0, 0, NULL);
  END IF;

  RETURN v_group;
END;
$$;

-- 7.2 Admin-Guarded Activation RPC (rejects non-admins and groups with < 15 members)
CREATE OR REPLACE FUNCTION public.activate_test_group(p_group_id uuid)
RETURNS public.test_groups
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.is_app_admin() THEN
    RAISE EXCEPTION 'Forbidden: group activation occurs automatically on 15th member or by admin only';
  END IF;

  RETURN public.activate_test_group_internal(p_group_id);
END;
$$;

-- 7.3 Create Waiting Test Group RPC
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
  v_caller text := public.firebase_uid();
  v_created public.test_groups%ROWTYPE;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: restricted or banned accounts cannot create waiting groups';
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
    v_caller
  )
  RETURNING * INTO v_created;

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

-- 7.4 Atomic Concurrency-Safe Join Test Group RPC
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
  v_attempt integer;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  -- 1. Verify authenticated, active Firebase UID
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  IF p_app_id IS NULL OR trim(p_app_id) = '' THEN
    RAISE EXCEPTION 'App ID is required to join a test group';
  END IF;

  -- 2. Verify app ownership server-side from public.cards (fingerprint NEVER replaces ownership check)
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

  v_app_name   := COALESCE(NULLIF(trim(v_card.app_name), ''), NULLIF(trim(p_app_name), ''), 'TestHub App');
  v_app_icon   := COALESCE(NULLIF(trim(v_card.app_icon_url), ''), NULLIF(trim(p_app_icon_url), ''), '');
  v_group_url  := COALESCE(NULLIF(trim(v_card.group_url), ''), NULLIF(trim(p_google_group_url), ''), '');
  v_opt_in_url := COALESCE(NULLIF(trim(v_card.opt_in_url), ''), NULLIF(trim(p_web_opt_in_url), ''), '');
  v_play_url   := COALESCE(NULLIF(trim(v_card.play_store_url), ''), NULLIF(trim(p_play_store_url), ''), '');

  IF v_group_url !~* '^https?://' OR v_opt_in_url !~* '^https?://' OR v_play_url !~* '^https?://' THEN
    RAISE EXCEPTION 'Valid HTTP/HTTPS Google Group, Web Opt-in, and Play Store URLs are required';
  END IF;

  -- 3. Compute canonical SHA-256 hashes & app fingerprint + reject duplicates globally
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

  -- 4. Acquire & lock target waiting group (prevents 16th member race across concurrent requests)
  IF p_group_id IS NOT NULL THEN
    SELECT * INTO v_group
    FROM public.test_groups tg
    WHERE tg.id = p_group_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Target test group % not found', p_group_id;
    END IF;

    IF v_group.status <> 'waiting' THEN
      RAISE EXCEPTION 'Group % is no longer open for joining (status: %)', p_group_id, v_group.status;
    END IF;

    IF v_group.member_count >= 15 THEN
      RAISE EXCEPTION 'Group % has reached capacity (15/15)', p_group_id;
    END IF;
  ELSE
    FOR v_attempt IN 1..10 LOOP
      SELECT tg.* INTO v_group
      FROM public.test_groups tg
      WHERE tg.status = 'waiting'
        AND tg.member_count < 15
      ORDER BY tg.created_at ASC, tg.id ASC
      LIMIT 1
      FOR UPDATE;

      IF FOUND AND v_group.status = 'waiting' AND v_group.member_count < 15 THEN
        EXIT;
      END IF;

      -- No waiting group available (or locked group just transitioned to active): safely create one
      PERFORM pg_advisory_xact_lock(hashtext('testhub_waiting_group_queue'));
      SELECT tg.* INTO v_group
      FROM public.test_groups tg
      WHERE tg.status = 'waiting'
        AND tg.member_count < 15
      ORDER BY tg.created_at ASC, tg.id ASC
      LIMIT 1
      FOR UPDATE;

      IF FOUND AND v_group.status = 'waiting' AND v_group.member_count < 15 THEN
        EXIT;
      END IF;

      INSERT INTO public.test_groups (status, capacity, member_count, apps_count, created_by)
      VALUES ('waiting', 15, 0, 0, v_caller)
      RETURNING * INTO v_group;

      EXIT;
    END LOOP;

    IF v_group.id IS NULL OR v_group.status <> 'waiting' OR v_group.member_count >= 15 THEN
      RAISE EXCEPTION 'Could not lock an open waiting test group; please retry';
    END IF;
  END IF;

  -- 5. Verify member is not already in this group
  IF EXISTS (
    SELECT 1
    FROM public.group_members gm
    WHERE gm.group_id = v_group.id
      AND gm.firebase_uid = v_caller
  ) THEN
    RAISE EXCEPTION 'Duplicate member: developer % is already a member of group %', v_caller, v_group.id;
  END IF;

  -- 6. Verify actual live count under lock < 15
  SELECT COUNT(*)::integer INTO v_new_count
  FROM public.group_members gm
  WHERE gm.group_id = v_group.id;

  IF v_new_count >= 15 THEN
    RAISE EXCEPTION 'Group % is already full (15/15)', v_group.id;
  END IF;

  -- 7. Record persistent SHA-256 fingerprint (unique indexes enforce concurrency safety)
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

  -- 8. Insert member & private group app snapshot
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

  -- 9. Update counts atomically & activate in same transaction when count reaches 15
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

-- 7.5 Safe Public Active Groups Preview RPC (Strict Data Isolation — 4 safe fields ONLY)
CREATE OR REPLACE FUNCTION public.get_public_active_groups()
RETURNS TABLE (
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

-- 7.6 Strict Member-Only Group Private Details RPC
CREATE OR REPLACE FUNCTION public.get_group_private_details(p_group_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_group public.test_groups%ROWTYPE;
  v_member public.group_members%ROWTYPE;
  v_apps jsonb := '[]'::jsonb;
  v_tasks jsonb := '[]'::jsonb;
  v_proofs jsonb := '[]'::jsonb;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  IF p_group_id IS NULL THEN
    RAISE EXCEPTION 'Forbidden: access denied';
  END IF;

  SELECT * INTO v_group
  FROM public.test_groups g
  WHERE g.id = p_group_id;

  -- Intentionally identical denial message whether group ID does not exist or caller is non-member
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Forbidden: access to requested group is denied';
  END IF;

  SELECT * INTO v_member
  FROM public.group_members gm
  WHERE gm.group_id = p_group_id
    AND gm.firebase_uid = v_caller;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Forbidden: access to requested group is denied';
  END IF;

  IF NOT public.is_group_before_cleanup(p_group_id) THEN
    RAISE EXCEPTION 'Forbidden: group data has reached cleanup lifecycle stage';
  END IF;

  -- App links remain LOCKED while status = 'waiting' (only caller's own app is shown;
  -- all 15 group apps unlock ONLY when group is active/completed).
  IF v_group.status IN ('active', 'completed') THEN
    SELECT COALESCE(jsonb_agg(
      jsonb_build_object(
        'app_id', ga.app_id,
        'owner_uid', ga.owner_uid,
        'app_name', ga.app_name,
        'app_icon_url', ga.app_icon_url,
        'package_name', ga.package_name,
        'google_group_url', ga.google_group_url,
        'web_opt_in_url', ga.web_opt_in_url,
        'play_store_url', ga.play_store_url,
        'is_own_app', (ga.owner_uid = v_caller)
      ) ORDER BY ga.created_at ASC
    ), '[]'::jsonb)
    INTO v_apps
    FROM public.group_apps ga
    WHERE ga.group_id = p_group_id;
  ELSE
    SELECT COALESCE(jsonb_agg(
      jsonb_build_object(
        'app_id', ga.app_id,
        'owner_uid', ga.owner_uid,
        'app_name', ga.app_name,
        'app_icon_url', ga.app_icon_url,
        'package_name', ga.package_name,
        'google_group_url', ga.google_group_url,
        'web_opt_in_url', ga.web_opt_in_url,
        'play_store_url', ga.play_store_url,
        'is_own_app', true
      )
    ), '[]'::jsonb)
    INTO v_apps
    FROM public.group_apps ga
    WHERE ga.group_id = p_group_id
      AND ga.owner_uid = v_caller;
  END IF;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', t.id,
      'app_id', t.app_id,
      'app_owner_uid', t.app_owner_uid,
      'google_group_joined', t.google_group_joined,
      'web_opt_in_completed', t.web_opt_in_completed,
      'app_download_verified', t.app_download_verified,
      'google_group_completed_at', t.google_group_completed_at,
      'web_opt_in_completed_at', t.web_opt_in_completed_at,
      'download_verified_at', t.download_verified_at,
      'status', t.status
    ) ORDER BY t.created_at ASC
  ), '[]'::jsonb)
  INTO v_tasks
  FROM public.group_app_tasks t
  WHERE t.group_id = p_group_id
    AND t.tester_uid = v_caller;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', p.id,
      'app_id', p.app_id,
      'tester_uid', p.tester_uid,
      'app_owner_uid', p.app_owner_uid,
      'proof_date', p.proof_date,
      'storage_path', p.storage_path,
      'file_hash', p.file_hash,
      'verification_status', p.verification_status,
      'verified_at', p.verified_at,
      'created_at', p.created_at
    ) ORDER BY p.proof_date DESC, p.created_at DESC
  ), '[]'::jsonb)
  INTO v_proofs
  FROM public.group_daily_proofs p
  WHERE p.group_id = p_group_id
    AND (p.tester_uid = v_caller OR p.app_owner_uid = v_caller);

  RETURN jsonb_build_object(
    'group', jsonb_build_object(
      'id', v_group.id,
      'public_group_id', v_group.public_id,
      'status', v_group.status,
      'capacity', v_group.capacity,
      'member_count', v_group.member_count,
      'apps_count', v_group.apps_count,
      'activated_at', v_group.activated_at,
      'started_at', v_group.started_at,
      'ends_at', v_group.ends_at,
      'cleanup_at', v_group.cleanup_at,
      'elapsed_days', public.calculate_group_elapsed_days(COALESCE(v_group.started_at, v_group.activated_at))
    ),
    'my_membership', jsonb_build_object(
      'id', v_member.id,
      'app_id', v_member.app_id,
      'joined_at', v_member.joined_at
    ),
    'links_unlocked', (v_group.status IN ('active', 'completed')),
    'apps', v_apps,
    'tasks', v_tasks,
    'proofs', v_proofs
  );
END;
$$;

-- 7.7 Caller's Own Joined Groups List RPC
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
  ORDER BY gm.joined_at DESC;
$$;

-- ============================================================================
-- SECTION 8: Function Execute Privileges Hardening
-- ============================================================================

REVOKE ALL ON FUNCTION public.activate_test_group_internal(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.activate_test_group(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_waiting_test_group() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.join_test_group_atomic(uuid, text, text, text, text, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_group_private_details(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_my_test_groups() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.check_app_duplicate(text, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_group_counts(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.can_access_group_private_data(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_public_active_groups() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.firebase_uid() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_group_member(uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_group_member_text(text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_group_active(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_group_before_cleanup(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.calculate_group_elapsed_days(timestamptz) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_group_counts(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_app_duplicate(text, text, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.can_access_group_private_data(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.can_access_group_card(text, text) TO anon, authenticated;

GRANT EXECUTE ON FUNCTION public.create_waiting_test_group() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.join_test_group_atomic(uuid, text, text, text, text, text, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.activate_test_group(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_public_active_groups() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_group_private_details(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_test_groups() TO anon, authenticated;

-- ============================================================================
-- SECTION 9: Row Level Security (RLS) Enablement & Strict Policies
-- ============================================================================

ALTER TABLE public.test_groups ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_fingerprints ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.group_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.group_apps ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.group_app_tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.group_daily_proofs ENABLE ROW LEVEL SECURITY;

-- Clean up any prior policies on new group tables for full idempotency
DO $$
DECLARE
  pol record;
BEGIN
  FOR pol IN
    SELECT schemaname, tablename, policyname
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN (
        'test_groups',
        'app_fingerprints',
        'group_members',
        'group_apps',
        'group_app_tasks',
        'group_daily_proofs'
      )
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON %I.%I', pol.policyname, pol.schemaname, pol.tablename);
  END LOOP;
END $$;

-- 9.1 test_groups RLS: NO unrestricted direct reads; members or admin only (public uses get_public_active_groups RPC)
CREATE POLICY test_groups_select_member_or_admin ON public.test_groups
  FOR SELECT USING (
    public.is_app_admin()
    OR public.is_group_member(id, public.firebase_uid())
  );

CREATE POLICY test_groups_insert_admin_only ON public.test_groups
  FOR INSERT WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

CREATE POLICY test_groups_update_admin_only ON public.test_groups
  FOR UPDATE USING (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  )
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

CREATE POLICY test_groups_delete_admin_only ON public.test_groups
  FOR DELETE USING (public.is_app_admin());

-- 9.2 group_members RLS: Members can only see fellow members of their own group; NO direct self-insert
CREATE POLICY group_members_select_member_or_admin ON public.group_members
  FOR SELECT USING (
    public.is_app_admin()
    OR public.is_group_member(group_id, public.firebase_uid())
  );

-- Note: Direct INSERT/UPDATE/DELETE intentionally denied to normal users; all joins occur via join_test_group_atomic RPC
CREATE POLICY group_members_admin_write ON public.group_members
  FOR ALL USING (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  )
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

-- 9.3 group_apps RLS: Locked until group is active/completed (except owner can view own entry)
CREATE POLICY group_apps_select_locked_until_active ON public.group_apps
  FOR SELECT USING (
    public.is_app_admin()
    OR owner_uid = public.firebase_uid()
    OR (
      public.is_group_member(group_id, public.firebase_uid())
      AND EXISTS (
        SELECT 1
        FROM public.test_groups tg
        WHERE tg.id = group_apps.group_id
          AND tg.status IN ('active', 'completed')
      )
    )
  );

CREATE POLICY group_apps_admin_write ON public.group_apps
  FOR ALL USING (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  )
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

-- 9.4 app_fingerprints RLS: Owner can view own fingerprints; cannot read/modify/delete others
CREATE POLICY app_fingerprints_select_own_or_admin ON public.app_fingerprints
  FOR SELECT USING (
    firebase_uid = public.firebase_uid()
    OR public.is_app_admin()
  );

CREATE POLICY app_fingerprints_admin_write ON public.app_fingerprints
  FOR ALL USING (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  )
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

-- 9.5 group_app_tasks RLS: Members only (tester or app owner); direct UPDATE/INSERT/DELETE denied to prevent bypass
CREATE POLICY group_app_tasks_select_authorized ON public.group_app_tasks
  FOR SELECT USING (
    public.is_app_admin()
    OR (
      public.is_group_member(group_id, public.firebase_uid())
      AND (
        tester_uid = public.firebase_uid()
        OR app_owner_uid = public.firebase_uid()
      )
    )
  );

CREATE POLICY group_app_tasks_admin_write ON public.group_app_tasks
  FOR ALL USING (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  )
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

-- 9.6 group_daily_proofs RLS: Tester & App Owner (within same group) or Admin only; Insert strictly validated
CREATE POLICY group_daily_proofs_select_authorized ON public.group_daily_proofs
  FOR SELECT USING (
    public.is_app_admin()
    OR (
      public.is_group_member(group_id, public.firebase_uid())
      AND (
        tester_uid = public.firebase_uid()
        OR app_owner_uid = public.firebase_uid()
      )
    )
  );

CREATE POLICY group_daily_proofs_insert_member ON public.group_daily_proofs
  FOR INSERT WITH CHECK (
    tester_uid = public.firebase_uid()
    AND tester_uid <> app_owner_uid
    AND verification_status = 'pending'
    AND verified_at IS NULL
    AND public.is_user_active_account()
    AND public.is_group_member(group_id, public.firebase_uid())
    AND public.is_group_active(group_id)
    AND public.is_group_before_cleanup(group_id)
  );

CREATE POLICY group_daily_proofs_update_admin_only ON public.group_daily_proofs
  FOR UPDATE USING (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  )
  WITH CHECK (
    public.is_app_admin()
    OR COALESCE(current_setting('testhub.internal_call', true), '') = 'on'
  );

CREATE POLICY group_daily_proofs_delete_admin_only ON public.group_daily_proofs
  FOR DELETE USING (public.is_app_admin());

-- 9.7 Harden cards SELECT policy ONLY for group-private cards (is_group_only = true)
-- Existing solo/exchange cards (is_group_only = false) remain completely unchanged.
DROP POLICY IF EXISTS cards_select_public_or_owner ON public.cards;
CREATE POLICY cards_select_public_or_owner ON public.cards
  FOR SELECT USING (
    (COALESCE(is_suspended, false) = false AND COALESCE(is_group_only, false) = false)
    OR owner_id = public.firebase_uid()
    OR public.is_app_admin()
    OR (
      COALESCE(is_group_only, false) = true
      AND public.can_access_group_card(id, public.firebase_uid())
    )
  );

-- ============================================================================
-- SECTION 10: Private Storage Bucket ('group-proofs') & Strict Object RLS
-- ============================================================================

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'group-proofs',
  'group-proofs',
  false,
  5242880,
  ARRAY['image/jpeg', 'image/png', 'image/webp']
)
ON CONFLICT (id) DO UPDATE SET
  public = false,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "testhub_group_proofs_select_authorized" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_insert_member" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_admin_update" ON storage.objects;
DROP POLICY IF EXISTS "testhub_group_proofs_admin_delete" ON storage.objects;

CREATE POLICY "testhub_group_proofs_select_authorized" ON storage.objects
  FOR SELECT USING (
    bucket_id = 'group-proofs'
    AND (
      public.is_app_admin()
      OR (storage.foldername(name))[1] = public.firebase_uid()
      OR EXISTS (
        SELECT 1
        FROM public.group_daily_proofs p
        WHERE p.storage_path = name
          AND public.is_group_member(p.group_id, public.firebase_uid())
          AND (p.tester_uid = public.firebase_uid() OR p.app_owner_uid = public.firebase_uid())
      )
    )
  );

CREATE POLICY "testhub_group_proofs_insert_member" ON storage.objects
  FOR INSERT WITH CHECK (
    bucket_id = 'group-proofs'
    AND public.firebase_uid() IS NOT NULL
    AND public.is_user_active_account()
    AND (storage.foldername(name))[1] = public.firebase_uid()
    AND public.is_group_member_text((storage.foldername(name))[2], public.firebase_uid())
  );

CREATE POLICY "testhub_group_proofs_admin_update" ON storage.objects
  FOR UPDATE USING (
    bucket_id = 'group-proofs'
    AND public.is_app_admin()
  );

CREATE POLICY "testhub_group_proofs_admin_delete" ON storage.objects
  FOR DELETE USING (
    bucket_id = 'group-proofs'
    AND public.is_app_admin()
  );

-- ============================================================================
-- SECTION 11: Conditional Realtime Publication Enrollment
-- ============================================================================

DO $$
DECLARE
  tbl text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    FOREACH tbl IN ARRAY ARRAY[
      'test_groups',
      'group_members',
      'group_app_tasks',
      'group_daily_proofs'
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

NOTIFY pgrst, 'reload schema';