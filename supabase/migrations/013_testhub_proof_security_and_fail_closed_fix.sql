-- ============================================================================
-- TestHub Migration 013: Proof Upload Paths, Trigger Parity, Internal Credit
--                        Lockdown & Fail-Closed 14-Day Window Hardening
-- ============================================================================
-- Additive, non-destructive & idempotent security migration.
-- Does NOT modify historical migrations 001..012 or delete any user data.
--
-- Security fixes included:
-- 1. Direct & RPC Proof Insert Parity:
--    - Hardens RLS policy public.group_daily_proofs_insert_member to enforce
--      valid group_apps owner match, group_app_tasks existence, completed
--      google_group_joined & web_opt_in_completed prerequisites, and clean
--      initial 'pending' state (no pre-verified/credited/reviewed fields).
--    - Hardens BEFORE INSERT trigger public.trg_group_daily_proofs_guard() so
--      direct INSERTs cannot bypass task prerequisites, spoof app_owner_uid,
--      forge proof_date/day_deadline_at, pre-verify/credit, or submit for
--      waiting/expired/invalid groups (with zero duplicate lookups on RPC path).
-- 2. Lockdown of public.credit_expired_pending_group_proofs_atomic(uuid):
--    - REVOKES EXECUTE from PUBLIC, anon, and authenticated (retains service_role
--      and internal SECURITY DEFINER callers).
--    - Adds internal authorization, membership, non-null group scoping (unless
--      admin/service_role), and pending deadline/status guards inside the body.
-- 3. Fail-Closed Ordering in public.submit_group_daily_proof_atomic(...):
--    - Validates caller auth, active account, group existence, Fail-Closed
--      14-day window, group membership, app ownership, completed task steps,
--      and Storage object BEFORE setting internal flags or invoking
--      credit_expired_pending_group_proofs_atomic(p_group_id) (zero side effects
--      for unauthorized or invalid calls).
-- 4. Fail-Closed Test Window Helpers & Storage Upload Policy:
--    - Hardens is_group_active(uuid), is_group_active_text(text),
--      is_group_before_cleanup(uuid), and storage policy
--      "testhub_group_proofs_insert_member" so invalid/missing activation or
--      end timestamps on non-waiting groups always fail closed.
-- ============================================================================

-- 1. Fail-Closed active 14-day group helper (consistent with test_groups constraints)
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
      AND g.apps_count = 15
      AND g.activated_at IS NOT NULL
      AND g.started_at IS NOT NULL
      AND g.started_at = g.activated_at
      AND g.ends_at IS NOT NULL
      AND g.ends_at = (g.started_at + interval '14 days')
      AND g.cleanup_at IS NOT NULL
      AND g.cleanup_at = (g.started_at + interval '15 days')
      AND g.cleaned_at IS NULL
      AND now() >= g.started_at
      AND now() < g.ends_at
      AND now() < g.cleanup_at
  );
$$;

REVOKE ALL ON FUNCTION public.is_group_active(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_group_active(uuid) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.is_group_active_text(p_group_id_text text)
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

  RETURN public.is_group_active(trim(p_group_id_text)::uuid);
END;
$$;

REVOKE ALL ON FUNCTION public.is_group_active_text(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_group_active_text(text) TO anon, authenticated;

-- 2. Fail-Closed cleanup window helper (only 'waiting' groups may have NULL activation timestamps)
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
      AND g.cleaned_at IS NULL
      AND (
        (
          g.status = 'waiting'
          AND g.activated_at IS NULL
          AND g.started_at IS NULL
          AND g.ends_at IS NULL
          AND g.cleanup_at IS NULL
        )
        OR (
          g.status IN ('active', 'completed')
          AND g.activated_at IS NOT NULL
          AND g.started_at IS NOT NULL
          AND g.started_at = g.activated_at
          AND g.ends_at IS NOT NULL
          AND g.ends_at = (g.started_at + interval '14 days')
          AND g.cleanup_at IS NOT NULL
          AND g.cleanup_at = (g.started_at + interval '15 days')
          AND now() < g.cleanup_at
        )
      )
  );
$$;

REVOKE ALL ON FUNCTION public.is_group_before_cleanup(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_group_before_cleanup(uuid) TO anon, authenticated;

-- 3. Harden group-proofs Storage upload policy to require active 14-day group window
DROP POLICY IF EXISTS "testhub_group_proofs_insert_member" ON storage.objects;
CREATE POLICY "testhub_group_proofs_insert_member" ON storage.objects
  FOR INSERT WITH CHECK (
    bucket_id = 'group-proofs'
    AND public.firebase_uid() IS NOT NULL
    AND public.is_user_active_account()
    AND (storage.foldername(name))[1] = public.firebase_uid()
    AND public.is_group_member_text((storage.foldername(name))[2], public.firebase_uid())
    AND public.is_group_active_text((storage.foldername(name))[2])
  );

-- 4. Harden direct INSERT RLS policy on public.group_daily_proofs
DROP POLICY IF EXISTS group_daily_proofs_insert_member ON public.group_daily_proofs;
CREATE POLICY group_daily_proofs_insert_member ON public.group_daily_proofs
  FOR INSERT WITH CHECK (
    public.firebase_uid() IS NOT NULL
    AND public.is_user_active_account()
    AND tester_uid = public.firebase_uid()
    AND tester_uid <> app_owner_uid
    AND verification_status = 'pending'
    AND verified_at IS NULL
    AND reviewed_at IS NULL
    AND reviewed_by IS NULL
    AND rejection_reason IS NULL
    AND credited_at IS NULL
    AND late_review_status IS NULL
    AND late_review_reason IS NULL
    AND late_reviewed_at IS NULL
    AND late_reviewed_by IS NULL
    AND current_attempt_id IS NULL
    AND attempts_count = 1
    AND public.is_group_member(group_id, public.firebase_uid())
    AND public.is_group_active(group_id)
    AND EXISTS (
      SELECT 1
      FROM public.group_apps ga
      JOIN public.group_app_tasks t
        ON t.group_id = ga.group_id
       AND t.app_id = ga.app_id
       AND t.app_owner_uid = ga.owner_uid
      WHERE ga.group_id = group_daily_proofs.group_id
        AND ga.app_id = group_daily_proofs.app_id
        AND ga.owner_uid = group_daily_proofs.app_owner_uid
        AND t.tester_uid = public.firebase_uid()
        AND t.google_group_joined = true
        AND t.web_opt_in_completed = true
    )
  );

-- 5. Lock down credit_expired_pending_group_proofs_atomic(uuid):
--    - Revoke public/client execute (PUBLIC, anon, authenticated).
--    - Enforce internal caller / admin / service_role + valid membership inside function.
CREATE OR REPLACE FUNCTION public.credit_expired_pending_group_proofs_atomic(
  p_group_id uuid DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_is_internal boolean := (COALESCE(current_setting('testhub.internal_call', true), '') = 'on');
  v_jwt_role text := lower(trim(COALESCE(
    NULLIF(auth.role(), ''),
    NULLIF(current_setting('request.jwt.claim.role', true), ''),
    NULLIF(COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::jsonb ->> 'role', ''),
    ''
  )));
  v_now timestamptz := now();
  v_today date := (v_now AT TIME ZONE 'UTC')::date;
  v_credited_count integer := 0;
  v_row record;
BEGIN
  -- Fail-Closed caller & scope authorization
  IF v_is_internal THEN
    -- Internal RPC calls (from workspace/submit RPCs) must target a specific group
    IF p_group_id IS NULL THEN
      RAISE EXCEPTION 'Forbidden: internal auto-credit requires a target group_id';
    END IF;
    IF v_caller IS NOT NULL
       AND NOT public.is_app_admin()
       AND (
         NOT public.is_user_active_account()
         OR NOT public.is_group_member(p_group_id, v_caller)
       ) THEN
      RAISE EXCEPTION 'Forbidden: caller is not an active member of this group';
    END IF;
  ELSIF v_caller IS NOT NULL THEN
    -- Authenticated JWT call (if ever reached outside PostgREST revocation)
    IF public.is_app_admin() THEN
      NULL; -- Admin may target a group or NULL
    ELSE
      IF p_group_id IS NULL THEN
        RAISE EXCEPTION 'Forbidden: global pending proof crediting is restricted to administrators or maintenance';
      END IF;
      IF NOT public.is_user_active_account()
         OR NOT public.is_group_member(p_group_id, v_caller) THEN
        RAISE EXCEPTION 'Forbidden: only active members of the target group may trigger deadline credit';
      END IF;
    END IF;
  ELSE
    -- Unauthenticated HTTP/anon calls are strictly rejected; allow only service_role JWT or direct postgres/pg_cron SQL maintenance
    IF NOT (
      v_jwt_role = 'service_role'
      OR (
        v_jwt_role = ''
        AND session_user IN ('postgres', 'supabase_admin', 'service_role')
      )
    ) THEN
      RAISE EXCEPTION 'Unauthorized: credit_expired_pending_group_proofs_atomic is restricted to internal server and maintenance execution';
    END IF;
  END IF;

  PERFORM set_config('testhub.internal_call', 'on', true);
  PERFORM set_config('testhub.internal_proof_credit', 'on', true);

  FOR v_row IN
    SELECT p.id, p.group_id, p.tester_uid, p.app_owner_uid, p.app_id, p.proof_date, p.current_attempt_id
    FROM public.group_daily_proofs p
    JOIN public.test_groups g ON g.id = p.group_id
    WHERE p.verification_status = 'pending'
      AND (p_group_id IS NULL OR p.group_id = p_group_id)
      AND g.status IN ('active', 'completed')
      AND g.cleaned_at IS NULL
      AND g.activated_at IS NOT NULL
      AND g.started_at IS NOT NULL
      AND g.ends_at IS NOT NULL
      AND p.submitted_at <= v_now
      AND (p.day_deadline_at <= v_now OR p.proof_date < v_today)
    FOR UPDATE OF p SKIP LOCKED
  LOOP
    UPDATE public.group_daily_proofs
    SET verification_status = 'credited_pending',
        credited_at = v_now
    WHERE id = v_row.id
      AND verification_status = 'pending';

    UPDATE public.group_daily_proof_attempts
    SET status = 'credited_pending',
        credited_at = v_now
    WHERE proof_id = v_row.id
      AND status = 'pending';

    INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
    SELECT
      'notif_credit_' || replace(v_row.id::text, '-', ''),
      v_row.tester_uid,
      'تم احتساب إنجاز اختبارك تلقائياً ✅',
      'انتهت مهلة اليوم وبقي إثباتك معلقاً دون مراجعة من صاحب التطبيق، لذا تم اعتماده احتسابياً (credited_pending) لحماية حقك.',
      'success',
      false,
      v_now
    ON CONFLICT (id) DO NOTHING;

    v_credited_count := v_credited_count + 1;
  END LOOP;

  RETURN v_credited_count;
END;
$$;

REVOKE ALL ON FUNCTION public.credit_expired_pending_group_proofs_atomic(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.credit_expired_pending_group_proofs_atomic(uuid) TO service_role;

-- 6. Harden trg_group_daily_proofs_guard() for BOTH direct INSERT and RPC paths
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
  v_valid_insert boolean := false;
  v_storage_exists boolean := false;
BEGIN
  IF TG_OP = 'INSERT' THEN
    -- Invariants enforced on EVERY INSERT (zero extra queries)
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

    -- Full direct-INSERT enforcement whenever NOT already validated by submit_group_daily_proof_atomic
    IF NOT v_is_proof_rpc THEN
      IF NOT v_is_internal_call THEN
        IF v_caller IS NULL OR NEW.tester_uid IS DISTINCT FROM v_caller THEN
          RAISE EXCEPTION 'Forbidden: proof tester_uid must match verified Firebase UID';
        END IF;
        IF NOT public.is_user_active_account() THEN
          RAISE EXCEPTION 'Forbidden: account is restricted, banned, or not registered';
        END IF;
      END IF;

      -- Single joined check: fail-closed active 14-day group, membership, app owner match, and completed task prerequisites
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

      -- Force authoritative server UTC date/deadline/attempt values on direct inserts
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

-- 7. Fail-Closed submit_group_daily_proof_atomic:
--    All validations precede internal flags and deadline crediting (zero side effects on failure).
CREATE OR REPLACE FUNCTION public.submit_group_daily_proof_atomic(
  p_group_id uuid,
  p_app_id text,
  p_storage_path text,
  p_file_hash text,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_group public.test_groups%ROWTYPE;
  v_task public.group_app_tasks%ROWTYPE;
  v_app public.group_apps%ROWTYPE;
  v_existing public.group_daily_proofs%ROWTYPE;
  v_attempt public.group_daily_proof_attempts%ROWTYPE;
  v_tester_name text := 'مطور';
  v_now timestamptz := now();
  v_today date := (v_now AT TIME ZONE 'UTC')::date;
  v_deadline timestamptz := ((v_today + 1)::timestamp AT TIME ZONE 'UTC');
  v_clean_path text := regexp_replace(trim(COALESCE(p_storage_path, '')), '^group-proofs/', '');
  v_clean_hash text := lower(trim(COALESCE(p_file_hash, '')));
  v_clean_note text := NULLIF(trim(COALESCE(p_note, '')), '');
  v_storage_exists boolean := false;
  v_next_attempt integer := 1;
  v_proof_id uuid;
BEGIN
  -- 1. Caller authentication & valid active account check
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account is restricted, banned, or not registered';
  END IF;

  -- 2. Group existence, status, and Fail-Closed 14-day test window checks
  IF p_group_id IS NULL THEN
    RAISE EXCEPTION 'معرّف المجموعة مطلوب.';
  END IF;

  SELECT * INTO v_group
  FROM public.test_groups
  WHERE id = p_group_id;

  IF NOT FOUND
     OR v_group.status <> 'active'
     OR v_group.member_count <> 15
     OR v_group.apps_count <> 15
     OR v_group.activated_at IS NULL
     OR v_group.started_at IS NULL
     OR v_group.started_at <> v_group.activated_at
     OR v_group.ends_at IS NULL
     OR v_group.ends_at <> (v_group.started_at + interval '14 days')
     OR v_group.cleanup_at IS NULL
     OR v_group.cleanup_at <> (v_group.started_at + interval '15 days')
     OR v_group.cleaned_at IS NOT NULL
     OR v_now < v_group.started_at
     OR v_now >= v_group.ends_at
     OR v_now >= v_group.cleanup_at THEN
    RAISE EXCEPTION 'المجموعة غير نشطة حالياً أو انتهت فترة الاختبار (14 يوماً).';
  END IF;

  -- 3. Membership check BEFORE any DB write/credit side effect
  IF NOT public.is_group_member(p_group_id, v_caller) THEN
    RAISE EXCEPTION 'Forbidden: you are not a member of this group';
  END IF;

  -- 4. App existence & anti-self-testing check
  SELECT * INTO v_app
  FROM public.group_apps ga
  WHERE ga.group_id = p_group_id
    AND ga.app_id = p_app_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'التطبيق المحدد غير مسجل في هذه المجموعة.';
  END IF;

  IF v_app.owner_uid = v_caller THEN
    RAISE EXCEPTION 'Forbidden: لا يمكنك إرسال إثبات اختبار لتطبيقك الشخصي.';
  END IF;

  -- 5. Mandatory task assignment + owner match + Google Group & Web Opt-in completion
  SELECT * INTO v_task
  FROM public.group_app_tasks t
  WHERE t.group_id = p_group_id
    AND t.tester_uid = v_caller
    AND t.app_id = p_app_id
    AND t.app_owner_uid = v_app.owner_uid;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'لم يتم العثور على مهمة الاختبار لهذا التطبيق في المجموعة.';
  END IF;

  IF NOT (COALESCE(v_task.google_group_joined, false) AND COALESCE(v_task.web_opt_in_completed, false)) THEN
    RAISE EXCEPTION 'يجب إكمال خطوة الانضمام إلى مجموعة Google والموافقة على رابط اختبار الويب قبل إرسال الإثبات اليومي.';
  END IF;

  -- 6. Validate Storage object path, SHA-256 hash, and existence in private 'group-proofs' bucket
  IF v_clean_path = '' OR v_clean_path ~* '^data:' OR v_clean_path ~* '^blob:' OR v_clean_path ~* '^https?://' OR v_clean_path ~ '\.\.' THEN
    RAISE EXCEPTION 'مسار صورة الإثبات غير صالح. يُمنع استخدام Base64 أو روابط مؤقتة.';
  END IF;

  IF split_part(v_clean_path, '/', 1) <> v_caller OR split_part(v_clean_path, '/', 2) <> p_group_id::text THEN
    RAISE EXCEPTION 'مسار التخزين يجب أن يكون ضمن مجلد المستخدم والمجموعة.';
  END IF;

  IF v_clean_hash !~ '^[a-f0-9]{64}$' THEN
    RAISE EXCEPTION 'بصمة SHA-256 لصورة الإثبات غير صالحة.';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM storage.objects o
    WHERE o.bucket_id = 'group-proofs'
      AND o.name = v_clean_path
  ) INTO v_storage_exists;

  IF NOT v_storage_exists THEN
    RAISE EXCEPTION 'فشل التحقق من ملف الإثبات في Supabase Storage. يرجى إعادة رفع الصورة.';
  END IF;

  -- 7. All validations succeeded: activate transaction-scoped internal flags & credit expired pending proofs safely
  PERFORM set_config('testhub.internal_call', 'on', true);
  PERFORM set_config('testhub.internal_proof_rpc', 'on', true);
  PERFORM public.credit_expired_pending_group_proofs_atomic(p_group_id);

  SELECT COALESCE(NULLIF(trim(u.name), ''), 'مطور TestHub')
  INTO v_tester_name
  FROM public.users u
  WHERE u.id = v_caller;

  -- Lock any existing daily proof record for (group, tester, app, today) to prevent race conditions
  SELECT * INTO v_existing
  FROM public.group_daily_proofs p
  WHERE p.group_id = p_group_id
    AND p.tester_uid = v_caller
    AND p.app_id = p_app_id
    AND p.proof_date = v_today
  FOR UPDATE;

  IF NOT FOUND THEN
    INSERT INTO public.group_daily_proofs (
      group_id, tester_uid, app_owner_uid, app_id, proof_date,
      storage_path, public_url, file_hash, tester_note,
      verification_status, submitted_at, day_deadline_at, attempts_count
    )
    VALUES (
      p_group_id, v_caller, v_app.owner_uid, p_app_id, v_today,
      v_clean_path, NULL, v_clean_hash, v_clean_note,
      'pending', v_now, v_deadline, 1
    )
    RETURNING * INTO v_existing;

    v_proof_id := v_existing.id;
    v_next_attempt := 1;
  ELSE
    -- Allow re-upload ONLY when previous attempt was rejected
    IF v_existing.verification_status IN ('verified', 'credited_pending') THEN
      RAISE EXCEPTION 'تم اعتماد إنجاز اختبار هذا التطبيق اليوم مسبقاً ولا يمكن تكراره.';
    ELSIF v_existing.verification_status = 'pending' THEN
      RAISE EXCEPTION 'يوجد إثبات بانتظار المراجعة لهذا التطبيق اليوم بالفعل.';
    END IF;

    -- Previous attempt is 'rejected': preserve old attempt in group_daily_proof_attempts and add a new attempt
    PERFORM set_config('testhub.internal_proof_resubmit', 'on', true);

    SELECT COALESCE(MAX(a.attempt_number), v_existing.attempts_count, 0) + 1
    INTO v_next_attempt
    FROM public.group_daily_proof_attempts a
    WHERE a.proof_id = v_existing.id;

    UPDATE public.group_daily_proofs
    SET storage_path = v_clean_path,
        public_url = NULL,
        file_hash = v_clean_hash,
        tester_note = v_clean_note,
        verification_status = 'pending',
        rejection_reason = NULL,
        reviewed_at = NULL,
        reviewed_by = NULL,
        submitted_at = v_now,
        attempts_count = v_next_attempt
    WHERE id = v_existing.id
    RETURNING * INTO v_existing;

    v_proof_id := v_existing.id;
  END IF;

  INSERT INTO public.group_daily_proof_attempts (
    proof_id, group_id, tester_uid, app_owner_uid, app_id, proof_date,
    attempt_number, storage_path, file_hash, tester_note, status, submitted_at
  )
  VALUES (
    v_proof_id, p_group_id, v_caller, v_app.owner_uid, p_app_id, v_today,
    v_next_attempt, v_clean_path, v_clean_hash, v_clean_note, 'pending', v_now
  )
  RETURNING * INTO v_attempt;

  PERFORM set_config('testhub.internal_proof_resubmit', 'off', true);
  UPDATE public.group_daily_proofs
  SET current_attempt_id = v_attempt.id
  WHERE id = v_proof_id
  RETURNING * INTO v_existing;

  PERFORM set_config('testhub.internal_proof_rpc', 'off', true);

  -- Notify app owner (deduplicated per proof attempt id)
  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_proof_' || replace(v_attempt.id::text, '-', ''),
    v_app.owner_uid,
    CASE WHEN v_next_attempt > 1 THEN 'إعادة رفع إثبات اختبار للمراجعة 🔁' ELSE 'إثبات اختبار يومي جديد للمراجعة 📸' END,
    format('أرسل %s إثبات اختبار تطبيق (%s) — المحاولة رقم %s. يرجى مراجعته وقبوله أو توضيح سبب الرفض.', v_tester_name, v_app.app_name, v_next_attempt),
    'info',
    false,
    v_now
  )
  ON CONFLICT (id) DO NOTHING;

  RETURN jsonb_build_object(
    'proof', to_jsonb(v_existing),
    'attempt', to_jsonb(v_attempt)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.submit_group_daily_proof_atomic(uuid, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_group_daily_proof_atomic(uuid, text, text, text, text) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
