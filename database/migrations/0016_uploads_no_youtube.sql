-- 0016: uploaded profile images; YouTube account connection removed.
--
-- 1. YouTube connection removed. StreamLounge no longer signs in to creators'
--    Google accounts, so nothing should hold Google tokens. Every stored token
--    is deleted, the table is dropped, and the synced channel details on
--    profiles are cleared. The youtube_* columns stay (the public profile view
--    and admin reports select them); they are simply always empty now. The
--    plain "YouTube channel link" (youtube_url) is a social link and is kept.
--
-- 2. Profile photo and banner are uploaded files, not pasted links. They live
--    in the private profile-media bucket under the creator's own folder and are
--    served by /api/media/... after an RLS check. A creator can only point
--    their profile at a file in their own folder; outside links (which let any
--    site log viewers' IP addresses) are no longer accepted.

-- 1 ---------------------------------------------------------------------------
DROP TABLE IF EXISTS public.creator_youtube_tokens;

UPDATE public.creator_profiles
   SET youtube_connected    = false,
       youtube_channel_id   = '',
       youtube_channel_name = '',
       youtube_handle       = '',
       youtube_avatar_url   = '',
       youtube_banner_url   = '',
       youtube_subscribers  = 0
 WHERE youtube_connected
    OR coalesce(youtube_channel_id, '')   <> ''
    OR coalesce(youtube_channel_name, '') <> ''
    OR coalesce(youtube_handle, '')       <> ''
    OR coalesce(youtube_avatar_url, '')   <> ''
    OR coalesce(youtube_banner_url, '')   <> ''
    OR youtube_subscribers <> 0;

-- 2 ---------------------------------------------------------------------------
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('profile-media', 'profile-media', false, 5242880, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO UPDATE
   SET public             = false,
       file_size_limit    = EXCLUDED.file_size_limit,
       allowed_mime_types = EXCLUDED.allowed_mime_types;

-- Creators manage files in their own folder only.
DROP POLICY IF EXISTS sl_profile_media_owner_all ON storage.objects;
CREATE POLICY sl_profile_media_owner_all ON storage.objects
  FOR ALL TO authenticated
  USING (bucket_id = 'profile-media' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text)
  WITH CHECK (bucket_id = 'profile-media' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);

-- Anyone may view a file that a public creator page is currently using.
-- Old or replaced files stay private to their owner.
DROP POLICY IF EXISTS sl_profile_media_public_read ON storage.objects;
CREATE POLICY sl_profile_media_public_read ON storage.objects
  FOR SELECT TO anon, authenticated
  USING (
    bucket_id = 'profile-media'
    AND EXISTS (
      SELECT 1 FROM public.creator_profiles p
       WHERE p.id::text = (storage.foldername(objects.name))[1]
         AND p.public_page_enabled
         AND ('/api/media/profile-media/' || objects.name) IN (p.profile_image_url, p.banner_image_url)
    )
  );

-- Existing pasted links are dropped: they were never uploads and may point
-- anywhere. Creators re-add a photo by uploading it.
UPDATE public.creator_profiles
   SET profile_image_url = ''
 WHERE coalesce(profile_image_url, '') <> ''
   AND profile_image_url NOT LIKE '/api/media/profile-media/' || id::text || '/%';
UPDATE public.creator_profiles
   SET banner_image_url = ''
 WHERE coalesce(banner_image_url, '') <> ''
   AND banner_image_url NOT LIKE '/api/media/profile-media/' || id::text || '/%';

ALTER TABLE public.creator_profiles DROP CONSTRAINT IF EXISTS creator_profiles_profile_image_upload;
ALTER TABLE public.creator_profiles ADD CONSTRAINT creator_profiles_profile_image_upload CHECK (
  coalesce(profile_image_url, '') = ''
  OR (profile_image_url LIKE '/api/media/profile-media/' || id::text || '/%'
      AND profile_image_url !~ '\.\.' AND length(profile_image_url) <= 300)
);
ALTER TABLE public.creator_profiles DROP CONSTRAINT IF EXISTS creator_profiles_banner_image_upload;
ALTER TABLE public.creator_profiles ADD CONSTRAINT creator_profiles_banner_image_upload CHECK (
  coalesce(banner_image_url, '') = ''
  OR (banner_image_url LIKE '/api/media/profile-media/' || id::text || '/%'
      AND banner_image_url !~ '\.\.' AND length(banner_image_url) <= 300)
);

-- Connection status no longer reports a YouTube row.
CREATE OR REPLACE FUNCTION public.sl_my_connections()
RETURNS TABLE (
  platform       text,
  connected      boolean,
  account_login  text,
  display_name   text,
  avatar_url     text,
  connected_at   timestamptz
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT c.platform, true, c.platform_login, c.display_name, c.avatar_url, c.connected_at
    FROM public.creator_platform_connections c
   WHERE c.creator_id = auth.uid()
     AND c.platform <> 'youtube';
$$;
REVOKE ALL ON FUNCTION public.sl_my_connections() FROM public, anon;
GRANT EXECUTE ON FUNCTION public.sl_my_connections() TO authenticated;

-- 3 ---------------------------------------------------------------------------
-- Stickers now come from free image models, which return JPEG (or WebP).
UPDATE storage.buckets
   SET allowed_mime_types = ARRAY['image/png', 'image/jpeg', 'image/webp']
 WHERE id = 'sticker-images';
