-- 0017: viewers' voice notes honour the creator's "Maximum Recording" setting.
--
-- Creators set the limit in Dashboard → Configure → Audio (stored as
-- creator_interactions.settings->'maxDuration', 3–60 seconds, default 8), but
-- the public page never read it and always allowed 60 seconds. This exposes
-- just that number for a public creator with audio switched on. Visibility
-- rules are exactly get_public_interactions': if that returns no audio row for
-- the username (private page, ambiguous name, audio off), this returns NULL.

CREATE OR REPLACE FUNCTION public.get_public_audio_limit(p_username text)
RETURNS integer
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_clean text;
    v_raw text;
    v_seconds integer;
BEGIN
    IF p_username IS NULL OR pg_catalog.btrim(p_username) = '' THEN
        RETURN NULL;
    END IF;
    v_clean := pg_catalog.btrim(p_username);

    IF NOT EXISTS (
        SELECT 1 FROM public.get_public_interactions(v_clean) gi
         WHERE gi.interaction_type = 'audio'
    ) THEN
        RETURN NULL;
    END IF;

    -- get_public_interactions has already proved the match is unambiguous;
    -- prefer the exact-case profile, as it does.
    SELECT ci.settings->>'maxDuration'
      INTO v_raw
      FROM public.creator_profiles cp
      JOIN public.creator_interactions ci
        ON ci.creator_id = cp.id AND ci.interaction_type = 'audio'
     WHERE pg_catalog.lower(cp.username) = pg_catalog.lower(v_clean)
       AND cp.public_page_enabled IS TRUE
     ORDER BY (cp.username = v_clean) DESC
     LIMIT 1;

    IF v_raw IS NULL OR v_raw !~ '^\s*\d{1,4}(\.\d+)?\s*$' THEN
        RETURN 8;
    END IF;
    v_seconds := pg_catalog.round(v_raw::numeric)::integer;
    RETURN GREATEST(3, LEAST(60, v_seconds));
END;
$$;

REVOKE ALL ON FUNCTION public.get_public_audio_limit(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_audio_limit(text) TO anon, authenticated;
