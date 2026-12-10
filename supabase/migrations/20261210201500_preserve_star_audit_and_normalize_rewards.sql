-- TestHub: preserve financial/violation history when a card is deleted.
-- Also align legacy card snapshots with the fixed 1 + 14 proof reward model.
-- The private card wallet remains forfeited/closed by the RPC as designed.

ALTER TABLE public.cards
  ALTER COLUMN reward_stars_snapshot SET DEFAULT 15,
  ALTER COLUMN download_reward_snapshot SET DEFAULT 1,
  ALTER COLUMN daily_reward_snapshot SET DEFAULT 1,
  ALTER COLUMN max_daily_days SET DEFAULT 14;

ALTER TABLE public.individual_test_tasks
  ALTER COLUMN download_reward_stars SET DEFAULT 1,
  ALTER COLUMN daily_reward_stars SET DEFAULT 1,
  ALTER COLUMN reserved_stars_total SET DEFAULT 1,
  ALTER COLUMN reserved_stars_remaining SET DEFAULT 1;

-- Existing card snapshots are descriptive snapshots, not financial balances.
-- Normalize only those legacy values; the wallet/ledger balances are untouched.
UPDATE public.cards
SET reward_stars_snapshot = 15,
    download_reward_snapshot = 1,
    daily_reward_snapshot = 1,
    max_daily_days = 14,
    updated_at = now()
WHERE reward_stars_snapshot IS DISTINCT FROM 15
   OR download_reward_snapshot IS DISTINCT FROM 1
   OR daily_reward_snapshot IS DISTINCT FROM 1
   OR max_daily_days IS DISTINCT FROM 14;

CREATE OR REPLACE FUNCTION public.delete_card_with_cascade_atomic(p_card_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid text := NULLIF(trim(COALESCE((auth.uid())::text, '')), '');
  v_is_service boolean := (
    current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(auth.role(), '') = 'service_role'
  );
  v_is_internal boolean := (COALESCE(current_setting('testhub.internal_call', true), '') = 'on');
  v_is_admin boolean := public.is_app_admin();
  v_can_manage_cards boolean := v_is_service OR v_is_internal OR v_is_admin OR public.has_staff_permission('manage_cards');
  v_clean_card_id text := trim(COALESCE(p_card_id, ''));
  v_card public.cards%ROWTYPE;
  v_task RECORD;
  v_released_total integer := 0;
  v_owner_wallet public.user_wallets%ROWTYPE;
  v_card_wallet public.card_star_wallets%ROWTYPE;
  v_previous_icon text := '';
  v_proof_paths text[] := ARRAY[]::text[];
  v_attempt_paths text[] := ARRAY[]::text[];
  v_actor_for_log text := COALESCE(v_uid, 'service_role');
BEGIN
  PERFORM set_config('testhub.internal_call', 'on', true);

  IF NOT v_is_service AND NOT v_is_internal AND v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Supabase authentication required';
  END IF;

  IF NOT v_is_service AND NOT v_is_internal AND NOT v_is_admin AND NOT public.is_user_active_account() THEN
    RAISE EXCEPTION 'Forbidden: restricted or banned accounts cannot delete applications';
  END IF;

  IF v_clean_card_id = '' THEN
    RAISE EXCEPTION 'Application ID is required';
  END IF;

  SELECT * INTO v_card FROM public.cards WHERE id = v_clean_card_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'deleted', true,
      'already_missing', true,
      'card_id', v_clean_card_id,
      'app_id', v_clean_card_id,
      'released_stars', 0,
      'previous_icon_url', '',
      'proof_storage_paths', '[]'::jsonb
    );
  END IF;

  IF NOT v_can_manage_cards AND v_card.owner_id IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION 'Forbidden: only the card owner, admin, or manage_cards staff can delete this card';
  END IF;

  v_previous_icon := COALESCE(v_card.app_icon_url, '');

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT ip.storage_path
      FROM public.individual_proofs ip
      WHERE ip.card_id = v_card.id
        AND ip.storage_path IS NOT NULL
        AND trim(ip.storage_path) <> ''
    ),
    ARRAY[]::text[]
  ) INTO v_proof_paths;

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT ipa.storage_path
      FROM public.individual_proof_attempts ipa
      JOIN public.individual_proofs ip ON ip.id = ipa.proof_id
      WHERE ip.card_id = v_card.id
        AND ipa.storage_path IS NOT NULL
        AND trim(ipa.storage_path) <> ''
    ),
    ARRAY[]::text[]
  ) INTO v_attempt_paths;

  SELECT COALESCE(
    ARRAY(
      SELECT DISTINCT p_path
      FROM unnest(v_proof_paths || v_attempt_paths) AS p_path
      WHERE p_path IS NOT NULL AND trim(p_path) <> ''
    ),
    ARRAY[]::text[]
  ) INTO v_proof_paths;

  FOR v_task IN
    SELECT * FROM public.individual_test_tasks
    WHERE card_id = v_clean_card_id AND reserved_stars_remaining > 0
    FOR UPDATE
  LOOP
    v_released_total := v_released_total + COALESCE(v_task.wallet_reserved_stars_remaining,v_task.reserved_stars_remaining);
  END LOOP;

  IF v_released_total > 0 THEN
    v_owner_wallet := public.ensure_user_wallet(v_card.owner_id);
    UPDATE public.user_wallets
    SET reserved_stars = GREATEST(0, reserved_stars - v_released_total),
        available_stars = available_stars + LEAST(v_released_total, v_owner_wallet.reserved_stars),
        updated_at = now()
    WHERE user_id = v_card.owner_id
    RETURNING * INTO v_owner_wallet;

    INSERT INTO public.star_transactions (
      user_id, card_id, tx_type, stars_delta, reserved_delta,
      balance_after, reserved_after, reason
    ) VALUES (
      v_card.owner_id, NULL, 'escrow_release', v_released_total, -v_released_total,
      v_owner_wallet.available_stars, v_owner_wallet.reserved_stars,
      'استرداد نجوم الضمان المحجوزة عند حذف بطاقة «' || v_card.app_name || '»'
    );
  END IF;

  INSERT INTO public.card_star_wallets(card_id,owner_id) VALUES(v_card.id,v_card.owner_id) ON CONFLICT(card_id) DO NOTHING;
  SELECT * INTO v_card_wallet FROM public.card_star_wallets WHERE card_id=v_card.id FOR UPDATE;
  UPDATE public.card_star_wallets SET forfeited_stars=forfeited_stars+available_stars+reserved_stars,
   available_stars=0,reserved_stars=0,is_closed=true,closed_at=now(),updated_at=now()
  WHERE card_id=v_card.id AND is_closed=false RETURNING * INTO v_card_wallet;
  INSERT INTO public.card_star_transactions(card_id,owner_id,tx_type,available_after,reserved_after,reason,idempotency_key,metadata)
  VALUES(v_card.id,v_card.owner_id,'card_balance_forfeited',0,0,'إلغاء الرصيد المتبقي نهائياً بسبب حذف البطاقة',
   'card_balance_forfeited_'||v_card.id,jsonb_build_object('forfeited_stars',COALESCE(v_card_wallet.forfeited_stars,0)))
  ON CONFLICT(idempotency_key) DO NOTHING;
  UPDATE public.individual_test_tasks SET status='deleted_card',reserved_stars_remaining=0,
   card_reserved_stars_remaining=0,wallet_reserved_stars_remaining=0,updated_at=now() WHERE card_id=v_card.id;
  IF to_regclass('public.reviews') IS NOT NULL THEN
    DELETE FROM public.reviews WHERE card_id = v_card.id OR target_card_id = v_card.id;
  END IF;

  DELETE FROM public.individual_proof_attempts
  WHERE proof_id IN (SELECT id FROM public.individual_proofs WHERE card_id = v_card.id);

  DELETE FROM public.individual_proofs WHERE card_id = v_card.id;
  DELETE FROM public.individual_test_tasks WHERE card_id = v_card.id;
  UPDATE public.user_violations SET card_id = NULL WHERE card_id = v_card.id;
  -- Preserve the general-wallet financial ledgers. The cards/tasks/proofs
  -- foreign keys use ON DELETE SET NULL, so history remains queryable.

  DELETE FROM public.cards WHERE id = v_card.id;

  IF NOT v_is_internal
     AND (v_is_service OR v_is_admin OR public.has_staff_permission('manage_cards'))
     AND to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs (actor_id, action_type, target_user_id, target_card_id, details)
    VALUES (
      v_actor_for_log,
      CASE WHEN v_is_admin OR v_is_service THEN 'admin_delete_card' ELSE 'staff_delete_card' END,
      v_card.owner_id,
      v_card.id,
      jsonb_build_object(
        'app_name', v_card.app_name,
        'released_stars', v_released_total,
        'proof_paths_count', COALESCE(array_length(v_proof_paths, 1), 0)
      )
    );
  END IF;

  RETURN jsonb_build_object(
    'deleted', true,
    'already_missing', false,
    'card_id', v_card.id,
    'app_id', v_card.id,
    'owner_id', v_card.owner_id,
    'previous_icon_url', v_previous_icon,
    'proof_storage_paths', to_jsonb(v_proof_paths),
    'released_stars', v_released_total
  );
END;
$function$;

NOTIFY pgrst, 'reload schema';
