-- =============================================================================
-- StreamLounge release 2026-12-02 — ROLLBACK
-- =============================================================================
-- Returns the database to its state before 2026-12-02_APPLY.sql, as captured
-- live on 30 Nov 2026 (project vtkpbwordzzsexqyfuxn).
--
-- ONLY run this if you need to undo the release. Before running it, put the
-- previous app version back in Vercel (Deployments → the 16 Nov production
-- deployment → "Promote"), otherwise the app will look for tables that are gone.
--
-- WARNING: this deletes everything the release created, including any payments
-- ledger rows, payouts, preferences, LoungePoints, admin users and audit log
-- recorded since. Creator profiles, interactions, submissions and sounds are
-- kept; only the columns the release added to them are removed.
--
-- Verified: applying 2026-12-02_APPLY.sql then this file on a copy of the live
-- schema gives a schema identical to the pre-release one (tables, columns,
-- functions, policies, grants, triggers, indexes, buckets).
-- =============================================================================

BEGIN;

-- Triggers on pre-existing tables -------------------------------------------
DROP TRIGGER IF EXISTS streamlounge_create_creator_profile ON auth.users;
DROP TRIGGER IF EXISTS creator_profiles_create_preferences ON public.creator_profiles;
DROP TRIGGER IF EXISTS creator_profiles_touch_updated_at ON public.creator_profiles;
DROP TRIGGER IF EXISTS creator_submissions_touch_updated_at ON public.creator_submissions;

-- Tables and views the release created (CASCADE removes their policies,
-- triggers, indexes and the sl_stream_stats view) ---------------------------
DROP VIEW  IF EXISTS public.sl_stream_stats;
DROP TABLE IF EXISTS
    public.loungepoints_redemptions,
    public.loungepoints_ledger,
    public.creator_platform_connections,
    public.stream_sessions,
    public.creator_preferences,
    public.ledger_entries,
    public.refunds,
    public.disputes,
    public.payouts,
    public.payments,
    public.webhook_events,
    public.admin_audit_log,
    public.admin_users,
    public.platform_settings,
    public.ai_generation_claims
CASCADE;

-- Functions the release created ---------------------------------------------
DROP FUNCTION IF EXISTS public.claim_ai_generation(text, text, uuid);
DROP FUNCTION IF EXISTS public.claim_next_overlay_event(uuid);
DROP FUNCTION IF EXISTS public.complete_overlay_event(uuid, text, text);
DROP FUNCTION IF EXISTS public.create_creator_profile_for_new_user();
DROP FUNCTION IF EXISTS public.get_public_creator_settings(text);
DROP FUNCTION IF EXISTS public.recover_stale_overlay_events(uuid, timestamp with time zone);
DROP FUNCTION IF EXISTS public.sl_admin_adjust_creator(uuid, uuid, bigint, text);
DROP FUNCTION IF EXISTS public.sl_admin_creators(text, integer, integer);
DROP FUNCTION IF EXISTS public.sl_admin_overview();
DROP FUNCTION IF EXISTS public.sl_admin_update_settings(uuid, jsonb, text);
DROP FUNCTION IF EXISTS public.sl_award_points_on_capture();
DROP FUNCTION IF EXISTS public.sl_create_creator_preferences();
DROP FUNCTION IF EXISTS public.sl_creator_balance(uuid);
DROP FUNCTION IF EXISTS public.sl_forbid_mutation();
DROP FUNCTION IF EXISTS public.sl_is_admin(uuid);
DROP FUNCTION IF EXISTS public.sl_link_payment_submission(text, uuid, text);
DROP FUNCTION IF EXISTS public.sl_loungeboard(text, text, text, integer);
DROP FUNCTION IF EXISTS public.sl_loungeboard_locations(text);
DROP FUNCTION IF EXISTS public.sl_my_balance();
DROP FUNCTION IF EXISTS public.sl_my_connections();
DROP FUNCTION IF EXISTS public.sl_my_earnings_summary();
DROP FUNCTION IF EXISTS public.sl_my_points();
DROP FUNCTION IF EXISTS public.sl_overlay_heartbeat(uuid);
DROP FUNCTION IF EXISTS public.sl_provision_owner(text, text);
DROP FUNCTION IF EXISTS public.sl_record_dispute(text, text, bigint, text);
DROP FUNCTION IF EXISTS public.sl_record_payment_capture(text, text, uuid, text, bigint, text, bigint, bigint, text, uuid, text, uuid, timestamp with time zone);
DROP FUNCTION IF EXISTS public.sl_record_refund(text, text, bigint, text);
DROP FUNCTION IF EXISTS public.sl_redeem_points(integer);
DROP FUNCTION IF EXISTS public.sl_request_payout(bigint);
DROP FUNCTION IF EXISTS public.sl_reverse_points_on_refund();
DROP FUNCTION IF EXISTS public.sl_reward_liability();
DROP FUNCTION IF EXISTS public.sl_set_payout_status(uuid, text, uuid, text, text);
DROP FUNCTION IF EXISTS public.touch_updated_at();

-- Policies the release added to pre-existing tables -------------------------
DROP POLICY IF EXISTS creator_interactions_owner_isolation ON public.creator_interactions;
DROP POLICY IF EXISTS creator_tokens_isolation            ON public.creator_youtube_tokens;
DROP POLICY IF EXISTS interaction_pricing_read_all        ON public.interaction_pricing;
DROP POLICY IF EXISTS soundboard_sounds_anon_public_select ON public.soundboard_sounds;
DROP POLICY IF EXISTS soundboard_sounds_auth_select       ON public.soundboard_sounds;
DROP POLICY IF EXISTS soundboard_sounds_owner_delete      ON public.soundboard_sounds;
DROP POLICY IF EXISTS soundboard_sounds_owner_insert      ON public.soundboard_sounds;
DROP POLICY IF EXISTS soundboard_sounds_owner_update      ON public.soundboard_sounds;
DROP POLICY IF EXISTS interaction_audio_owner_access      ON storage.objects;
DROP POLICY IF EXISTS soundboard_audio_owner_delete       ON storage.objects;
DROP POLICY IF EXISTS soundboard_audio_owner_select       ON storage.objects;
DROP POLICY IF EXISTS soundboard_audio_owner_write        ON storage.objects;

-- Restore the viewer voice-note upload policy removed by 0000 ---------------
DROP POLICY IF EXISTS sl_interaction_audio_viewer_upload ON storage.objects;
CREATE POLICY sl_interaction_audio_viewer_upload ON storage.objects FOR INSERT TO anon, authenticated
  WITH CHECK (bucket_id = 'interaction-audio' AND array_length(storage.foldername(name),1) >= 1
              AND public.is_creator_audio_upload_enabled((storage.foldername(name))[1]));

-- Columns and indexes the release added to pre-existing tables --------------
DROP INDEX IF EXISTS public.creator_profiles_overlay_key_key;
DROP INDEX IF EXISTS public.creator_submissions_overlay_queue_idx;
DROP INDEX IF EXISTS public.creator_submissions_processing_idx;
DROP INDEX IF EXISTS public.creator_submissions_razorpay_payment_id_key;
ALTER TABLE public.creator_profiles
    DROP COLUMN IF EXISTS overlay_key,
    DROP COLUMN IF EXISTS email,
    DROP COLUMN IF EXISTS audio_upload_enabled,
    DROP COLUMN IF EXISTS twitter_url;

-- Sticker images bucket (only removed if empty; storage objects must be
-- deleted from the dashboard first if any stickers were generated) ----------
DELETE FROM storage.buckets b
 WHERE b.id = 'sticker-images'
   AND NOT EXISTS (SELECT 1 FROM storage.objects o WHERE o.bucket_id = b.id);

-- Restore get_public_interactions exactly as it was live --------------------
CREATE OR REPLACE FUNCTION public.get_public_interactions(p_username text)
 RETURNS TABLE(interaction_type text, price numeric, enabled boolean, tasks jsonb, options jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_clean_username text;
    v_exact_count integer;
    v_ci_count integer;
    v_creator_id uuid;
    v_public_enabled boolean;
BEGIN
    IF p_username IS NULL OR pg_catalog.btrim(p_username) = '' THEN
        RETURN;
    END IF;

    v_clean_username := pg_catalog.btrim(p_username);

    SELECT pg_catalog.count(*)
      INTO v_exact_count
      FROM public.creator_profiles cp
     WHERE cp.username = v_clean_username;

    IF v_exact_count = 1 THEN
        SELECT cp.id, cp.public_page_enabled
          INTO v_creator_id, v_public_enabled
          FROM public.creator_profiles cp
         WHERE cp.username = v_clean_username;

        IF v_public_enabled IS NOT TRUE THEN
            RETURN;
        END IF;

    ELSIF v_exact_count > 1 THEN
        RETURN;

    ELSE
        SELECT pg_catalog.count(*)
          INTO v_ci_count
          FROM public.creator_profiles cp
         WHERE pg_catalog.lower(cp.username) = pg_catalog.lower(v_clean_username);

        IF v_ci_count = 1 THEN
            SELECT cp.id, cp.public_page_enabled
              INTO v_creator_id, v_public_enabled
              FROM public.creator_profiles cp
             WHERE pg_catalog.lower(cp.username) = pg_catalog.lower(v_clean_username);

            IF v_public_enabled IS NOT TRUE THEN
                RETURN;
            END IF;
        ELSE
            RETURN;
        END IF;
    END IF;

    RETURN QUERY
    SELECT
        ci.interaction_type::text,
        ci.price::numeric,
        ci.enabled::boolean,
        CASE
            WHEN ci.interaction_type = 'tasks'
             AND (
                 pg_catalog.jsonb_typeof(ci.settings->'tasks') = 'array'
                 OR pg_catalog.jsonb_typeof(ci.settings->'options') = 'array'
             )
            THEN COALESCE(
                (
                    SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(cleaned_task.val))
                    FROM (
                        SELECT CASE
                            WHEN pg_catalog.jsonb_typeof(elem) = 'string'
                                THEN pg_catalog.btrim(elem #>> '{}')
                            WHEN pg_catalog.jsonb_typeof(elem) = 'object' AND pg_catalog.jsonb_typeof(elem->'task') = 'string'
                                THEN pg_catalog.btrim(elem->>'task')
                            WHEN pg_catalog.jsonb_typeof(elem) = 'object' AND pg_catalog.jsonb_typeof(elem->'label') = 'string'
                                THEN pg_catalog.btrim(elem->>'label')
                            WHEN pg_catalog.jsonb_typeof(elem) = 'object' AND pg_catalog.jsonb_typeof(elem->'name') = 'string'
                                THEN pg_catalog.btrim(elem->>'name')
                            ELSE NULL
                        END AS val
                        FROM pg_catalog.jsonb_array_elements(
                            CASE
                                WHEN pg_catalog.jsonb_typeof(ci.settings->'tasks') = 'array' THEN ci.settings->'tasks'
                                ELSE ci.settings->'options'
                            END
                        ) AS elem
                    ) cleaned_task
                    WHERE cleaned_task.val IS NOT NULL
                      AND pg_catalog.length(cleaned_task.val) > 0
                ),
                '[]'::jsonb
            )
            ELSE '[]'::jsonb
        END AS tasks,
        CASE
            WHEN ci.interaction_type = 'spin_wheel'
             AND (
                 pg_catalog.jsonb_typeof(ci.settings->'options') = 'array'
                 OR pg_catalog.jsonb_typeof(ci.settings->'segments') = 'array'
             )
            THEN COALESCE(
                (
                    SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(cleaned_opt.val))
                    FROM (
                        SELECT CASE
                            WHEN pg_catalog.jsonb_typeof(elem) = 'string'
                                THEN pg_catalog.btrim(elem #>> '{}')
                            WHEN pg_catalog.jsonb_typeof(elem) = 'object' AND pg_catalog.jsonb_typeof(elem->'label') = 'string'
                                THEN pg_catalog.btrim(elem->>'label')
                            WHEN pg_catalog.jsonb_typeof(elem) = 'object' AND pg_catalog.jsonb_typeof(elem->'name') = 'string'
                                THEN pg_catalog.btrim(elem->>'name')
                            WHEN pg_catalog.jsonb_typeof(elem) = 'object' AND pg_catalog.jsonb_typeof(elem->'text') = 'string'
                                THEN pg_catalog.btrim(elem->>'text')
                            ELSE NULL
                        END AS val
                        FROM pg_catalog.jsonb_array_elements(
                            CASE
                                WHEN pg_catalog.jsonb_typeof(ci.settings->'options') = 'array' THEN ci.settings->'options'
                                ELSE ci.settings->'segments'
                            END
                        ) AS elem
                    ) cleaned_opt
                    WHERE cleaned_opt.val IS NOT NULL
                      AND pg_catalog.length(cleaned_opt.val) > 0
                ),
                '[]'::jsonb
            )
            ELSE '[]'::jsonb
        END AS options
    FROM public.creator_interactions ci
    WHERE ci.creator_id = v_creator_id
      AND ci.enabled = true
      AND ci.interaction_type IN ('text', 'audio', 'soundboard', 'stickers', 'spin_wheel', 'tasks')
    ORDER BY ci.interaction_type;
END;
$function$;

GRANT EXECUTE ON FUNCTION public.get_public_interactions(text) TO PUBLIC, anon, authenticated, service_role;

COMMIT;
