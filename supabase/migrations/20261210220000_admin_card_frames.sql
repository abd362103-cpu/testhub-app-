ALTER TABLE public.cards
  ADD COLUMN IF NOT EXISTS frame_style text NOT NULL DEFAULT 'none',
  ADD COLUMN IF NOT EXISTS frame_scope text NOT NULL DEFAULT 'both';

ALTER TABLE public.cards
  DROP CONSTRAINT IF EXISTS cards_frame_style_check,
  ADD CONSTRAINT cards_frame_style_check
    CHECK (frame_style IN ('none','gold','royal','neon','emerald','ruby')),
  DROP CONSTRAINT IF EXISTS cards_frame_scope_check,
  ADD CONSTRAINT cards_frame_scope_check
    CHECK (frame_scope IN ('compact','details','both'));

CREATE OR REPLACE FUNCTION public.admin_set_card_frame_atomic(
  p_card_id text,
  p_frame_style text,
  p_frame_scope text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public','pg_temp'
AS $function$
DECLARE
  v_uid text := (SELECT auth.uid())::text;
  v_card public.cards%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized: Supabase authentication required'; END IF;
  IF NOT (public.is_app_admin() OR public.has_staff_permission('manage_cards')) THEN
    RAISE EXCEPTION 'Forbidden: admin or manage_cards permission required';
  END IF;
  IF p_frame_style NOT IN ('none','gold','royal','neon','emerald','ruby') THEN
    RAISE EXCEPTION 'Invalid card frame style';
  END IF;
  IF p_frame_scope NOT IN ('compact','details','both') THEN
    RAISE EXCEPTION 'Invalid card frame scope';
  END IF;
  UPDATE public.cards
  SET frame_style = p_frame_style,
      frame_scope = p_frame_scope,
      updated_at = now()
  WHERE id = trim(COALESCE(p_card_id,''))
  RETURNING * INTO v_card;
  IF NOT FOUND THEN RAISE EXCEPTION 'Card not found'; END IF;
  IF to_regclass('public.admin_audit_logs') IS NOT NULL THEN
    INSERT INTO public.admin_audit_logs(actor_id,action_type,target_user_id,target_card_id,details)
    VALUES(v_uid,'admin_set_card_frame',v_card.owner_id,v_card.id,
      jsonb_build_object('frame_style',v_card.frame_style,'frame_scope',v_card.frame_scope));
  END IF;
  RETURN jsonb_build_object('card_id',v_card.id,'frame_style',v_card.frame_style,'frame_scope',v_card.frame_scope);
END;
$function$;

REVOKE ALL ON FUNCTION public.admin_set_card_frame_atomic(text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.admin_set_card_frame_atomic(text,text,text) TO authenticated;
