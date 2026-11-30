-- 0015: who may read (preview) soundboard-audio files.
-- creator_a (1111…) has a public page; creatorb (2222…) does not.
INSERT INTO storage.objects (bucket_id, name, size, content_type) VALUES
 ('soundboard-audio', 'presets/t-preset.mp3', 10, 'audio/mpeg'),
 ('soundboard-audio', 'presets/t-disabled.mp3', 10, 'audio/mpeg'),
 ('soundboard-audio', '11111111-1111-1111-1111-111111111111/a.mp3', 10, 'audio/mpeg'),
 ('soundboard-audio', '22222222-2222-2222-2222-222222222222/b.mp3', 10, 'audio/mpeg'),
 ('soundboard-audio', '22222222-2222-2222-2222-222222222222/orphan.mp3', 10, 'audio/mpeg');
INSERT INTO public.soundboard_sounds (creator_id, name, storage_path, enabled) VALUES
 (NULL, 'T preset', 'presets/t-preset.mp3', true),
 (NULL, 'T disabled preset', 'presets/t-disabled.mp3', false),
 ('11111111-1111-1111-1111-111111111111', 'A sound', '11111111-1111-1111-1111-111111111111/a.mp3', true),
 ('22222222-2222-2222-2222-222222222222', 'B sound', '22222222-2222-2222-2222-222222222222/b.mp3', true),
 ('22222222-2222-2222-2222-222222222222', 'B added preset', 'presets/t-preset.mp3', true);

CREATE TEMP TABLE preview_seen (who text, name text);
GRANT ALL ON preview_seen TO anon, authenticated;

-- Anonymous viewer
BEGIN;
SET LOCAL ROLE anon;
SELECT set_config('request.jwt.claims', '{"role":"anon"}', true);
INSERT INTO preview_seen SELECT 'anon', name FROM storage.objects WHERE bucket_id = 'soundboard-audio';
COMMIT;

-- creatorb (page off) reading as themselves
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"role":"authenticated","sub":"22222222-2222-2222-2222-222222222222"}', true);
INSERT INTO preview_seen SELECT 'b', name FROM storage.objects WHERE bucket_id = 'soundboard-audio';
COMMIT;

-- creator_a reading
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"role":"authenticated","sub":"11111111-1111-1111-1111-111111111111"}', true);
INSERT INTO preview_seen SELECT 'a', name FROM storage.objects WHERE bucket_id = 'soundboard-audio';
COMMIT;

DO $$
DECLARE
  v_anon text; v_a text; v_b text;
BEGIN
  SELECT string_agg(name, ',' ORDER BY name) INTO v_anon FROM preview_seen WHERE who = 'anon';
  SELECT string_agg(name, ',' ORDER BY name) INTO v_a    FROM preview_seen WHERE who = 'a';
  SELECT string_agg(name, ',' ORDER BY name) INTO v_b    FROM preview_seen WHERE who = 'b';

  -- Viewers: enabled presets and public creators' sounds only.
  IF v_anon IS DISTINCT FROM '11111111-1111-1111-1111-111111111111/a.mp3,presets/t-preset.mp3' THEN
    RAISE EXCEPTION 'anon sees [%]', v_anon;
  END IF;
  -- creator_a: own file, preset; not creatorb's private sound.
  IF v_a IS DISTINCT FROM '11111111-1111-1111-1111-111111111111/a.mp3,presets/t-preset.mp3' THEN
    RAISE EXCEPTION 'creator_a sees [%]', v_a;
  END IF;
  -- creatorb: everything in own folder (owner policy, incl. orphan), preset, public a.mp3; never the disabled preset.
  IF v_b IS DISTINCT FROM '11111111-1111-1111-1111-111111111111/a.mp3,22222222-2222-2222-2222-222222222222/b.mp3,22222222-2222-2222-2222-222222222222/orphan.mp3,presets/t-preset.mp3' THEN
    RAISE EXCEPTION 'creatorb sees [%]', v_b;
  END IF;
END $$;

-- Writes are unchanged: anon and other creators still cannot delete a preset file.
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"role":"authenticated","sub":"11111111-1111-1111-1111-111111111111"}', true);
DELETE FROM storage.objects WHERE name = 'presets/t-preset.mp3';
COMMIT;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM storage.objects WHERE name = 'presets/t-preset.mp3') THEN
    RAISE EXCEPTION 'a creator was able to delete a preset file';
  END IF;
END $$;

DELETE FROM public.soundboard_sounds WHERE storage_path LIKE 'presets/t-%' OR name IN ('A sound','B sound');
DELETE FROM storage.objects WHERE name LIKE 'presets/t-%' OR name LIKE '%/a.mp3' OR name LIKE '%/b.mp3' OR name LIKE '%/orphan.mp3';
\echo 'soundboard_preview: ok'
