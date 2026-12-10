-- Allow card owners to keep editing/deleting their own cards; admins can hide cards without deleting them.
ALTER TABLE public.cards
  ADD COLUMN IF NOT EXISTS is_hidden boolean NOT NULL DEFAULT false;

DROP POLICY IF EXISTS cards_select_authenticated ON public.cards;
CREATE POLICY cards_select_authenticated
ON public.cards
FOR SELECT
TO authenticated
USING (
  is_app_admin()
  OR has_staff_permission('manage_cards')
  OR owner_id = (SELECT auth.uid())::text
  OR (
    COALESCE(is_hidden, false) = false
    AND COALESCE(status, 'available') <> 'deleted_violations'
    AND COALESCE(is_suspended, false) = false
  )
);

DROP POLICY IF EXISTS cards_select_public_anon ON public.cards;
CREATE POLICY cards_select_public_anon
ON public.cards
FOR SELECT
TO anon
USING (
  COALESCE(is_hidden, false) = false
  AND COALESCE(status, 'available') <> 'deleted_violations'
  AND COALESCE(is_suspended, false) = false
);

CREATE OR REPLACE FUNCTION public.admin_set_card_visibility_atomic(
  p_card_id text,
  p_is_hidden boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid text := (SELECT auth.uid())::text;
  v_card public.cards%ROWTYPE;
  v_updated public.cards%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Supabase authentication required';
  END IF;
  IF NOT (public.is_app_admin() OR public.has_staff_permission('manage_cards')) THEN
    RAISE EXCEPTION 'Forbidden: admin or manage_cards permission required';
  END IF;

  SELECT * INTO v_card
  FROM public.cards
  WHERE id = trim(COALESCE(p_card_id, ''))
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Card not found';
  END IF;

  UPDATE public.cards
  SET is_hidden = COALESCE(p_is_hidden, false),
      updated_at = now()
  WHERE id = v_card.id
  RETURNING * INTO v_updated;

  IF to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs
      (actor_id, action_type, target_user_id, target_card_id, details)
    VALUES
      (v_uid,
       CASE WHEN v_updated.is_hidden THEN 'admin_hide_card' ELSE 'admin_unhide_card' END,
       v_card.owner_id,
       v_card.id,
       jsonb_build_object('app_name', v_card.app_name,
                          'is_hidden', v_updated.is_hidden));
  END IF;

  RETURN jsonb_build_object('card_id', v_updated.id, 'is_hidden', v_updated.is_hidden);
END;
$function$;

REVOKE ALL ON FUNCTION public.admin_set_card_visibility_atomic(text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_card_visibility_atomic(text, boolean) TO authenticated;
