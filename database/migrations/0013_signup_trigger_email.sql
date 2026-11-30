-- =============================================================================
-- 0013  New sign-ups keep their email (two sign-up triggers on auth.users)
-- =============================================================================
-- The live project already has trigger on_auth_user_created -> handle_new_user(),
-- which inserts the profile WITHOUT an email. 0006 added a second trigger,
-- streamlounge_create_creator_profile, which inserts WITH the email but uses
-- ON CONFLICT DO NOTHING. Postgres fires same-event triggers in name order, so
-- on_auth_user_created runs first, the row already exists, and 0006's insert is
-- skipped: every new creator ended up with email = NULL (the admin console
-- searches and lists creators by email).
--
-- Fix: 0006's function fills in what the first trigger left empty. It never
-- overwrites a value that is already set, so it is safe whichever trigger runs
-- first, and existing rows are untouched.
--
-- Safety: idempotent. Replaces one function body; no data changes.
-- Rollback: re-run the function definition from 0006.
-- =============================================================================

CREATE OR REPLACE FUNCTION public.create_creator_profile_for_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    INSERT INTO public.creator_profiles (id, email, creator_name)
    VALUES (
        NEW.id,
        NEW.email,
        COALESCE(
            NULLIF(pg_catalog.btrim(NEW.raw_user_meta_data->>'creator_name'), ''),
            pg_catalog.split_part(NEW.email, '@', 1)
        )
    )
    ON CONFLICT (id) DO UPDATE
       SET email = COALESCE(public.creator_profiles.email, EXCLUDED.email);

    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.create_creator_profile_for_new_user() FROM PUBLIC, anon, authenticated;
