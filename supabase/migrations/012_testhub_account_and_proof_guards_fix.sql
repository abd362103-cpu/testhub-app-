-- ============================================================================
-- TestHub Migration 012: Account Existence Guard & 14-Day Proof Guards Fix
-- ============================================================================
-- Additive, non-destructive & idempotent corrective migration.
-- Does NOT modify historical migrations 001..011 or delete any user data.
--
-- Fixes included:
-- 1. public.is_user_active_account():
--    Requires an existing, non-banned, non-restricted row in public.users
--    in addition to a verified Firebase UID (previously NOT EXISTS allowed
--    deleted/missing public.users records to appear active).
--    Registration and account sync on public.users remain unaffected because
--    users_select_authenticated, users_insert_self, and users_update_self_or_admin
--    do not depend on is_user_active_account().
-- 2. public.is_group_active(uuid) & public.trg_group_daily_proofs_guard():
--    Enforce the 14-day window (ends_at / started_at + 14 days) consistently
--    at helper and trigger layers as well as RPC layer.
-- 3. public.submit_group_daily_proof_atomic(...):
--    Enforces active 14-day window (ends_at + started_at fallback), enforces
--    Google Group + Web Opt-in prerequisites cleanly without blocking testers
--    who genuinely completed both steps, rejects expired-group submissions,
--    preserves rejected re-upload attempt history, and keeps pending /
--    verified / credited_pending / rejected logic intact.
-- ============================================================================

-- 1. Require valid public.users record AND not banned/restricted
CREATE OR REPLACE FUNCTION public.is_user_active_account()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.firebase_uid() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.users u
      WHERE u.id = public.firebase_uid()
        AND COALESCE(u.is_banned, false) = false
        AND COALESCE(u.is_restricted, false) = false
    );
$$;

REVOKE ALL ON FUNCTION public.is_user_active_account() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_user_active_account() TO anon, authenticated;

-- 2. Enforce 14-day ends_at window consistently in is_group_active()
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
      AND (
        CASE
          WHEN g.ends_at IS NOT NULL THEN now() < g.ends_at
          WHEN COALESCE(g.started_at, g.activated_at) IS NOT NULL THEN now() < (COALESCE(g.started_at, g.activated_at) + interval '14 days')
          ELSE true
        END
      )
  );
$$;

REVOKE ALL ON FUNCTION public.is_group_active(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_group_active(uuid) TO anon, authenticated;

-- 3. Keep proof guard trigger consistent with 14-day ends_at window on INSERT
CREATE OR REPLACE FUNCTION public.trg_group_daily_proofs_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller text := public.firebase_uid();
  v_group public.test_groups%ROWTYPE;
  v_now timestamptz := now();
  v_effective_ends_at timestamptz;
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

    v_effective_ends_at := COALESCE(
      v_group.ends_at,
      CASE
        WHEN COALESCE(v_group.started_at, v_group.activated_at) IS NOT NULL
        THEN COALESCE(v_group.started_at, v_group.activated_at) + interval '14 days'
        ELSE NULL
      END
    );

    IF NOT FOUND
       OR v_group.status <> 'active'
       OR (v_effective_ends_at IS NOT NULL AND v_now >= v_effective_ends_at)
       OR NOT public.is_group_before_cleanup(NEW.group_id) THEN
      RAISE EXCEPTION 'Daily proofs can only be submitted for active groups within the 14-day test window';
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

    NEW.proof_date := COALESCE(NEW.proof_date, (v_now AT TIME ZONE 'UTC')::date);
    NEW.submitted_at := COALESCE(NEW.submitted_at, v_now);
    NEW.day_deadline_at := COALESCE(
      NEW.day_deadline_at,
      ((NEW.proof_date + 1)::timestamp AT TIME ZONE 'UTC')
    );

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

-- 4. Atomic Daily Proof Submission (14-day window + prerequisites + rejected re-upload history)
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
  v_effective_ends_at timestamptz;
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
    RAISE EXCEPTION 'Forbidden: account is restricted, banned, or not registered';
  END IF;

  -- Close expired pending proofs for this group first (preserves credited_pending rights)
  PERFORM public.credit_expired_pending_group_proofs_atomic(p_group_id);

  SELECT * INTO v_group
  FROM public.test_groups
  WHERE id = p_group_id;

  v_effective_ends_at := COALESCE(
    v_group.ends_at,
    CASE
      WHEN COALESCE(v_group.started_at, v_group.activated_at) IS NOT NULL
      THEN COALESCE(v_group.started_at, v_group.activated_at) + interval '14 days'
      ELSE NULL
    END
  );

  IF NOT FOUND
     OR v_group.status <> 'active'
     OR (v_effective_ends_at IS NOT NULL AND v_now >= v_effective_ends_at)
     OR NOT public.is_group_before_cleanup(p_group_id) THEN
    RAISE EXCEPTION 'المجموعة غير نشطة حالياً أو انتهت فترة الاختبار (14 يوماً).';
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

  IF NOT (COALESCE(v_task.google_group_joined, false) AND COALESCE(v_task.web_opt_in_completed, false)) THEN
    RAISE EXCEPTION 'يجب إكمال خطوة الانضمام إلى مجموعة Google والموافقة على رابط اختبار الويب قبل إرسال الإثبات اليومي.';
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

REVOKE ALL ON FUNCTION public.submit_group_daily_proof_atomic(uuid, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_group_daily_proof_atomic(uuid, text, text, text, text) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
