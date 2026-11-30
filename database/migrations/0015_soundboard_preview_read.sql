-- 0015: let soundboard sounds be previewed.
--
-- soundboard-audio is a private bucket, and until now only a file's owner could
-- read it (sl_soundboard_audio_owner_all). That left two things broken:
--   * the built-in StreamLounge presets (creator_id IS NULL, files under
--     presets/) could not be previewed by any creator, and a preset a creator
--     had added to their board could not be previewed either;
--   * viewers on a public creator page could not preview a sound before paying.
--
-- This policy allows reading a soundboard-audio file only when an ENABLED
-- soundboard_sounds row points at it AND that row is a preset, belongs to a
-- creator whose public page is on, or belongs to the person asking. Files that
-- no enabled sound refers to stay private. Writes are unchanged.

DROP POLICY IF EXISTS sl_soundboard_audio_playable_read ON storage.objects;

CREATE POLICY sl_soundboard_audio_playable_read ON storage.objects
  FOR SELECT TO anon, authenticated
  USING (
    bucket_id = 'soundboard-audio'
    AND EXISTS (
      SELECT 1
        FROM public.soundboard_sounds s
       WHERE s.storage_path = objects.name
         AND s.enabled
         AND (
           s.creator_id IS NULL
           OR s.creator_id = (SELECT auth.uid())
           OR EXISTS (
             SELECT 1 FROM public.creator_profiles p
              WHERE p.id = s.creator_id AND p.public_page_enabled
           )
         )
    )
  );

-- Look-ups by storage_path now happen on every preview.
CREATE INDEX IF NOT EXISTS soundboard_sounds_storage_path_idx
  ON public.soundboard_sounds (storage_path);
