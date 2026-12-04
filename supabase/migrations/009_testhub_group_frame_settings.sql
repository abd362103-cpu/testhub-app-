-- ============================================================================
-- TestHub Migration 009: Admin-Configurable Group Card Outer Frame UI Settings
-- ============================================================================
-- Standalone, idempotent migration. Does NOT alter any existing tables or RPCs.
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.app_ui_settings (
  id text PRIMARY KEY,
  border_color text NOT NULL DEFAULT '#3b82f6' CHECK (border_color ~ '^#[0-9A-Fa-f]{6}$'),
  border_width integer NOT NULL DEFAULT 2 CHECK (border_width >= 1 AND border_width <= 6),
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by text NULL
);

INSERT INTO public.app_ui_settings (id, border_color, border_width)
VALUES ('group_card_frame', '#3b82f6', 2)
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.app_ui_settings ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS app_ui_settings_select_all ON public.app_ui_settings;
CREATE POLICY app_ui_settings_select_all ON public.app_ui_settings
  FOR SELECT
  TO anon, authenticated
  USING (true);

DROP POLICY IF EXISTS app_ui_settings_insert_admin ON public.app_ui_settings;
CREATE POLICY app_ui_settings_insert_admin ON public.app_ui_settings
  FOR INSERT
  TO anon, authenticated
  WITH CHECK (public.is_app_admin());

DROP POLICY IF EXISTS app_ui_settings_update_admin ON public.app_ui_settings;
CREATE POLICY app_ui_settings_update_admin ON public.app_ui_settings
  FOR UPDATE
  TO anon, authenticated
  USING (public.is_app_admin())
  WITH CHECK (public.is_app_admin());

GRANT SELECT, INSERT, UPDATE ON TABLE public.app_ui_settings TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
