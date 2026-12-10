ALTER TABLE public.cards
  ADD COLUMN IF NOT EXISTS frame_color text NOT NULL DEFAULT '#fbbf24',
  ADD COLUMN IF NOT EXISTS frame_thickness integer NOT NULL DEFAULT 2;
ALTER TABLE public.cards
  DROP CONSTRAINT IF EXISTS cards_frame_style_check,
  ADD CONSTRAINT cards_frame_style_check CHECK (frame_style IN ('none','gold','royal','neon','emerald','ruby','double')),
  DROP CONSTRAINT IF EXISTS cards_frame_color_check,
  ADD CONSTRAINT cards_frame_color_check CHECK (frame_color ~ '^#[0-9A-Fa-f]{6}$'),
  DROP CONSTRAINT IF EXISTS cards_frame_thickness_check,
  ADD CONSTRAINT cards_frame_thickness_check CHECK (frame_thickness BETWEEN 1 AND 8);
DROP FUNCTION IF EXISTS public.admin_set_card_frame_atomic(text,text,text);
CREATE OR REPLACE FUNCTION public.admin_set_card_frame_atomic(p_card_id text,p_frame_style text,p_frame_scope text,p_frame_color text,p_frame_thickness integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','pg_temp' AS $function$
DECLARE v_uid text := (SELECT auth.uid())::text; v_card public.cards%ROWTYPE;
BEGIN
 IF v_uid IS NULL THEN RAISE EXCEPTION 'Unauthorized: Supabase authentication required'; END IF;
 IF NOT (public.is_app_admin() OR public.has_staff_permission('manage_cards')) THEN RAISE EXCEPTION 'Forbidden: admin or manage_cards permission required'; END IF;
 IF p_frame_style NOT IN ('none','gold','royal','neon','emerald','ruby','double') THEN RAISE EXCEPTION 'Invalid card frame style'; END IF;
 IF p_frame_scope NOT IN ('compact','details','both') THEN RAISE EXCEPTION 'Invalid card frame scope'; END IF;
 IF p_frame_color !~ '^#[0-9A-Fa-f]{6}$' THEN RAISE EXCEPTION 'Invalid card frame color'; END IF;
 IF p_frame_thickness IS NULL OR p_frame_thickness NOT BETWEEN 1 AND 8 THEN RAISE EXCEPTION 'Invalid card frame thickness'; END IF;
 UPDATE public.cards SET frame_style=p_frame_style,frame_scope=p_frame_scope,frame_color=lower(p_frame_color),frame_thickness=p_frame_thickness,updated_at=now()
 WHERE id=trim(COALESCE(p_card_id,'')) RETURNING * INTO v_card;
 IF NOT FOUND THEN RAISE EXCEPTION 'Card not found'; END IF;
 IF to_regclass('public.admin_audit_logs') IS NOT NULL THEN
  INSERT INTO public.admin_audit_logs(actor_id,action_type,target_user_id,target_card_id,details)
  VALUES(v_uid,'admin_set_card_frame',v_card.owner_id,v_card.id,jsonb_build_object('frame_style',v_card.frame_style,'frame_scope',v_card.frame_scope,'frame_color',v_card.frame_color,'frame_thickness',v_card.frame_thickness));
 END IF;
 RETURN jsonb_build_object('card_id',v_card.id,'frame_style',v_card.frame_style,'frame_scope',v_card.frame_scope,'frame_color',v_card.frame_color,'frame_thickness',v_card.frame_thickness);
END;$function$;
REVOKE ALL ON FUNCTION public.admin_set_card_frame_atomic(text,text,text,text,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.admin_set_card_frame_atomic(text,text,text,text,integer) TO authenticated;
