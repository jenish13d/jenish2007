-- 0018: usernames that would clash with site pages (streamlounge.in/terms,
-- /contact, /dashboard, ...) can no longer be chosen. NOT VALID: existing rows
-- are left alone (none use these today); every new insert or update is checked.
-- The Creator Page shows the same list as a friendly message before saving.

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'creator_profiles_username_not_reserved'
  ) THEN
    ALTER TABLE public.creator_profiles
      ADD CONSTRAINT creator_profiles_username_not_reserved
      CHECK (
        username IS NULL
        OR pg_catalog.lower(username) NOT IN (
          'admin', 'api', 'auth', 'c', 'contact', 'creator', 'dashboard', 'login', 'loungeboard',
          'me', 'obs', 'privacy', 'refunds', 'shipping', 'signup', 'terms', 'support', 'help'
        )
      ) NOT VALID;
  END IF;
END $$;
