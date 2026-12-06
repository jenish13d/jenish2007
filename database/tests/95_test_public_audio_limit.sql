-- 0017: public voice-note limit follows the creator's setting.
-- creator_a (public, audio on); creatorb has no public page.

UPDATE public.creator_interactions SET settings = '{"maxDuration": 7}'::jsonb
 WHERE creator_id = '11111111-1111-1111-1111-111111111111' AND interaction_type = 'audio';

DO $$ BEGIN
  SET LOCAL ROLE anon;
  IF public.get_public_audio_limit('creator_a') IS DISTINCT FROM 7 THEN
    RAISE EXCEPTION 'expected 7, got %', public.get_public_audio_limit('creator_a');
  END IF;
  IF public.get_public_audio_limit('CREATOR_A') IS DISTINCT FROM 7 THEN
    RAISE EXCEPTION 'case-insensitive lookup should work';
  END IF;
  IF public.get_public_audio_limit('nobody_here') IS NOT NULL THEN
    RAISE EXCEPTION 'unknown creator should give NULL';
  END IF;
  RESET ROLE;
END $$;

UPDATE public.creator_interactions SET settings = '{"maxDuration": 600}'::jsonb
 WHERE creator_id = '11111111-1111-1111-1111-111111111111' AND interaction_type = 'audio';
DO $$ BEGIN
  IF public.get_public_audio_limit('creator_a') IS DISTINCT FROM 60 THEN RAISE EXCEPTION 'should clamp to 60'; END IF;
END $$;

UPDATE public.creator_interactions SET settings = '{}'::jsonb
 WHERE creator_id = '11111111-1111-1111-1111-111111111111' AND interaction_type = 'audio';
DO $$ BEGIN
  IF public.get_public_audio_limit('creator_a') IS DISTINCT FROM 8 THEN RAISE EXCEPTION 'default should be 8'; END IF;
END $$;

UPDATE public.creator_interactions SET enabled = false
 WHERE creator_id = '11111111-1111-1111-1111-111111111111' AND interaction_type = 'audio';
DO $$ BEGIN
  IF public.get_public_audio_limit('creator_a') IS NOT NULL THEN RAISE EXCEPTION 'audio off should give NULL'; END IF;
END $$;
UPDATE public.creator_interactions SET enabled = true
 WHERE creator_id = '11111111-1111-1111-1111-111111111111' AND interaction_type = 'audio';

\echo 95_test_public_audio_limit OK

-- 0018: reserved usernames are refused.
DO $$ BEGIN
  BEGIN
    UPDATE public.creator_profiles SET username = 'Terms' WHERE id = '11111111-1111-1111-1111-111111111111';
    RAISE EXCEPTION 'reserved username accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;
\echo reserved_usernames OK
