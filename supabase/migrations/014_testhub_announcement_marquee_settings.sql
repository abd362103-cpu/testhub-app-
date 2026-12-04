-- ============================================================================
-- TestHub Migration 014: Announcement Marquee UI Settings & Realtime
-- ============================================================================
-- Additive, idempotent migration on public.app_ui_settings.
-- Does NOT alter unrelated tables, RPCs, or existing UI settings rows.
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.app_ui_settings (
  id text PRIMARY KEY,
  border_color text NOT NULL DEFAULT '#3b82f6',
  border_width integer NOT NULL DEFAULT 2,
  background_color text NULL DEFAULT '#172033',
  text_color text NULL DEFAULT '#ffffff',
  accent_color text NULL DEFAULT '#fef3c7',
  is_enabled boolean NOT NULL DEFAULT false,
  marquee_text text NOT NULL DEFAULT '',
  duration_seconds integer NOT NULL DEFAULT 20,
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by text NULL
);

ALTER TABLE public.app_ui_settings
  ADD COLUMN IF NOT EXISTS background_color text DEFAULT '#172033',
  ADD COLUMN IF NOT EXISTS text_color text DEFAULT '#ffffff',
  ADD COLUMN IF NOT EXISTS accent_color text DEFAULT '#fef3c7',
  ADD COLUMN IF NOT EXISTS is_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS marquee_text text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS duration_seconds integer NOT NULL DEFAULT 20;

-- Allow border_width from 0 to 6 (0 disables border on announcement marquee while group_card_frame still uses 1..6)
DO $$
DECLARE
  con record;
BEGIN
  FOR con IN
    SELECT c.conname
    FROM pg_constraint c
    JOIN pg_class t ON t.oid = c.conrelid
    JOIN pg_namespace n ON n.oid = t.relnamespace
    WHERE n.nspname = 'public'
      AND t.relname = 'app_ui_settings'
      AND c.contype = 'c'
      AND pg_get_constraintdef(c.oid) ILIKE '%border_width%'
  LOOP
    EXECUTE format('ALTER TABLE public.app_ui_settings DROP CONSTRAINT IF EXISTS %I', con.conname);
  END LOOP;
END $$;

ALTER TABLE public.app_ui_settings
  ADD CONSTRAINT app_ui_settings_border_width_range_check
  CHECK (border_width >= 0 AND border_width <= 6);

ALTER TABLE public.app_ui_settings
  DROP CONSTRAINT IF EXISTS app_ui_settings_marquee_text_len_check;
ALTER TABLE public.app_ui_settings
  ADD CONSTRAINT app_ui_settings_marquee_text_len_check
  CHECK (char_length(marquee_text) <= 500);

ALTER TABLE public.app_ui_settings
  DROP CONSTRAINT IF EXISTS app_ui_settings_duration_seconds_check;
ALTER TABLE public.app_ui_settings
  ADD CONSTRAINT app_ui_settings_duration_seconds_check
  CHECK (duration_seconds >= 5 AND duration_seconds <= 60);

-- Ensure hex color checks exist for text_color and background_color when non-null
ALTER TABLE public.app_ui_settings
  DROP CONSTRAINT IF EXISTS app_ui_settings_text_color_hex_check;
ALTER TABLE public.app_ui_settings
  ADD CONSTRAINT app_ui_settings_text_color_hex_check
  CHECK (text_color IS NULL OR text_color ~ '^#[0-9A-Fa-f]{6}$');

ALTER TABLE public.app_ui_settings
  DROP CONSTRAINT IF EXISTS app_ui_settings_background_color_hex_check;
ALTER TABLE public.app_ui_settings
  ADD CONSTRAINT app_ui_settings_background_color_hex_check
  CHECK (background_color IS NULL OR background_color ~ '^#[0-9A-Fa-f]{6}$');

INSERT INTO public.app_ui_settings (
  id,
  is_enabled,
  marquee_text,
  text_color,
  background_color,
  border_color,
  border_width,
  duration_seconds
)
VALUES (
  'announcement_marquee',
  false,
  '',
  '#ffffff',
  '#172033',
  '#6366f1',
  1,
  20
)
ON CONFLICT (id) DO NOTHING;

-- Maintain strict RLS: public read, admin-only write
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

-- Enroll public.app_ui_settings into supabase_realtime safely if not already included
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    IF NOT EXISTS (
      SELECT 1
      FROM pg_publication_tables
      WHERE pubname = 'supabase_realtime'
        AND schemaname = 'public'
        AND tablename = 'app_ui_settings'
    ) THEN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.app_ui_settings;
    END IF;
  END IF;
END $$;

NOTIFY pgrst, 'reload schema';
