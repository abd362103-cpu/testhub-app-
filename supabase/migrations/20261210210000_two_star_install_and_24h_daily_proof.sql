-- TestHub: two-star first installation reward and strict 24-hour daily proof interval.
-- Existing accepted proof history and already-paid balances are intentionally untouched.

ALTER TABLE public.star_system_settings
  ALTER COLUMN download_proof_reward_stars SET DEFAULT 2;
ALTER TABLE public.cards
  ALTER COLUMN reward_stars_snapshot SET DEFAULT 16,
  ALTER COLUMN download_reward_snapshot SET DEFAULT 2,
  ALTER COLUMN daily_reward_snapshot SET DEFAULT 1,
  ALTER COLUMN max_daily_days SET DEFAULT 14;
ALTER TABLE public.individual_test_tasks
  ALTER COLUMN download_reward_stars SET DEFAULT 2,
  ALTER COLUMN daily_reward_stars SET DEFAULT 1,
  ALTER COLUMN reserved_stars_total SET DEFAULT 2,
  ALTER COLUMN reserved_stars_remaining SET DEFAULT 2;

UPDATE public.star_system_settings
SET download_proof_reward_stars = 2,
    daily_proof_reward_stars = 1,
    testing_duration_days = 14,
    commitment_bonus_stars = 5,
    updated_at = now()
WHERE id = 1;

-- Snapshot columns are descriptive only; never alter wallet or ledger balances here.
UPDATE public.cards
SET reward_stars_snapshot = 16,
    download_reward_snapshot = 2,
    daily_reward_snapshot = 1,
    max_daily_days = 14,
    updated_at = now()
WHERE reward_stars_snapshot IS DISTINCT FROM 16
   OR download_reward_snapshot IS DISTINCT FROM 2
   OR daily_reward_snapshot IS DISTINCT FROM 1
   OR max_daily_days IS DISTINCT FROM 14;

-- Existing tasks that have not yet received their installation reward use the new 2-star value.
UPDATE public.individual_test_tasks
SET download_reward_stars = 2,
    daily_reward_stars = 1,
    updated_at = now()
WHERE download_proof_rewarded = false
  AND download_proof_status <> 'accepted'
  AND (download_reward_stars IS DISTINCT FROM 2 OR daily_reward_stars IS DISTINCT FROM 1);

-- Reserve two stars for new tasks: one for installation/download and one for the first test.
-- The review RPC still charges only after the owner accepts the proof.
DO $migration$
DECLARE
  v_def text;
  v_old text;
BEGIN
  SELECT pg_get_functiondef('public.start_individual_test_task_atomic(text)'::regprocedure)
  INTO v_def;

  v_old := 'v_dl_reward := 1;';
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected download reward assignment not found in start_individual_test_task_atomic';
  END IF;
  v_def := replace(v_def, v_old, 'v_dl_reward := 2;');

  v_old := 'v_required_escrow := 1; -- reserve one star for the first installation proof only';
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected first-proof reservation not found in start_individual_test_task_atomic';
  END IF;
  v_def := replace(v_def, v_old, 'v_required_escrow := 2; -- reserve two stars for the combined installation and first-test reward');

  v_old := 'حجز نجمة واحدة للإثبات الأول من رصيد البطاقة أولاً ثم الرصيد العام. بعد ذلك تُخصم نجمة عند قبول كل إثبات يومي من رصيد البطاقة ثم الرصيد العام، لمدة ';
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected task-start notification text not found';
  END IF;
  v_def := replace(v_def,
    v_old,
    'حجز نجمتين للإثبات الأول (التنزيل والاختبار) من رصيد البطاقة أولاً ثم الرصيد العام. بعد ذلك تُخصم نجمة عند قبول كل إثبات يومي كل 24 ساعة، لمدة ');

  EXECUTE v_def;
END
$migration$;

-- Pay two stars for the first accepted download/install proof.
-- One reserved star may be from the task escrow and the second is charged progressively
-- from this card's available stars, then the owner's general available stars.
DO $migration$
DECLARE
  v_def text;
  v_old text;
BEGIN
  SELECT pg_get_functiondef('public.review_individual_proof_atomic(uuid,text,text)'::regprocedure)
  INTO v_def;

  v_old := 'IF v_proof.proof_kind=''download'' THEN v_reward:=CASE WHEN v_task.download_proof_rewarded THEN 0 ELSE 1 END;';
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected download reward calculation not found in review_individual_proof_atomic';
  END IF;
  v_def := replace(v_def,
    v_old,
    'IF v_proof.proof_kind=''download'' THEN v_reward:=CASE WHEN v_task.download_proof_rewarded THEN 0 ELSE 2 END;');

  EXECUTE v_def;
END
$migration$;

-- Enforce one daily proof per 24 elapsed hours after the last accepted proof,
-- including the initial download/install proof. Pending submissions block duplicates.
DO $migration$
DECLARE
  v_def text;
  v_old text;
  v_new text;
BEGIN
  SELECT pg_get_functiondef('public.submit_individual_proof_atomic(uuid,text,text,text,text)'::regprocedure)
  INTO v_def;

  v_old := '  v_day_num integer;' || E'\n' || '  v_next_attempt integer;';
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected submit proof variable block not found';
  END IF;
  v_def := replace(v_def, v_old,
    '  v_day_num integer;' || E'\n' ||
    '  v_next_attempt integer;' || E'\n' ||
    '  v_last_accepted_at timestamptz;');

  v_old := '    v_day_num := LEAST(' || E'\n' ||
    '      v_task.target_days,' || E'\n' ||
    '      GREATEST(1, (v_utc_date - (v_task.testing_started_at AT TIME ZONE ''UTC'')::date) + 1)' || E'\n' ||
    '    );';
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected UTC calendar day calculation not found';
  END IF;
  v_new := '    IF EXISTS (' || E'\n' ||
    '      SELECT 1 FROM public.individual_proofs' || E'\n' ||
    '      WHERE task_id = p_task_id AND proof_kind = ''daily'' AND status = ''pending''' || E'\n' ||
    '    ) THEN' || E'\n' ||
    '      RAISE EXCEPTION ''Daily proof already pending review'';' || E'\n' ||
    '    END IF;' || E'\n' || E'\n' ||
    '    SELECT max(submitted_at) INTO v_last_accepted_at' || E'\n' ||
    '    FROM public.individual_proofs' || E'\n' ||
    '    WHERE task_id = p_task_id' || E'\n' ||
    '      AND status = ''accepted''' || E'\n' ||
    '      AND submitted_at IS NOT NULL;' || E'\n' || E'\n' ||
    '    IF v_last_accepted_at IS NOT NULL AND v_now < v_last_accepted_at + interval ''24 hours'' THEN' || E'\n' ||
    '      RAISE EXCEPTION ''Daily proof can be submitted only once every 24 hours after the previous accepted proof'';' || E'\n' ||
    '    END IF;' || E'\n' || E'\n' ||
    '    v_day_num := LEAST(v_task.target_days, GREATEST(1, v_task.days_completed + 1));';
  v_def := replace(v_def, v_old, v_new);

  EXECUTE v_def;
END
$migration$;

NOTIFY pgrst, 'reload schema';
