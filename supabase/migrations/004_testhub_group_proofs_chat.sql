-- ============================================================================
-- TestHub Group Daily Proofs, Review, Timeout Credit & Private Chat Migration
-- Date: 2026-11-17
-- Additive, Non-Destructive & Idempotent on top of Phase 1 Schema
-- ============================================================================

-- ============================================================================
-- SECTION 1: Non-Destructive Extensions to public.group_daily_proofs
-- ============================================================================

ALTER TABLE public.group_daily_proofs
  ADD COLUMN IF NOT EXISTS tester_note text,
  ADD COLUMN IF NOT EXISTS submitted_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS reviewed_at timestamptz,
  ADD COLUMN IF NOT EXISTS reviewed_by text,
  ADD COLUMN IF NOT EXISTS attempts_count integer NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS current_attempt_id uuid,
  ADD COLUMN IF NOT EXISTS day_deadline_at timestamptz NOT NULL DEFAULT (
    (date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC') + interval '1 day'
  ),
  ADD COLUMN IF NOT EXISTS credited_at timestamptz,
  ADD COLUMN IF NOT EXISTS late_review_status text,
  ADD COLUMN IF NOT EXISTS late_review_reason text,
  ADD COLUMN IF NOT EXISTS late_reviewed_at timestamptz,
  ADD COLUMN IF NOT EXISTS late_reviewed_by text;

ALTER TABLE public.group_daily_proofs
  DROP CONSTRAINT IF EXISTS chk_group_daily_proofs_status;

ALTER TABLE public.group_daily_proofs
  ADD CONSTRAINT chk_group_daily_proofs_status
  CHECK (verification_status IN ('pending', 'verified', 'rejected', 'credited_pending'));

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'chk_group_daily_proofs_late_review_status'
  ) THEN
    ALTER TABLE public.group_daily_proofs
      ADD CONSTRAINT chk_group_daily_proofs_late_review_status
      CHECK (late_review_status IS NULL OR late_review_status IN ('accepted', 'rejected'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'chk_group_daily_proofs_attempts_positive'
  ) THEN
    ALTER TABLE public.group_daily_proofs
      ADD CONSTRAINT chk_group_daily_proofs_attempts_positive
      CHECK (attempts_count >= 1);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_group_daily_proofs_pending_deadline
  ON public.group_daily_proofs (day_deadline_at)
  WHERE verification_status = 'pending';

CREATE INDEX IF NOT EXISTS idx_group_daily_proofs_group_date_status
  ON public.group_daily_proofs (group_id, proof_date, verification_status);

-- ============================================================================
-- SECTION 2: Proof Attempt History Table (public.group_daily_proof_attempts)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.group_daily_proof_attempts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  proof_id uuid NOT NULL REFERENCES public.group_daily_proofs(id) ON DELETE CASCADE,
  group_id uuid NOT NULL REFERENCES public.test_groups(id) ON DELETE CASCADE,
  tester_uid text NOT NULL,
  app_owner_uid text NOT NULL,
  app_id text NOT NULL,
  proof_date date NOT NULL,
  attempt_number integer NOT NULL CHECK (attempt_number >= 1),
  storage_path text NOT NULL,
  file_hash text NOT NULL,
  tester_note text,
  status text NOT NULL DEFAULT 'pending',
  submitted_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  reviewed_by text,
  rejection_reason text,
  credited_at timestamptz,
  late_review_status text,
  late_review_reason text,
  late_reviewed_at timestamptz,
  late_reviewed_by text,
  created_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT chk_group_proof_attempts_no_self
    CHECK (tester_uid <> app_owner_uid),
  CONSTRAINT chk_group_proof_attempts_storage_real
    CHECK (
      char_length(trim(storage_path)) >= 10
      AND storage_path !~* '^data:'
      AND storage_path !~* '^blob:'
      AND storage_path !~* '^https?://'
      AND storage_path !~ '\.\.'
    ),
  CONSTRAINT chk_group_proof_attempts_hash_sha256
    CHECK (file_hash ~ '^[a-fA-F0-9]{64}$'),
  CONSTRAINT chk_group_proof_attempts_status
    CHECK (status IN ('pending', 'verified', 'rejected', 'credited_pending')),
  CONSTRAINT chk_group_proof_attempts_late_status
    CHECK (late_review_status IS NULL OR late_review_status IN ('accepted', 'rejected')),
  CONSTRAINT uq_group_daily_proof_attempts_num
    UNIQUE (proof_id, attempt_number)
);

CREATE INDEX IF NOT EXISTS idx_group_proof_attempts_proof_id
  ON public.group_daily_proof_attempts (proof_id, attempt_number DESC);
CREATE INDEX IF NOT EXISTS idx_group_proof_attempts_tester
  ON public.group_daily_proof_attempts (group_id, tester_uid, proof_date);
CREATE INDEX IF NOT EXISTS idx_group_proof_attempts_owner
  ON public.group_daily_proof_attempts (group_id, app_owner_uid, status);

-- Backfill initial attempt rows safely for any pre-existing group_daily_proofs
INSERT INTO public.group_daily_proof_attempts (
  proof_id, group_id, tester_uid, app_owner_uid, app_id, proof_date,
  attempt_number, storage_path, file_hash, tester_note, status,
  submitted_at, reviewed_at, reviewed_by, rejection_reason, credited_at, created_at
)
SELECT
  p.id, p.group_id, p.tester_uid, p.app_owner_uid, p.app_id, p.proof_date,
  1, p.storage_path, p.file_hash, p.tester_note, p.verification_status,
  COALESCE(p.submitted_at, p.created_at), p.reviewed_at, p.reviewed_by, p.rejection_reason, p.credited_at, p.created_at
FROM public.group_daily_proofs p
WHERE NOT EXISTS (
  SELECT 1 FROM public.group_daily_proof_attempts a WHERE a.proof_id = p.id
);

-- ============================================================================
-- SECTION 3: Private Pairwise Group Chat (public.group_private_messages)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.group_private_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  group_id uuid NOT NULL REFERENCES public.test_groups(id) ON DELETE CASCADE,
  app_id text NOT NULL,
  tester_uid text NOT NULL,
  app_owner_uid text NOT NULL,
  sender_uid text NOT NULL,
  sender_name text NOT NULL DEFAULT 'مطور',
  sender_avatar text NOT NULL DEFAULT '',
  message_text text NOT NULL DEFAULT '',
  attachment_storage_path text,
  created_at timestamptz NOT NULL DEFAULT now(),
  read_at timestamptz,

  CONSTRAINT chk_group_private_messages_distinct_pair
    CHECK (tester_uid <> app_owner_uid),
  CONSTRAINT chk_group_private_messages_valid_sender
    CHECK (sender_uid = tester_uid OR sender_uid = app_owner_uid),
  CONSTRAINT chk_group_private_messages_non_empty
    CHECK (
      char_length(trim(message_text)) > 0
      OR attachment_storage_path IS NOT NULL
    ),
  CONSTRAINT chk_group_private_messages_attachment_real
    CHECK (
      attachment_storage_path IS NULL
      OR (
        char_length(trim(attachment_storage_path)) >= 10
        AND attachment_storage_path !~* '^data:'
        AND attachment_storage_path !~* '^blob:'
        AND attachment_storage_path !~* '^https?://'
        AND attachment_storage_path !~ '\.\.'
      )
    ),
  CONSTRAINT fk_group_private_messages_tester_member
    FOREIGN KEY (group_id, tester_uid) REFERENCES public.group_members(group_id, firebase_uid) ON DELETE CASCADE,
  CONSTRAINT fk_group_private_messages_owner_member
    FOREIGN KEY (group_id, app_owner_uid) REFERENCES public.group_members(group_id, firebase_uid) ON DELETE CASCADE,
  CONSTRAINT fk_group_private_messages_app_member
    FOREIGN KEY (group_id, app_id) REFERENCES public.group_members(group_id, app_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_group_private_messages_thread
  ON public.group_private_messages (group_id, app_id, tester_uid, created_at ASC);
CREATE INDEX IF NOT EXISTS idx_group_private_messages_participants
  ON public.group_private_messages (group_id, tester_uid, app_owner_uid);
CREATE INDEX IF NOT EXISTS idx_group_private_messages_unread
  ON public.group_private_messages (group_id, app_id, tester_uid, sender_uid)
  WHERE read_at IS NULL;

-- ============================================================================
-- SECTION 4: Updated Proof Guard Trigger (Supports Server Resubmit & Credited Lock)
-- ============================================================================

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

    IF COALESCE(current_setting('testhub.internal_proof_verify', true), '') <> 'on' THEN
      IF NEW.verification_status IS DISTINCT FROM 'pending'
         OR NEW.verified_at IS NOT NULL
         OR NEW.rejection_reason IS NOT NULL
         OR NEW.credited_at IS NOT NULL THEN
        RAISE EXCEPTION 'Forbidden: new proof records cannot be pre-verified or credited by client';
      END IF;
    END IF;

    NEW.proof_date := COALESCE(NEW.proof_date, (now() AT TIME ZONE 'UTC')::date);
    NEW.submitted_at := COALESCE(NEW.submitted_at, now());
    NEW.day_deadline_at := COALESCE(
      NEW.day_deadline_at,
      ((NEW.proof_date + 1)::timestamp AT TIME ZONE 'UTC')
    );

  ELSIF TG_OP = 'UPDATE' THEN
    -- Identity columns are strictly immutable
    IF NEW.group_id IS DISTINCT FROM OLD.group_id
       OR NEW.tester_uid IS DISTINCT FROM OLD.tester_uid
       OR NEW.app_owner_uid IS DISTINCT FROM OLD.app_owner_uid
       OR NEW.app_id IS DISTINCT FROM OLD.app_id
       OR NEW.proof_date IS DISTINCT FROM OLD.proof_date THEN
      RAISE EXCEPTION 'Immutable proof identity fields cannot be modified';
    END IF;

    -- Once credited_pending, it can NEVER be rejected or reverted!
    IF OLD.verification_status = 'credited_pending' THEN
      IF NEW.verification_status IN ('rejected', 'pending') THEN
        RAISE EXCEPTION 'Forbidden: credited pending proof cannot be revoked or rejected';
      END IF;
      IF NEW.credited_at IS DISTINCT FROM OLD.credited_at THEN
        RAISE EXCEPTION 'Immutable credited_at timestamp cannot be changed';
      END IF;
    END IF;

    -- Storage path & file hash can ONLY be updated by trusted server resubmit flow when OLD was 'rejected'
    IF NEW.storage_path IS DISTINCT FROM OLD.storage_path
       OR NEW.file_hash IS DISTINCT FROM OLD.file_hash THEN
      IF COALESCE(current_setting('testhub.internal_proof_resubmit', true), '') <> 'on'
         OR OLD.verification_status <> 'rejected' THEN
        RAISE EXCEPTION 'Forbidden: proof image can only be replaced via server re-upload after rejection';
      END IF;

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

    -- Status transitions require server verification/credit/resubmit flags or admin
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

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

-- ============================================================================
-- SECTION 5: Server-Time, Task Step, Proof Submit/Review & Credit RPCs
-- ============================================================================

-- 5.1 Authoritative Server UTC Day & Group Day Calculator
CREATE OR REPLACE FUNCTION public.get_server_test_day_info(p_group_id uuid DEFAULT NULL)
RETURNS TABLE (
  server_now timestamptz,
  server_date date,
  day_ends_at timestamptz,
  group_day_number integer
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_now timestamptz := now();
  v_date date := (v_now AT TIME ZONE 'UTC')::date;
  v_ends timestamptz := ((v_date + 1)::timestamp AT TIME ZONE 'UTC');
  v_group_day integer := 1;
  v_started timestamptz;
BEGIN
  IF p_group_id IS NOT NULL THEN
    SELECT COALESCE(g.started_at, g.activated_at) INTO v_started
    FROM public.test_groups g
    WHERE g.id = p_group_id;

    IF v_started IS NOT NULL THEN
      v_group_day := LEAST(14, GREATEST(1, FLOOR(EXTRACT(EPOCH FROM (v_now - v_started)) / 86400)::integer + 1));
    END IF;
  END IF;

  RETURN QUERY SELECT v_now, v_date, v_ends, v_group_day;
END;
$$;

-- 5.2 Record Mandatory Non-Download Task Step (Google Group or Web Opt-In ONLY)
CREATE OR REPLACE FUNCTION public.record_group_task_step_atomic(
  p_group_id uuid,
  p_app_id text,
  p_step text
)
RETURNS public.group_app_tasks
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_task public.group_app_tasks%ROWTYPE;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account restricted or banned';
  END IF;

  IF NOT public.is_group_member(p_group_id, v_caller) OR NOT public.is_group_active(p_group_id) THEN
    RAISE EXCEPTION 'Forbidden: caller is not an active member of this group';
  END IF;

  IF p_step NOT IN ('google_group', 'web_opt_in') THEN
    RAISE EXCEPTION 'Invalid step: Play Store download cannot be self-verified by clicking a link';
  END IF;

  SELECT * INTO v_task
  FROM public.group_app_tasks t
  WHERE t.group_id = p_group_id
    AND t.tester_uid = v_caller
    AND t.app_id = p_app_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Task assignment not found for this app in the group';
  END IF;

  UPDATE public.group_app_tasks
  SET google_group_joined = CASE WHEN p_step = 'google_group' THEN true ELSE google_group_joined END,
      google_group_completed_at = CASE
        WHEN p_step = 'google_group' AND google_group_completed_at IS NULL THEN now()
        ELSE google_group_completed_at
      END,
      web_opt_in_completed = CASE WHEN p_step = 'web_opt_in' THEN true ELSE web_opt_in_completed END,
      web_opt_in_completed_at = CASE
        WHEN p_step = 'web_opt_in' AND web_opt_in_completed_at IS NULL THEN now()
        ELSE web_opt_in_completed_at
      END,
      status = CASE
        WHEN status = 'completed' THEN 'completed'
        ELSE 'in_progress'
      END
  WHERE id = v_task.id
  RETURNING * INTO v_task;

  RETURN v_task;
END;
$$;

-- 5.3 Server-Side Automatic Deadline Credit for Expired Pending Proofs
CREATE OR REPLACE FUNCTION public.credit_expired_pending_group_proofs_atomic(
  p_group_id uuid DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_now timestamptz := now();
  v_credited_count integer := 0;
  v_row record;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);
  PERFORM set_config('testhub.internal_proof_credit', 'on', true);

  FOR v_row IN
    SELECT p.id, p.group_id, p.tester_uid, p.app_owner_uid, p.app_id, p.proof_date, p.current_attempt_id
    FROM public.group_daily_proofs p
    WHERE p.verification_status = 'pending'
      AND (p_group_id IS NULL OR p.group_id = p_group_id)
      AND (p.day_deadline_at <= v_now OR p.proof_date < (v_now AT TIME ZONE 'UTC')::date)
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

    -- Notify tester once when auto-credited due to app owner non-response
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

-- 5.4 Atomic Daily Proof Submission & Re-Upload After Rejection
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
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  -- Close expired pending proofs for this group first
  PERFORM public.credit_expired_pending_group_proofs_atomic(p_group_id);

  SELECT * INTO v_group
  FROM public.test_groups
  WHERE id = p_group_id;

  IF NOT FOUND OR v_group.status <> 'active' OR NOT public.is_group_before_cleanup(p_group_id) THEN
    RAISE EXCEPTION 'المجموعة غير نشطة حالياً أو انتهت فترة الاختبار.';
  END IF;

  IF NOT public.is_group_member(p_group_id, v_caller) THEN
    RAISE EXCEPTION 'Forbidden: you are not a member of this group';
  END IF;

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

  SELECT * INTO v_task
  FROM public.group_app_tasks t
  WHERE t.group_id = p_group_id
    AND t.tester_uid = v_caller
    AND t.app_id = p_app_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'لم يتم العثور على مهمة الاختبار لهذا التطبيق في المجموعة.';
  END IF;

  -- Validate real Storage object in private bucket 'group-proofs'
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

-- 5.5 Atomic Owner Review RPC (Accept / Reject with Mandatory Reason & Late-Credit Protection)
CREATE OR REPLACE FUNCTION public.review_group_daily_proof_atomic(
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
  v_caller text := public.firebase_uid();
  v_proof public.group_daily_proofs%ROWTYPE;
  v_app public.group_apps%ROWTYPE;
  v_now timestamptz := now();
  v_clean_reason text := NULLIF(trim(COALESCE(p_rejection_reason, '')), '');
  v_decision text := lower(trim(COALESCE(p_decision, '')));
  v_owner_name text := 'صاحب التطبيق';
  v_credited_now integer := 0;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account restricted or banned';
  END IF;

  IF v_decision NOT IN ('accept', 'reject') THEN
    RAISE EXCEPTION 'Invalid review decision: must be accept or reject';
  END IF;

  IF v_decision = 'reject' AND v_clean_reason IS NULL THEN
    RAISE EXCEPTION 'سبب الرفض إلزامي ولا يمكن رفض الإثبات بدونه.';
  END IF;

  SELECT * INTO v_proof
  FROM public.group_daily_proofs p
  WHERE p.id = p_proof_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'سجل الإثبات غير موجود.';
  END IF;

  -- Strictly verify caller is the actual app owner (not tester, not another member)
  IF v_caller IS DISTINCT FROM v_proof.app_owner_uid THEN
    RAISE EXCEPTION 'Forbidden: فقط صاحب التطبيق يملك صلاحية مراجعة إثبات تطبيقه.';
  END IF;

  IF v_caller = v_proof.tester_uid THEN
    RAISE EXCEPTION 'Forbidden: لا يمكن للمختبر مراجعة أو قبول إثباته بنفسه.';
  END IF;

  IF NOT public.is_group_member(v_proof.group_id, v_caller) THEN
    RAISE EXCEPTION 'Forbidden: caller is not a member of this group';
  END IF;

  -- Protect tester before applying owner review: if day deadline already passed while pending, auto-credit first!
  IF v_proof.verification_status = 'pending'
     AND (v_proof.day_deadline_at <= v_now OR v_proof.proof_date < (v_now AT TIME ZONE 'UTC')::date) THEN
    PERFORM set_config('testhub.internal_proof_credit', 'on', true);

    UPDATE public.group_daily_proofs
    SET verification_status = 'credited_pending',
        credited_at = v_now
    WHERE id = v_proof.id
    RETURNING * INTO v_proof;

    UPDATE public.group_daily_proof_attempts
    SET status = 'credited_pending',
        credited_at = v_now
    WHERE proof_id = v_proof.id
      AND status = 'pending';

    v_credited_now := 1;
  END IF;

  SELECT * INTO v_app
  FROM public.group_apps ga
  WHERE ga.group_id = v_proof.group_id
    AND ga.app_id = v_proof.app_id;

  SELECT COALESCE(NULLIF(trim(u.name), ''), 'صاحب التطبيق')
  INTO v_owner_name
  FROM public.users u
  WHERE u.id = v_caller;

  PERFORM set_config('testhub.internal_proof_verify', 'on', true);
  PERFORM set_config('testhub.internal_task_verify', 'on', true);

  IF v_proof.verification_status = 'credited_pending' THEN
    -- Late review AFTER end-of-day credit:
    -- Late rejection MUST NOT revoke the tester's credited_pending achievement!
    IF v_decision = 'reject' THEN
      UPDATE public.group_daily_proofs
      SET late_review_status = 'rejected',
          late_review_reason = v_clean_reason,
          late_reviewed_at = v_now,
          late_reviewed_by = v_caller
      WHERE id = v_proof.id
      RETURNING * INTO v_proof;

      UPDATE public.group_daily_proof_attempts
      SET late_review_status = 'rejected',
          late_review_reason = v_clean_reason,
          late_reviewed_at = v_now,
          late_reviewed_by = v_caller
      WHERE id = v_proof.current_attempt_id;

      INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
      VALUES (
        'notif_laterej_' || replace(v_proof.id::text, '-', ''),
        v_proof.tester_uid,
        'ملاحظة متأخرة على إثبات محتسب 📝',
        format('أضاف %s ملاحظة بعد انتهاء مهلة اليوم على (%s): "%s". يبقى إنجازك محتسباً (credited_pending) ولن يُخصم منك.', v_owner_name, COALESCE(v_app.app_name, 'التطبيق'), v_clean_reason),
        'info',
        false,
        v_now
      )
      ON CONFLICT (id) DO NOTHING;
    ELSE
      UPDATE public.group_daily_proofs
      SET verification_status = 'verified',
          verified_at = v_now,
          reviewed_at = v_now,
          reviewed_by = v_caller,
          late_review_status = 'accepted',
          late_reviewed_at = v_now,
          late_reviewed_by = v_caller
      WHERE id = v_proof.id
      RETURNING * INTO v_proof;

      UPDATE public.group_daily_proof_attempts
      SET status = 'verified',
          reviewed_at = v_now,
          reviewed_by = v_caller,
          late_review_status = 'accepted',
          late_reviewed_at = v_now,
          late_reviewed_by = v_caller
      WHERE id = v_proof.current_attempt_id;

      UPDATE public.group_app_tasks
      SET app_download_verified = true,
          download_verified_at = COALESCE(download_verified_at, v_now),
          status = CASE
            WHEN google_group_joined AND web_opt_in_completed THEN 'completed'
            ELSE 'in_progress'
          END
      WHERE group_id = v_proof.group_id
        AND tester_uid = v_proof.tester_uid
        AND app_id = v_proof.app_id;
    END IF;

  ELSIF v_proof.verification_status = 'pending' THEN
    IF v_decision = 'accept' THEN
      UPDATE public.group_daily_proofs
      SET verification_status = 'verified',
          verified_at = v_now,
          reviewed_at = v_now,
          reviewed_by = v_caller,
          rejection_reason = NULL
      WHERE id = v_proof.id
      RETURNING * INTO v_proof;

      UPDATE public.group_daily_proof_attempts
      SET status = 'verified',
          reviewed_at = v_now,
          reviewed_by = v_caller,
          rejection_reason = NULL
      WHERE id = v_proof.current_attempt_id;

      UPDATE public.group_app_tasks
      SET app_download_verified = true,
          download_verified_at = COALESCE(download_verified_at, v_now),
          status = CASE
            WHEN google_group_joined AND web_opt_in_completed THEN 'completed'
            ELSE 'in_progress'
          END
      WHERE group_id = v_proof.group_id
        AND tester_uid = v_proof.tester_uid
        AND app_id = v_proof.app_id;

      INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
      VALUES (
        'notif_acc_' || replace(COALESCE(v_proof.current_attempt_id, v_proof.id)::text, '-', ''),
        v_proof.tester_uid,
        'تم قبول إثبات اختبارك بنجاح ✅',
        format('قبل %s إثباتك اليومي لتطبيق (%s) وتم احتساب الإنجاز لك.', v_owner_name, COALESCE(v_app.app_name, 'التطبيق')),
        'success',
        false,
        v_now
      )
      ON CONFLICT (id) DO NOTHING;

    ELSE
      UPDATE public.group_daily_proofs
      SET verification_status = 'rejected',
          reviewed_at = v_now,
          reviewed_by = v_caller,
          rejection_reason = v_clean_reason
      WHERE id = v_proof.id
      RETURNING * INTO v_proof;

      UPDATE public.group_daily_proof_attempts
      SET status = 'rejected',
          reviewed_at = v_now,
          reviewed_by = v_caller,
          rejection_reason = v_clean_reason
      WHERE id = v_proof.current_attempt_id;

      INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
      VALUES (
        'notif_rej_' || replace(COALESCE(v_proof.current_attempt_id, v_proof.id)::text, '-', ''),
        v_proof.tester_uid,
        'يحتاج إثبات الاختبار إلى إعادة رفع 🔁',
        format('رفض %s محاولة الإثبات لتطبيق (%s) بالسبب: "%s". يمكنك إعادة رفع صورة جديدة ولن تُخصم منك نقاط.', v_owner_name, COALESCE(v_app.app_name, 'التطبيق'), v_clean_reason),
        'warning',
        false,
        v_now
      )
      ON CONFLICT (id) DO NOTHING;
    END IF;

  ELSE
    -- Already verified or rejected
    RAISE EXCEPTION 'هذا الإثبات تمت مراجعته بالفعل (الحالة الحالية: %).', v_proof.verification_status;
  END IF;

  RETURN jsonb_build_object(
    'proof', to_jsonb(v_proof),
    'auto_credited_first', (v_credited_now > 0)
  );
END;
$$;

-- 5.6 Atomic Private Message Send & Read RPCs
CREATE OR REPLACE FUNCTION public.send_group_private_message_atomic(
  p_group_id uuid,
  p_app_id text,
  p_tester_uid text,
  p_message_text text DEFAULT '',
  p_attachment_storage_path text DEFAULT NULL
)
RETURNS public.group_private_messages
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_app public.group_apps%ROWTYPE;
  v_msg public.group_private_messages%ROWTYPE;
  v_clean_text text := trim(COALESCE(p_message_text, ''));
  v_clean_attach text := NULLIF(regexp_replace(trim(COALESCE(p_attachment_storage_path, '')), '^chat-uploads/', ''), '');
  v_sender_name text := 'مطور';
  v_sender_avatar text := '';
  v_recipient_uid text;
  v_now timestamptz := now();
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account restricted or banned';
  END IF;

  IF NOT public.is_group_member(p_group_id, v_caller) OR NOT public.is_group_active(p_group_id) THEN
    RAISE EXCEPTION 'Forbidden: caller must be an active member of this group';
  END IF;

  SELECT * INTO v_app
  FROM public.group_apps ga
  WHERE ga.group_id = p_group_id
    AND ga.app_id = p_app_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Forbidden: application not found in group';
  END IF;

  -- Strictly ONLY the tester or the app owner may send in this private thread
  IF v_caller IS DISTINCT FROM p_tester_uid AND v_caller IS DISTINCT FROM v_app.owner_uid THEN
    RAISE EXCEPTION 'Forbidden: only the tester and app owner can participate in this private chat';
  END IF;

  IF p_tester_uid = v_app.owner_uid THEN
    RAISE EXCEPTION 'Invalid chat thread: app owner cannot be the tester of own app';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.group_members gm
    WHERE gm.group_id = p_group_id
      AND gm.firebase_uid = p_tester_uid
  ) THEN
    RAISE EXCEPTION 'Forbidden: tester is not a member of this group';
  END IF;

  IF v_clean_text = '' AND v_clean_attach IS NULL THEN
    RAISE EXCEPTION 'لا يمكن إرسال رسالة فارغة.';
  END IF;

  IF v_clean_attach IS NOT NULL THEN
    IF v_clean_attach ~* '^data:' OR v_clean_attach ~* '^blob:' OR v_clean_attach ~* '^https?://' OR v_clean_attach ~ '\.\.' THEN
      RAISE EXCEPTION 'مسار مرفق المحادثة غير صالح.';
    END IF;
    IF split_part(v_clean_attach, '/', 1) <> v_caller THEN
      RAISE EXCEPTION 'Forbidden: chat attachment path must belong to sender folder';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM storage.objects o
      WHERE o.bucket_id = 'chat-uploads'
        AND o.name = v_clean_attach
    ) THEN
      RAISE EXCEPTION 'مرفق الصورة غير موجود في حاوية المحادثات الخاصة.';
    END IF;
  END IF;

  SELECT
    COALESCE(NULLIF(trim(u.name), ''), 'مطور'),
    COALESCE(u.avatar_url, '')
  INTO v_sender_name, v_sender_avatar
  FROM public.users u
  WHERE u.id = v_caller;

  INSERT INTO public.group_private_messages (
    group_id, app_id, tester_uid, app_owner_uid,
    sender_uid, sender_name, sender_avatar,
    message_text, attachment_storage_path, created_at
  )
  VALUES (
    p_group_id, p_app_id, p_tester_uid, v_app.owner_uid,
    v_caller, v_sender_name, v_sender_avatar,
    v_clean_text, v_clean_attach, v_now
  )
  RETURNING * INTO v_msg;

  v_recipient_uid := CASE WHEN v_caller = p_tester_uid THEN v_app.owner_uid ELSE p_tester_uid END;

  INSERT INTO public.notifications (id, user_id, title, body, type, is_read, created_at)
  VALUES (
    'notif_gchat_' || replace(v_msg.id::text, '-', ''),
    v_recipient_uid,
    format('رسالة خاصة جديدة — %s 💬', v_app.app_name),
    CASE
      WHEN v_clean_text <> '' THEN format('%s: %s', v_sender_name, left(v_clean_text, 100))
      ELSE format('أرسل %s صورة مرفقة في المحادثة الخاصة.', v_sender_name)
    END,
    'info',
    false,
    v_now
  )
  ON CONFLICT (id) DO NOTHING;

  RETURN v_msg;
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_group_private_messages_read_atomic(
  p_group_id uuid,
  p_app_id text,
  p_tester_uid text
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_updated integer := 0;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  UPDATE public.group_private_messages m
  SET read_at = now()
  WHERE m.group_id = p_group_id
    AND m.app_id = p_app_id
    AND m.tester_uid = p_tester_uid
    AND (m.tester_uid = v_caller OR m.app_owner_uid = v_caller)
    AND m.sender_uid <> v_caller
    AND m.read_at IS NULL;

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated;
END;
$$;

-- 5.7 Authoritative Group Workspace State & Tester Fair Reputation Stats
CREATE OR REPLACE FUNCTION public.get_tester_group_stats(
  p_group_id uuid DEFAULT NULL,
  p_tester_uid text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_target text := COALESCE(NULLIF(trim(p_tester_uid), ''), v_caller);
  v_today date := (now() AT TIME ZONE 'UTC')::date;
  v_verified_total integer := 0;
  v_credited_total integer := 0;
  v_rejected_attempts integer := 0;
  v_today_verified integer := 0;
  v_today_credited integer := 0;
  v_today_pending integer := 0;
  v_today_rejected integer := 0;
  v_today_completed integer := 0;
  v_today_submitted_apps integer := 0;
  v_today_not_submitted integer := 14;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  IF v_target IS DISTINCT FROM v_caller AND NOT public.is_app_admin() THEN
    -- Keep stats scoped to caller unless admin
    v_target := v_caller;
  END IF;

  SELECT
    COUNT(*) FILTER (WHERE p.verification_status = 'verified')::integer,
    COUNT(*) FILTER (WHERE p.verification_status = 'credited_pending')::integer,
    COUNT(DISTINCT p.app_id) FILTER (WHERE p.proof_date = v_today AND p.verification_status = 'verified')::integer,
    COUNT(DISTINCT p.app_id) FILTER (WHERE p.proof_date = v_today AND p.verification_status = 'credited_pending')::integer,
    COUNT(DISTINCT p.app_id) FILTER (WHERE p.proof_date = v_today AND p.verification_status = 'pending')::integer,
    COUNT(DISTINCT p.app_id) FILTER (WHERE p.proof_date = v_today AND p.verification_status = 'rejected')::integer,
    LEAST(14, COUNT(DISTINCT p.app_id) FILTER (WHERE p.proof_date = v_today AND p.verification_status IN ('verified', 'credited_pending')))::integer,
    LEAST(14, COUNT(DISTINCT p.app_id) FILTER (WHERE p.proof_date = v_today))::integer
  INTO
    v_verified_total,
    v_credited_total,
    v_today_verified,
    v_today_credited,
    v_today_pending,
    v_today_rejected,
    v_today_completed,
    v_today_submitted_apps
  FROM public.group_daily_proofs p
  WHERE p.tester_uid = v_target
    AND p.tester_uid <> p.app_owner_uid
    AND (p_group_id IS NULL OR p.group_id = p_group_id);

  SELECT COUNT(*)::integer
  INTO v_rejected_attempts
  FROM public.group_daily_proof_attempts a
  WHERE a.tester_uid = v_target
    AND a.status = 'rejected'
    AND (p_group_id IS NULL OR a.group_id = p_group_id);

  IF p_group_id IS NOT NULL THEN
    SELECT GREATEST(0, COUNT(*)::integer - v_today_submitted_apps)
    INTO v_today_not_submitted
    FROM public.group_app_tasks t
    WHERE t.group_id = p_group_id
      AND t.tester_uid = v_target
      AND t.tester_uid <> t.app_owner_uid;
  ELSE
    v_today_not_submitted := GREATEST(0, 14 - v_today_submitted_apps);
  END IF;

  RETURN jsonb_build_object(
    'verified_count', v_verified_total,
    'credited_pending_count', v_credited_total,
    'rejected_attempts_count', v_rejected_attempts,
    'today_not_submitted_count', v_today_not_submitted,
    'today_completed_count', v_today_completed,
    'today_target_count', 14,
    'today_is_complete', (v_today_completed >= 14),
    'today_verified_count', v_today_verified,
    'today_credited_pending_count', v_today_credited,
    'today_pending_count', v_today_pending,
    'today_rejected_count', v_today_rejected
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_group_workspace_state(p_group_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_group public.test_groups%ROWTYPE;
  v_day_info record;
  v_apps jsonb := '[]'::jsonb;
  v_tasks jsonb := '[]'::jsonb;
  v_my_proofs jsonb := '[]'::jsonb;
  v_incoming_proofs jsonb := '[]'::jsonb;
  v_unread_chat jsonb := '[]'::jsonb;
  v_stats jsonb;
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Firebase authentication required';
  END IF;

  IF NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: account is restricted or banned';
  END IF;

  IF p_group_id IS NULL OR NOT public.is_group_member(p_group_id, v_caller) THEN
    RAISE EXCEPTION 'Forbidden: access to requested group is denied';
  END IF;

  -- Authoritative server-side end-of-day credit check on every load/refresh
  PERFORM public.credit_expired_pending_group_proofs_atomic(p_group_id);

  SELECT * INTO v_group
  FROM public.test_groups g
  WHERE g.id = p_group_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Forbidden: access denied';
  END IF;

  SELECT * INTO v_day_info
  FROM public.get_server_test_day_info(p_group_id);

  IF v_group.status IN ('active', 'completed') THEN
    SELECT COALESCE(jsonb_agg(
      jsonb_build_object(
        'app_id', ga.app_id,
        'owner_uid', ga.owner_uid,
        'owner_name', COALESCE(NULLIF(trim(u.name), ''), 'مطور'),
        'owner_avatar', COALESCE(u.avatar_url, ''),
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
    LEFT JOIN public.users u ON u.id = ga.owner_uid
    WHERE ga.group_id = p_group_id;
  ELSE
    SELECT COALESCE(jsonb_agg(
      jsonb_build_object(
        'app_id', ga.app_id,
        'owner_uid', ga.owner_uid,
        'owner_name', COALESCE(NULLIF(trim(u.name), ''), 'مطور'),
        'owner_avatar', COALESCE(u.avatar_url, ''),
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
    LEFT JOIN public.users u ON u.id = ga.owner_uid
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
      'group_id', p.group_id,
      'app_id', p.app_id,
      'tester_uid', p.tester_uid,
      'app_owner_uid', p.app_owner_uid,
      'proof_date', p.proof_date,
      'storage_path', p.storage_path,
      'file_hash', p.file_hash,
      'tester_note', p.tester_note,
      'verification_status', p.verification_status,
      'submitted_at', p.submitted_at,
      'verified_at', p.verified_at,
      'reviewed_at', p.reviewed_at,
      'reviewed_by', p.reviewed_by,
      'rejection_reason', p.rejection_reason,
      'attempts_count', p.attempts_count,
      'current_attempt_id', p.current_attempt_id,
      'day_deadline_at', p.day_deadline_at,
      'credited_at', p.credited_at,
      'late_review_status', p.late_review_status,
      'late_review_reason', p.late_review_reason,
      'late_reviewed_at', p.late_reviewed_at,
      'attempts', COALESCE((
        SELECT jsonb_agg(
          jsonb_build_object(
            'id', a.id,
            'attempt_number', a.attempt_number,
            'storage_path', a.storage_path,
            'file_hash', a.file_hash,
            'tester_note', a.tester_note,
            'status', a.status,
            'submitted_at', a.submitted_at,
            'reviewed_at', a.reviewed_at,
            'rejection_reason', a.rejection_reason,
            'credited_at', a.credited_at,
            'late_review_status', a.late_review_status,
            'late_review_reason', a.late_review_reason
          ) ORDER BY a.attempt_number DESC
        )
        FROM public.group_daily_proof_attempts a
        WHERE a.proof_id = p.id
      ), '[]'::jsonb)
    ) ORDER BY p.proof_date DESC, p.submitted_at DESC
  ), '[]'::jsonb)
  INTO v_my_proofs
  FROM public.group_daily_proofs p
  WHERE p.group_id = p_group_id
    AND p.tester_uid = v_caller;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', p.id,
      'group_id', p.group_id,
      'app_id', p.app_id,
      'tester_uid', p.tester_uid,
      'tester_name', COALESCE(NULLIF(trim(u.name), ''), 'مطور'),
      'tester_avatar', COALESCE(u.avatar_url, ''),
      'app_owner_uid', p.app_owner_uid,
      'proof_date', p.proof_date,
      'storage_path', p.storage_path,
      'file_hash', p.file_hash,
      'tester_note', p.tester_note,
      'verification_status', p.verification_status,
      'submitted_at', p.submitted_at,
      'verified_at', p.verified_at,
      'reviewed_at', p.reviewed_at,
      'reviewed_by', p.reviewed_by,
      'rejection_reason', p.rejection_reason,
      'attempts_count', p.attempts_count,
      'current_attempt_id', p.current_attempt_id,
      'day_deadline_at', p.day_deadline_at,
      'credited_at', p.credited_at,
      'late_review_status', p.late_review_status,
      'late_review_reason', p.late_review_reason,
      'late_reviewed_at', p.late_reviewed_at,
      'attempts', COALESCE((
        SELECT jsonb_agg(
          jsonb_build_object(
            'id', a.id,
            'attempt_number', a.attempt_number,
            'storage_path', a.storage_path,
            'file_hash', a.file_hash,
            'tester_note', a.tester_note,
            'status', a.status,
            'submitted_at', a.submitted_at,
            'reviewed_at', a.reviewed_at,
            'rejection_reason', a.rejection_reason,
            'credited_at', a.credited_at,
            'late_review_status', a.late_review_status,
            'late_review_reason', a.late_review_reason
          ) ORDER BY a.attempt_number DESC
        )
        FROM public.group_daily_proof_attempts a
        WHERE a.proof_id = p.id
      ), '[]'::jsonb)
    ) ORDER BY
      CASE WHEN p.verification_status = 'pending' THEN 0 ELSE 1 END,
      p.proof_date DESC,
      p.submitted_at DESC
  ), '[]'::jsonb)
  INTO v_incoming_proofs
  FROM public.group_daily_proofs p
  LEFT JOIN public.users u ON u.id = p.tester_uid
  WHERE p.group_id = p_group_id
    AND p.app_owner_uid = v_caller;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'app_id', sub.app_id,
      'tester_uid', sub.tester_uid,
      'unread_count', sub.cnt
    )
  ), '[]'::jsonb)
  INTO v_unread_chat
  FROM (
    SELECT m.app_id, m.tester_uid, COUNT(*)::integer AS cnt
    FROM public.group_private_messages m
    WHERE m.group_id = p_group_id
      AND (m.tester_uid = v_caller OR m.app_owner_uid = v_caller)
      AND m.sender_uid <> v_caller
      AND m.read_at IS NULL
    GROUP BY m.app_id, m.tester_uid
  ) sub;

  v_stats := public.get_tester_group_stats(p_group_id, v_caller);

  RETURN jsonb_build_object(
    'server_now', v_day_info.server_now,
    'server_date', v_day_info.server_date,
    'day_ends_at', v_day_info.day_ends_at,
    'group_day_number', v_day_info.group_day_number,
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
    'links_unlocked', (v_group.status IN ('active', 'completed')),
    'apps', v_apps,
    'tasks', v_tasks,
    'my_proofs', v_my_proofs,
    'incoming_proofs', v_incoming_proofs,
    'unread_chat', v_unread_chat,
    'stats', v_stats
  );
END;
$$;

-- ============================================================================
-- SECTION 6: RLS Policies for Attempts, Private Chat & Private Storage
-- ============================================================================

ALTER TABLE public.group_daily_proof_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.group_private_messages ENABLE ROW LEVEL SECURITY;

DO $$
DECLARE
  pol record;
BEGIN
  FOR pol IN
    SELECT schemaname, tablename, policyname
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN ('group_daily_proof_attempts', 'group_private_messages')
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON %I.%I', pol.policyname, pol.schemaname, pol.tablename);
  END LOOP;
END $$;

-- 6.1 group_daily_proof_attempts RLS: Tester & App Owner in same group (no direct writes)
CREATE POLICY group_proof_attempts_select_authorized ON public.group_daily_proof_attempts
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

-- 6.2 group_private_messages RLS: STRICTLY ONLY the tester and app owner (ZERO third-party access!)
CREATE POLICY group_private_messages_select_pair_only ON public.group_private_messages
  FOR SELECT USING (
    public.firebase_uid() IS NOT NULL
    AND public.is_group_member(group_id, public.firebase_uid())
    AND (
      tester_uid = public.firebase_uid()
      OR app_owner_uid = public.firebase_uid()
    )
  );

CREATE POLICY group_private_messages_insert_pair_only ON public.group_private_messages
  FOR INSERT WITH CHECK (
    public.firebase_uid() IS NOT NULL
    AND public.is_user_active_account()
    AND sender_uid = public.firebase_uid()
    AND tester_uid <> app_owner_uid
    AND (sender_uid = tester_uid OR sender_uid = app_owner_uid)
    AND public.is_group_member(group_id, public.firebase_uid())
    AND public.is_group_active(group_id)
  );

CREATE POLICY group_private_messages_update_read_recipient_only ON public.group_private_messages
  FOR UPDATE USING (
    public.firebase_uid() IS NOT NULL
    AND public.is_group_member(group_id, public.firebase_uid())
    AND (tester_uid = public.firebase_uid() OR app_owner_uid = public.firebase_uid())
    AND sender_uid <> public.firebase_uid()
  )
  WITH CHECK (
    public.firebase_uid() IS NOT NULL
    AND (tester_uid = public.firebase_uid() OR app_owner_uid = public.firebase_uid())
    AND sender_uid <> public.firebase_uid()
  );

-- 6.3 Harden chat-uploads Storage Bucket to Private + Pairwise RLS Isolation
UPDATE storage.buckets
SET public = false,
    file_size_limit = 5242880,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp']
WHERE id = 'chat-uploads';

UPDATE storage.buckets
SET allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp']
WHERE id = 'public-assets';

CREATE OR REPLACE FUNCTION public.can_read_chat_upload_object(p_object_name text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.firebase_uid() IS NOT NULL
    AND (
      (storage.foldername(p_object_name))[1] = public.firebase_uid()
      OR EXISTS (
        SELECT 1
        FROM public.group_private_messages m
        WHERE m.attachment_storage_path IN (p_object_name, 'chat-uploads/' || p_object_name)
          AND public.is_group_member(m.group_id, public.firebase_uid())
          AND (m.tester_uid = public.firebase_uid() OR m.app_owner_uid = public.firebase_uid())
      )
      OR EXISTS (
        SELECT 1
        FROM public.shared_sessions s
        WHERE (s.dev_a_id = public.firebase_uid() OR s.dev_b_id = public.firebase_uid())
          AND (s.notes::text LIKE '%' || p_object_name || '%' OR s.session_data::text LIKE '%' || p_object_name || '%')
      )
    );
$$;

CREATE OR REPLACE FUNCTION public.can_read_group_proof_object(p_object_name text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.firebase_uid() IS NOT NULL
    AND (
      public.is_app_admin()
      OR (storage.foldername(p_object_name))[1] = public.firebase_uid()
      OR EXISTS (
        SELECT 1
        FROM public.group_daily_proofs p
        WHERE p.storage_path = p_object_name
          AND public.is_group_member(p.group_id, public.firebase_uid())
          AND (p.tester_uid = public.firebase_uid() OR p.app_owner_uid = public.firebase_uid())
      )
      OR EXISTS (
        SELECT 1
        FROM public.group_daily_proof_attempts a
        WHERE a.storage_path = p_object_name
          AND public.is_group_member(a.group_id, public.firebase_uid())
          AND (a.tester_uid = public.firebase_uid() OR a.app_owner_uid = public.firebase_uid())
      )
    );
$$;

DROP POLICY IF EXISTS "testhub_storage_public_read" ON storage.objects;
DROP POLICY IF EXISTS "testhub_chat_uploads_select_authorized" ON storage.objects;

-- Keep public-assets readable publicly, keep proofs bucket behavior for legacy cards
CREATE POLICY "testhub_storage_public_read" ON storage.objects
  FOR SELECT USING (bucket_id IN ('public-assets', 'proofs'));

-- Private chat-uploads readable ONLY by sender or the paired participant
CREATE POLICY "testhub_chat_uploads_select_authorized" ON storage.objects
  FOR SELECT USING (
    bucket_id = 'chat-uploads'
    AND public.can_read_chat_upload_object(name)
  );

-- Allow app owners and testers to also view archived rejected/historical attempt images in group-proofs
DROP POLICY IF EXISTS "testhub_group_proofs_select_authorized" ON storage.objects;
CREATE POLICY "testhub_group_proofs_select_authorized" ON storage.objects
  FOR SELECT USING (
    bucket_id = 'group-proofs'
    AND public.can_read_group_proof_object(name)
  );

-- ============================================================================
-- SECTION 7: Function & Table Privileges
-- ============================================================================

-- Ensure explicit SELECT on Phase 1 tables for RLS & client Realtime queries alongside RLS policies
GRANT SELECT ON public.test_groups, public.group_members, public.group_apps, public.group_app_tasks, public.group_daily_proofs TO anon, authenticated;

-- Table Privileges (Explicit Defense-in-Depth alongside RLS)
REVOKE ALL ON public.group_daily_proof_attempts FROM PUBLIC;
GRANT SELECT ON public.group_daily_proof_attempts TO anon, authenticated;

REVOKE ALL ON public.group_private_messages FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON public.group_private_messages TO anon, authenticated;

REVOKE ALL ON FUNCTION public.can_read_chat_upload_object(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.can_read_group_proof_object(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_server_test_day_info(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_group_task_step_atomic(uuid, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.credit_expired_pending_group_proofs_atomic(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.submit_group_daily_proof_atomic(uuid, text, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.review_group_daily_proof_atomic(uuid, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.send_group_private_message_atomic(uuid, text, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mark_group_private_messages_read_atomic(uuid, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_tester_group_stats(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_group_workspace_state(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.can_read_chat_upload_object(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.can_read_group_proof_object(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_server_test_day_info(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_group_task_step_atomic(uuid, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.credit_expired_pending_group_proofs_atomic(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_group_daily_proof_atomic(uuid, text, text, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.review_group_daily_proof_atomic(uuid, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.send_group_private_message_atomic(uuid, text, text, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_group_private_messages_read_atomic(uuid, text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_tester_group_stats(uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_group_workspace_state(uuid) TO anon, authenticated;

-- ============================================================================
-- SECTION 7.7: Safe Public Group Apps Preview RPC for Group Cards
-- Exposes safe public app preview (app_id, app_name, app_icon_url, slot order)
-- for registered apps in waiting, active, and completed groups without leaking
-- private links (Google Group URL, opt-in URL, play store URL) or tokens.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_public_group_apps_preview()
RETURNS TABLE (
  public_group_id text,
  group_id uuid,
  app_id text,
  app_name text,
  app_icon_url text,
  slot_index bigint,
  created_at timestamptz
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT
    tg.public_id AS public_group_id,
    ga.group_id,
    ga.app_id,
    COALESCE(NULLIF(trim(ga.app_name), ''), NULLIF(trim(c.app_name), ''), 'تطبيق') AS app_name,
    COALESCE(NULLIF(trim(ga.app_icon_url), ''), NULLIF(trim(c.app_icon_url), ''), '') AS app_icon_url,
    ROW_NUMBER() OVER (PARTITION BY ga.group_id ORDER BY ga.created_at ASC, ga.id ASC) - 1 AS slot_index,
    ga.created_at
  FROM public.group_apps ga
  JOIN public.test_groups tg ON tg.id = ga.group_id
  LEFT JOIN public.cards c ON c.id = ga.app_id
  WHERE tg.status IN ('waiting', 'active', 'completed')
  ORDER BY ga.group_id, ga.created_at ASC, ga.id ASC;
$$;

REVOKE ALL ON FUNCTION public.get_public_group_apps_preview() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_group_apps_preview() TO anon, authenticated;

NOTIFY pgrst, 'reload schema';

-- ============================================================================
-- SECTION 8: Realtime Publication Enrollment
-- ============================================================================

DO $$
DECLARE
  tbl text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    FOREACH tbl IN ARRAY ARRAY[
      'group_daily_proof_attempts',
      'group_private_messages'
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