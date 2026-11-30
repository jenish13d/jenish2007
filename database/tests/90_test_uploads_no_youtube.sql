-- 0016: profile-media uploads, profile image rules, YouTube tokens gone.
-- creator_a (1111…) has a public page; creatorb (2222…) does not.

DO $$ BEGIN
  IF to_regclass('public.creator_youtube_tokens') IS NOT NULL THEN
    RAISE EXCEPTION 'creator_youtube_tokens should be dropped';
  END IF;
  IF EXISTS (SELECT 1 FROM public.creator_profiles WHERE youtube_connected) THEN
    RAISE EXCEPTION 'no profile should still be YouTube-connected';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM storage.buckets WHERE id = 'profile-media' AND NOT public) THEN
    RAISE EXCEPTION 'profile-media bucket missing or public';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM storage.buckets WHERE id = 'sticker-images' AND 'image/jpeg' = ANY (allowed_mime_types)) THEN
    RAISE EXCEPTION 'sticker-images should accept JPEG';
  END IF;
END $$;

-- creator_a uploads into their own folder: allowed.
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"role":"authenticated","sub":"11111111-1111-1111-1111-111111111111"}', true) \gset
INSERT INTO storage.objects (bucket_id, name, size, content_type) VALUES
 ('profile-media', '11111111-1111-1111-1111-111111111111/avatar-a.webp', 10, 'image/webp'),
 ('profile-media', '11111111-1111-1111-1111-111111111111/avatar-old.webp', 10, 'image/webp');
UPDATE public.creator_profiles
   SET profile_image_url = '/api/media/profile-media/11111111-1111-1111-1111-111111111111/avatar-a.webp'
 WHERE id = '11111111-1111-1111-1111-111111111111';
COMMIT;

-- creator_a cannot write into creatorb's folder.
DO $$ BEGIN
  BEGIN
    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claims', '{"role":"authenticated","sub":"11111111-1111-1111-1111-111111111111"}', true);
    INSERT INTO storage.objects (bucket_id, name, size, content_type)
    VALUES ('profile-media', '22222222-2222-2222-2222-222222222222/evil.webp', 10, 'image/webp');
    RAISE EXCEPTION 'cross-folder upload was allowed';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RESET ROLE;
END $$;

-- Pasted outside links and other creators' files are refused by the check constraint.
DO $$
DECLARE bad text;
BEGIN
  FOREACH bad IN ARRAY ARRAY[
    'https://evil.example/pixel.png',
    '/api/media/profile-media/22222222-2222-2222-2222-222222222222/b.webp',
    '/api/media/profile-media/11111111-1111-1111-1111-111111111111/../x.webp',
    '/api/media/sticker-images/11111111-1111-1111-1111-111111111111/a.png'
  ] LOOP
    BEGIN
      UPDATE public.creator_profiles SET profile_image_url = bad WHERE id = '11111111-1111-1111-1111-111111111111';
      RAISE EXCEPTION 'accepted bad image value %', bad;
    EXCEPTION WHEN check_violation THEN NULL;
    END;
  END LOOP;
END $$;

-- creatorb (page off) has a photo set.
INSERT INTO storage.objects (bucket_id, name, size, content_type)
VALUES ('profile-media', '22222222-2222-2222-2222-222222222222/avatar-b.webp', 10, 'image/webp');
UPDATE public.creator_profiles
   SET profile_image_url = '/api/media/profile-media/22222222-2222-2222-2222-222222222222/avatar-b.webp'
 WHERE id = '22222222-2222-2222-2222-222222222222';

CREATE TEMP TABLE media_seen (who text, name text);
GRANT ALL ON media_seen TO anon, authenticated;

BEGIN;
SET LOCAL ROLE anon;
SELECT set_config('request.jwt.claims', '{"role":"anon"}', true) \gset
INSERT INTO media_seen SELECT 'anon', name FROM storage.objects WHERE bucket_id = 'profile-media';
COMMIT;

BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"role":"authenticated","sub":"22222222-2222-2222-2222-222222222222"}', true) \gset
INSERT INTO media_seen SELECT 'b', name FROM storage.objects WHERE bucket_id = 'profile-media';
COMMIT;

DO $$
DECLARE v_anon text; v_b text;
BEGIN
  SELECT string_agg(name, ',' ORDER BY name) INTO v_anon FROM media_seen WHERE who = 'anon';
  SELECT string_agg(name, ',' ORDER BY name) INTO v_b FROM media_seen WHERE who = 'b';
  -- Viewers: only the photo a public page is currently using.
  IF v_anon IS DISTINCT FROM '11111111-1111-1111-1111-111111111111/avatar-a.webp' THEN
    RAISE EXCEPTION 'anon sees [%]', v_anon;
  END IF;
  -- creatorb: own file (page off) plus creator_a's public photo; not creator_a's old file.
  IF v_b IS DISTINCT FROM '11111111-1111-1111-1111-111111111111/avatar-a.webp,22222222-2222-2222-2222-222222222222/avatar-b.webp' THEN
    RAISE EXCEPTION 'creatorb sees [%]', v_b;
  END IF;
END $$;

UPDATE public.creator_profiles SET profile_image_url = '' WHERE id IN ('11111111-1111-1111-1111-111111111111','22222222-2222-2222-2222-222222222222');
DELETE FROM storage.objects WHERE bucket_id = 'profile-media';
\echo 'uploads_no_youtube: ok'
