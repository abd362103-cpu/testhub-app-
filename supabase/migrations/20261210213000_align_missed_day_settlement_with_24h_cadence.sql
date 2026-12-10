-- Align missed-day settlement with the first 24-hour proof interval.
-- The first daily proof is not due until 24 hours after testing starts.
DO $migration$
DECLARE
  v_def text;
  v_old text;
BEGIN
  SELECT pg_get_functiondef('public.settle_missed_testing_days_and_grace_atomic(text)'::regprocedure)
  INTO v_def;

  v_old := 'v_start_date := (v_task.testing_started_at AT TIME ZONE ''UTC'')::date;';
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected testing start date calculation not found in settlement RPC';
  END IF;

  v_def := replace(
    v_def,
    v_old,
    'v_start_date := ((v_task.testing_started_at + interval ''24 hours'') AT TIME ZONE ''UTC'')::date;'
  );

  EXECUTE v_def;
END
$migration$;
