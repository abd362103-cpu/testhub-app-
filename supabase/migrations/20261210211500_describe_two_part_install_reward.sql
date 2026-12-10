-- Make the first accepted proof's two-star split explicit in the financial audit trail.
DO $migration$
DECLARE
  v_def text;
  v_old text;
BEGIN
  SELECT pg_get_functiondef('public.review_individual_proof_atomic(uuid,text,text)'::regprocedure)
  INTO v_def;

  v_old := 'THEN ''مكافأة إثبات التحميل لتطبيق «'' || v_card.app_name || ''»''';
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected first-proof transaction reason not found';
  END IF;
  v_def := replace(v_def, v_old,
    'THEN ''مكافأة التثبيت والاختبار الأول (نجمة للتنزيل ونجمة للاختبار) لتطبيق «'' || v_card.app_name || ''»''');

  v_old := 'THEN ''التحميل'' ELSE ''الاختبار اليومي'' END';
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Expected proof transfer reason not found';
  END IF;
  v_def := replace(v_def, v_old,
    'THEN ''التثبيت والاختبار الأول (نجمتان)'' ELSE ''الاختبار اليومي'' END');

  EXECUTE v_def;
END
$migration$;
