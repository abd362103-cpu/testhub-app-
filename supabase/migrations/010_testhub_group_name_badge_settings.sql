-- ============================================================================
-- TestHub Migration 010: Admin-Configurable Group Name Badge UI Settings
-- ============================================================================
-- Standalone, idempotent migration. Does NOT alter any existing tables or RPCs.
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.app_ui_settings (
  id text PRIMARY KEY,
  border_color text NOT NULL DEFAULT '#3b82f6',
  border_width integer NOT NULL DEFAULT 2,
  background_color text NULL,
  text_color text NULL,
  accent_color text NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by text NULL
);

ALTER TABLE public.app_ui_settings
  ADD COLUMN IF NOT EXISTS background_color text DEFAULT '#3b1704',
  ADD COLUMN IF NOT EXISTS text_color text DEFAULT '#ffffff',
  ADD COLUMN IF NOT EXISTS accent_color text DEFAULT '#fef3c7';

INSERT INTO public.app_ui_settings (id, border_color, border_width, background_color, text_color, accent_color)
VALUES ('group_name_badge', '#f59e0b', 2, '#3b1704', '#ffffff', '#fef3c7')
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
