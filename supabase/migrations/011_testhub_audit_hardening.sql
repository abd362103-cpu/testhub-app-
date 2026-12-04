-- ============================================================================
-- TestHub Migration 011: Comprehensive Audit Security & Workflow Hardening
-- ============================================================================
-- Additive, non-destructive & idempotent migration:
-- 1. Hardens SECURITY DEFINER helper functions (is_app_admin, is_user_active_account)
--    with explicit search_path = public, pg_temp.
-- 2. Replaces overly permissive notifications INSERT RLS policy so clients can
--    only insert notifications for themselves or when authenticated as app admin
--    (cross-user proof/chat notifications are inserted by SECURITY DEFINER RPCs).
-- 3. Hardens submit_group_daily_proof_atomic to:
--    - Enforce active 14-day window (ends_at IS NULL OR now() < ends_at).
--    - Require Google Group join + Web Opt-in completion before proof submission.
-- ============================================================================

-- 1. Harden SECURITY DEFINER helper functions search_path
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
      AND u.is_admin = true
  );
$$;

CREATE OR REPLACE FUNCTION public.is_user_active_account()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.firebase_uid() IS NOT NULL
    AND NOT EXISTS (
      SELECT 1
      FROM public.users u
      WHERE u.id = public.firebase_uid()
        AND (u.is_banned = true OR u.is_restricted = true)
    );
$$;

-- 2. Restrict direct client notification inserts to self or admin
DROP POLICY IF EXISTS notifications_insert_authenticated ON public.notifications;
DROP POLICY IF EXISTS notifications_insert_self_or_admin ON public.notifications;
CREATE POLICY notifications_insert_self_or_admin ON public.notifications
  FOR INSERT
  WITH CHECK (
    user_id = public.firebase_uid() OR public.is_app_admin()
  );

-- 3. Harden Atomic Daily Proof Submission (14-day window + prerequisites enforcement)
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

  IF NOT FOUND
     OR v_group.status <> 'active'
     OR (v_group.ends_at IS NOT NULL AND v_now >= v_group.ends_at)
     OR NOT public.is_group_before_cleanup(p_group_id) THEN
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

NOTIFY pgrst, 'reload schema';
