-- =============================================================================
-- StreamLounge release 2026-12-02 — APPLY (database)
-- =============================================================================
-- What: migrations 0000–0013 from supabase/migrations, in order, in ONE
--       transaction. If any statement fails, nothing is changed.
-- Where: Supabase dashboard → project vtkpbwordzzsexqyfuxn → SQL Editor →
--        New query → paste this whole file → Run.
-- Safe: additive. No table or column is dropped. Your creator accounts,
--       interactions and sounds are kept. Every migration is idempotent, so
--       running this file twice is harmless.
-- Tested: on an exact copy of the live schema (captured 30 Nov 2026) with
--       production-like data: applied twice, then the RLS, ledger, payout-gate,
--       admin, preferences, LoungeBoard, connections and sign-up test suites.
-- Undo:  2026-12-02_ROLLBACK.sql (see its header first).
--
-- The final SELECT prints a checklist; every line should read "ok".
-- =============================================================================

BEGIN;


-- >>>>>>>>>>>>>>>> 0000_live_schema_alignment.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0000  Align the database with what the application code reads and writes
-- =============================================================================
-- Run this FIRST, before 0001-0007.
--
-- The code reads and writes three creator_profiles columns that no other
-- migration creates:
--   email                 written by the sign-up trigger in 0006
--   audio_upload_enabled  read by /api/interactions and /api/uploads/audio-ticket
--   twitter_url           read and written by /api/creator/profile
-- Without them, viewer submissions, voice-note uploads, the dashboard profile
-- and (after 0006) every sign-up fail with "column does not exist".
--
-- The live project protects creator_profiles with column-level grants rather
-- than table-level ones. New columns get no grant by default, so the columns a
-- creator edits from the dashboard are granted here explicitly. email and
-- overlay_key are deliberately NOT granted to any client role.
--
-- It also removes a storage policy that let anyone upload straight into the
-- interaction-audio bucket. Viewer voice notes are uploaded through signed
-- upload URLs issued by /api/uploads/audio-ticket after payment, which need no
-- client policy; the open policy only allowed unpaid uploads.
--
-- Safety: idempotent. Adds columns and grants; drops one storage policy.
-- =============================================================================

ALTER TABLE public.creator_profiles
    ADD COLUMN IF NOT EXISTS email text,
    ADD COLUMN IF NOT EXISTS audio_upload_enabled boolean NOT NULL DEFAULT true,
    ADD COLUMN IF NOT EXISTS twitter_url text;

-- Backfill email for creators who signed up before the trigger wrote it.
UPDATE public.creator_profiles p
   SET email = u.email
  FROM auth.users u
 WHERE u.id = p.id
   AND p.email IS NULL;

GRANT SELECT (audio_upload_enabled, twitter_url)
    ON public.creator_profiles TO authenticated;
GRANT UPDATE (audio_upload_enabled, twitter_url)
    ON public.creator_profiles TO authenticated;

DROP POLICY IF EXISTS sl_interaction_audio_viewer_upload ON storage.objects;


-- >>>>>>>>>>>>>>>> 0001_submission_payment_uniqueness.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0001  Submission payment uniqueness
-- =============================================================================
-- Purpose
--   Make it impossible for one Razorpay payment to produce two paid
--   submissions, under concurrency, at the database level.
--
-- Why this is the only real fix
--   The application previously selected for an existing submission and then
--   inserted. Two requests that arrive together both see no existing row and
--   both insert. Only a unique index decides the race.
--
-- Safety
--   Idempotent. Creates nothing destructively and drops nothing.
--   CONCURRENTLY is deliberately NOT used so the statement can run inside the
--   Supabase SQL editor's implicit transaction. On a large existing table,
--   prefer running the CREATE INDEX CONCURRENTLY variant noted at the bottom
--   outside a transaction instead.
--
-- Pre-flight
--   This index creation FAILS if duplicates already exist. Run the duplicate
--   report below first and resolve any rows it returns.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Pre-flight: existing duplicate payments. Expect zero rows.
-- ---------------------------------------------------------------------------
-- SELECT metadata->>'razorpay_payment_id' AS payment_id,
--        count(*)                         AS submissions,
--        array_agg(id ORDER BY created_at) AS submission_ids
--   FROM public.creator_submissions
--  WHERE metadata->>'razorpay_payment_id' IS NOT NULL
--  GROUP BY 1
-- HAVING count(*) > 1;

-- ---------------------------------------------------------------------------
-- The constraint
-- ---------------------------------------------------------------------------
-- Partial, so that rows with no payment id (none should exist going forward)
-- do not collide with one another on NULL.
CREATE UNIQUE INDEX IF NOT EXISTS creator_submissions_razorpay_payment_id_key
    ON public.creator_submissions ((metadata->>'razorpay_payment_id'))
 WHERE metadata->>'razorpay_payment_id' IS NOT NULL;

COMMENT ON INDEX public.creator_submissions_razorpay_payment_id_key IS
'Enforces one submission per Razorpay payment. The application catches 23505 on this index and reports a duplicate rather than inserting a second paid alert.';

-- ---------------------------------------------------------------------------
-- Supporting index for the overlay queue
-- ---------------------------------------------------------------------------
-- The OBS poll reads: creator_id = ? AND payment_status = 'paid'
--                     AND status = 'pending' ORDER BY created_at
-- At one poll per second per live creator this is the hottest query in the
-- application.
CREATE INDEX IF NOT EXISTS creator_submissions_overlay_queue_idx
    ON public.creator_submissions (creator_id, created_at)
 WHERE payment_status = 'paid' AND status = 'pending';

-- Stale-processing recovery scans by status and updated_at.
CREATE INDEX IF NOT EXISTS creator_submissions_processing_idx
    ON public.creator_submissions (creator_id, updated_at)
 WHERE status = 'processing';

-- ---------------------------------------------------------------------------
-- Rollback
-- ---------------------------------------------------------------------------
-- DROP INDEX IF EXISTS public.creator_submissions_razorpay_payment_id_key;
-- DROP INDEX IF EXISTS public.creator_submissions_overlay_queue_idx;
-- DROP INDEX IF EXISTS public.creator_submissions_processing_idx;

-- ---------------------------------------------------------------------------
-- Large-table alternative (run OUTSIDE a transaction, one statement at a time)
-- ---------------------------------------------------------------------------
-- CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS
--     creator_submissions_razorpay_payment_id_key
--     ON public.creator_submissions ((metadata->>'razorpay_payment_id'))
--  WHERE metadata->>'razorpay_payment_id' IS NOT NULL;


-- >>>>>>>>>>>>>>>> 0002_overlay_keys_and_queue.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0002  Overlay keys, atomic queue claiming, updated_at trigger
-- =============================================================================
-- Purpose
--   1. Give each creator a secret, rotatable overlay key so that the OBS
--      endpoint stops being authorised by a public username.
--   2. Move event claiming, stale recovery and completion into SECURITY DEFINER
--      functions that hold the correct locks, instead of multi-statement
--      application logic.
--   3. Maintain updated_at in the database rather than in every call site.
--
-- Why the overlay key
--   /api/overlay/event was keyed on the creator's public username with no
--   secret. Polling it claims the next queued event, so any third party could
--   consume a creator's paid alerts: the viewer is charged, the stream shows
--   nothing, and the caller receives the signed media URLs. A public identifier
--   cannot be a capability.
--
-- Safety
--   Idempotent. Adds a nullable column, backfills it, then enforces NOT NULL
--   only after the backfill. Drops nothing. No existing data is modified
--   beyond the new column.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. overlay_theme (carried forward from the previous docs/sql migration)
-- ---------------------------------------------------------------------------
ALTER TABLE public.creator_profiles
    ADD COLUMN IF NOT EXISTS overlay_theme text DEFAULT 'gold';

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
         WHERE conname = 'creator_profiles_overlay_theme_check'
    ) THEN
        ALTER TABLE public.creator_profiles
            ADD CONSTRAINT creator_profiles_overlay_theme_check
            CHECK (overlay_theme IN
                   ('emerald','crimson','violet','cyber-blue','gold','rose'));
    END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 2. overlay_key
-- ---------------------------------------------------------------------------
ALTER TABLE public.creator_profiles
    ADD COLUMN IF NOT EXISTS overlay_key text;

-- Backfill every existing creator with 32 bytes of randomness, base64url.
-- gen_random_bytes comes from pgcrypto, which Supabase enables by default.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

UPDATE public.creator_profiles
   SET overlay_key = translate(
           encode(gen_random_bytes(32), 'base64'),
           '+/=', '-_'
       )
 WHERE overlay_key IS NULL;

-- Default for new rows, so a creator is never left without a key.
ALTER TABLE public.creator_profiles
    ALTER COLUMN overlay_key
    SET DEFAULT translate(encode(gen_random_bytes(32), 'base64'), '+/=', '-_');

-- Enforce presence and uniqueness only once the backfill has run.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.creator_profiles WHERE overlay_key IS NULL) THEN
        RAISE EXCEPTION
            'overlay_key backfill incomplete; refusing to add NOT NULL';
    END IF;

    ALTER TABLE public.creator_profiles
        ALTER COLUMN overlay_key SET NOT NULL;
EXCEPTION
    WHEN duplicate_object OR invalid_table_definition THEN
        NULL; -- already NOT NULL
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS creator_profiles_overlay_key_key
    ON public.creator_profiles (overlay_key);

COMMENT ON COLUMN public.creator_profiles.overlay_key IS
'Secret credential embedded in the OBS browser-source URL. Authorises polling and claiming this creator''s overlay events. Rotatable. Never exposed through public_creator_profiles.';

-- ---------------------------------------------------------------------------
-- 3. updated_at maintenance
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.touch_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    NEW.updated_at := pg_catalog.now();
    RETURN NEW;
END;
$$;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger
         WHERE tgname = 'creator_submissions_touch_updated_at'
    ) THEN
        CREATE TRIGGER creator_submissions_touch_updated_at
            BEFORE UPDATE ON public.creator_submissions
            FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger
         WHERE tgname = 'creator_profiles_touch_updated_at'
    ) THEN
        CREATE TRIGGER creator_profiles_touch_updated_at
            BEFORE UPDATE ON public.creator_profiles
            FOR EACH ROW EXECUTE FUNCTION public.touch_updated_at();
    END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 4. Atomic event claiming
-- ---------------------------------------------------------------------------
-- FOR UPDATE SKIP LOCKED is what makes two concurrent browser sources safe:
-- each takes a different row rather than contending for the same one.
CREATE OR REPLACE FUNCTION public.claim_next_overlay_event(p_creator_id uuid)
RETURNS SETOF public.creator_submissions
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
    UPDATE public.creator_submissions AS cs
       SET status = 'processing'
     WHERE cs.id = (
           SELECT inner_cs.id
             FROM public.creator_submissions AS inner_cs
            WHERE inner_cs.creator_id     = p_creator_id
              AND inner_cs.payment_status = 'paid'
              AND inner_cs.status         = 'pending'
            ORDER BY inner_cs.created_at
            FOR UPDATE SKIP LOCKED
            LIMIT 1
           )
    RETURNING cs.*;
$$;

REVOKE ALL ON FUNCTION public.claim_next_overlay_event(uuid) FROM PUBLIC;
-- Called only by the server with the service-role key. anon and authenticated
-- are deliberately not granted: claiming is not a viewer or creator action.

COMMENT ON FUNCTION public.claim_next_overlay_event(uuid) IS
'Atomically moves the oldest paid+pending submission for a creator to processing and returns it. Uses FOR UPDATE SKIP LOCKED so concurrent pollers never receive the same event.';

-- ---------------------------------------------------------------------------
-- 5. Stale processing recovery
-- ---------------------------------------------------------------------------
-- An OBS source that crashes mid-alert leaves a row in 'processing' forever,
-- which blocks nothing structurally but loses the alert. One retry is allowed,
-- then the row is failed so it stops being reconsidered.
CREATE OR REPLACE FUNCTION public.recover_stale_overlay_events(
    p_creator_id  uuid,
    p_stale_before timestamptz
)
RETURNS integer
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_requeued integer := 0;
    v_failed   integer := 0;
BEGIN
    WITH stale AS (
        SELECT cs.id
          FROM public.creator_submissions AS cs
         WHERE cs.creator_id     = p_creator_id
           AND cs.payment_status = 'paid'
           AND cs.status         = 'processing'
           AND cs.updated_at     < p_stale_before
           AND COALESCE((cs.metadata->>'reclaimed_once')::boolean, false) = false
         ORDER BY cs.updated_at
         LIMIT 5
         FOR UPDATE SKIP LOCKED
    )
    UPDATE public.creator_submissions AS cs
       SET status   = 'pending',
           metadata = COALESCE(cs.metadata, '{}'::jsonb)
                      || pg_catalog.jsonb_build_object(
                             'reclaimed_once',    true,
                             'stale_recovery_at', pg_catalog.to_char(
                                 pg_catalog.now(), 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
                         )
      FROM stale
     WHERE cs.id = stale.id;

    GET DIAGNOSTICS v_requeued = ROW_COUNT;

    WITH wedged AS (
        SELECT cs.id
          FROM public.creator_submissions AS cs
         WHERE cs.creator_id     = p_creator_id
           AND cs.payment_status = 'paid'
           AND cs.status         = 'processing'
           AND cs.updated_at     < p_stale_before
           AND COALESCE((cs.metadata->>'reclaimed_once')::boolean, false) = true
         ORDER BY cs.updated_at
         LIMIT 5
         FOR UPDATE SKIP LOCKED
    )
    UPDATE public.creator_submissions AS cs
       SET status   = 'failed',
           metadata = COALESCE(cs.metadata, '{}'::jsonb)
                      || pg_catalog.jsonb_build_object(
                             'playback_error',
                             'Processing timed out: the OBS browser source did not report back.')
      FROM wedged
     WHERE cs.id = wedged.id;

    GET DIAGNOSTICS v_failed = ROW_COUNT;

    RETURN v_requeued + v_failed;
END;
$$;

REVOKE ALL ON FUNCTION public.recover_stale_overlay_events(uuid, timestamptz) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 6. Event completion
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.complete_overlay_event(
    p_submission_id  uuid,
    p_next_status    text,
    p_playback_error text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_updated integer;
BEGIN
    IF p_next_status NOT IN ('completed', 'failed') THEN
        RAISE EXCEPTION 'Invalid overlay completion status: %', p_next_status;
    END IF;

    UPDATE public.creator_submissions AS cs
       SET status   = p_next_status,
           metadata = CASE
                        WHEN p_playback_error IS NULL
                          THEN COALESCE(cs.metadata, '{}'::jsonb)
                        ELSE COALESCE(cs.metadata, '{}'::jsonb)
                             || pg_catalog.jsonb_build_object(
                                   'playback_error',
                                   pg_catalog.left(p_playback_error, 500))
                      END
     WHERE cs.id = p_submission_id
       -- Only a row still in 'processing' may transition. This is the guard
       -- that makes a replayed completion report a no-op.
       AND cs.status = 'processing';

    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

REVOKE ALL ON FUNCTION public.complete_overlay_event(uuid, text, text) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Rollback
-- ---------------------------------------------------------------------------
-- DROP FUNCTION IF EXISTS public.complete_overlay_event(uuid, text, text);
-- DROP FUNCTION IF EXISTS public.recover_stale_overlay_events(uuid, timestamptz);
-- DROP FUNCTION IF EXISTS public.claim_next_overlay_event(uuid);
-- DROP TRIGGER IF EXISTS creator_submissions_touch_updated_at ON public.creator_submissions;
-- DROP TRIGGER IF EXISTS creator_profiles_touch_updated_at   ON public.creator_profiles;
-- DROP FUNCTION IF EXISTS public.touch_updated_at();
-- DROP INDEX IF EXISTS public.creator_profiles_overlay_key_key;
-- ALTER TABLE public.creator_profiles DROP COLUMN IF EXISTS overlay_key;
-- Leaving overlay_theme in place is intentional: dropping it loses creator
-- settings. Remove it manually only if the column was not present before 0002.


-- >>>>>>>>>>>>>>>> 0003_ai_generation_claims.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0003  Single-use ledger for paid AI generations
-- =============================================================================
-- Purpose
--   Make a payment redeemable for exactly one billable AI generation.
--
-- The hole this closes
--   /api/stickers/generate accepted a payment token and generated an image,
--   with no record that the payment had been spent. A payment token is valid
--   for 15 minutes, so one ₹30 payment could be replayed for as many DALL-E
--   images as fit in that window — each one billed to the platform's OpenAI
--   account. /api/tts had no payment check at all.
--
--   Rate limiting alone does not fix this: an in-process limiter is per
--   instance, and the attacker controls request timing. A uniqueness constraint
--   in the database is the only bound that holds.
--
-- Safety
--   Idempotent. Creates one new table. Touches no existing data.
-- =============================================================================

CREATE TABLE IF NOT EXISTS public.ai_generation_claims (
    razorpay_payment_id text        NOT NULL,
    kind                text        NOT NULL,
    creator_id          uuid        NOT NULL
                                    REFERENCES public.creator_profiles(id)
                                    ON DELETE CASCADE,
    created_at          timestamptz NOT NULL DEFAULT now(),

    -- One claim per payment per kind. A viewer who paid for a sticker gets one
    -- image; the text-to-speech rendering of that same submission is a separate
    -- kind and so is permitted once as well.
    CONSTRAINT ai_generation_claims_pkey
        PRIMARY KEY (razorpay_payment_id, kind),
    CONSTRAINT ai_generation_claims_kind_check
        CHECK (kind IN ('stickers', 'tts'))
);

COMMENT ON TABLE public.ai_generation_claims IS
'Single-use ledger: one row per (payment, generation kind). Inserted before the billable upstream call, so a replayed payment token hits the primary key instead of the OpenAI account.';

-- Operational housekeeping: claims older than a day are only of audit interest.
CREATE INDEX IF NOT EXISTS ai_generation_claims_created_at_idx
    ON public.ai_generation_claims (created_at);

-- No RLS policies are defined, and RLS is enabled, so anon and authenticated
-- have no access at all. The table is written exclusively by the server with
-- the service-role key.
ALTER TABLE public.ai_generation_claims ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.ai_generation_claims FROM anon, authenticated;

-- ---------------------------------------------------------------------------
-- Claim function
-- ---------------------------------------------------------------------------
-- Returns true when this call won the claim, false when it was already taken.
-- The ON CONFLICT DO NOTHING plus RETURNING makes the check and the insert one
-- atomic statement, so two concurrent requests cannot both win.
CREATE OR REPLACE FUNCTION public.claim_ai_generation(
    p_razorpay_payment_id text,
    p_kind                text,
    p_creator_id          uuid
)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_inserted integer;
BEGIN
    IF p_kind NOT IN ('stickers', 'tts') THEN
        RAISE EXCEPTION 'Unknown AI generation kind: %', p_kind;
    END IF;

    INSERT INTO public.ai_generation_claims
        (razorpay_payment_id, kind, creator_id)
    VALUES
        (p_razorpay_payment_id, p_kind, p_creator_id)
    ON CONFLICT (razorpay_payment_id, kind) DO NOTHING;

    GET DIAGNOSTICS v_inserted = ROW_COUNT;
    RETURN v_inserted = 1;
END;
$$;

REVOKE ALL ON FUNCTION public.claim_ai_generation(text, text, uuid) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Rollback
-- ---------------------------------------------------------------------------
-- DROP FUNCTION IF EXISTS public.claim_ai_generation(text, text, uuid);
-- DROP TABLE IF EXISTS public.ai_generation_claims;


-- >>>>>>>>>>>>>>>> 0004_rls_hardening.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0004  RLS and storage hardening
-- =============================================================================
-- Purpose
--   Close the access gaps a live audit of the previous deployment found, and
--   lock creator_submissions down now that no cookie-less client needs to
--   write to it.
--
-- READ THIS BEFORE RUNNING
--   Permissive RLS policies are OR-ed together. Adding a strict policy does
--   NOT close a leak while an older permissive policy survives on the same
--   table, command and role. Run supabase/audit/rls_audit.sql first, identify
--   every existing policy by name, and drop the permissive ones. The DROP
--   statements for them are left commented out below because their names are
--   environment-specific and guessing them would either fail or drop the wrong
--   thing.
--
-- Safety
--   Each policy is created only if absent. No table is dropped or recreated and
--   no row data is modified. The one behavioural change to watch is
--   creator_submissions: anon loses all access. That is intended, and the
--   application no longer needs it, but confirm the server has
--   SUPABASE_SERVICE_ROLE_KEY configured before applying, or viewer submissions
--   will begin failing.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. creator_submissions — no anon access at all
-- ---------------------------------------------------------------------------
-- Previously the viewer submission insert and the OBS claim update both ran
-- through a cookie-backed client with no session, i.e. as anon, which means
-- anon held INSERT and UPDATE on this table. Those paths now use the
-- service-role key, so anon needs nothing here.
ALTER TABLE public.creator_submissions ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.creator_submissions FROM anon;

DO $$
BEGIN
    -- A creator may read their own submissions. That is the dashboard,
    -- earnings and analytics pages.
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public'
           AND tablename  = 'creator_submissions'
           AND policyname = 'creator_submissions_owner_select'
    ) THEN
        CREATE POLICY creator_submissions_owner_select
            ON public.creator_submissions
            FOR SELECT TO authenticated
            USING (auth.uid() = creator_id);
    END IF;

    -- A creator may NOT insert, update or delete submissions. Submissions are
    -- created only after server-verified payment, and their status is advanced
    -- only by the overlay functions. Granting a creator UPDATE would let them
    -- mark an unpaid submission paid.
END $$;

-- ---------------------------------------------------------------------------
-- 2. soundboard_sounds — fix the cross-creator read leak
-- ---------------------------------------------------------------------------
-- Audit finding: anonymous queries returned enabled=true rows belonging to
-- creators whose public_page_enabled was not true.
ALTER TABLE public.soundboard_sounds ENABLE ROW LEVEL SECURITY;

-- Drop the permissive policy the audit identifies, e.g.:
-- DROP POLICY IF EXISTS "<permissive_select_policy_name>" ON public.soundboard_sounds;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public' AND tablename = 'soundboard_sounds'
           AND policyname = 'soundboard_sounds_anon_public_select'
    ) THEN
        CREATE POLICY soundboard_sounds_anon_public_select
            ON public.soundboard_sounds
            FOR SELECT TO anon
            USING (
                enabled = true
                AND (
                    creator_id IS NULL
                    OR EXISTS (
                        SELECT 1 FROM public.creator_profiles cp
                         WHERE cp.id = soundboard_sounds.creator_id
                           AND cp.public_page_enabled = true
                    )
                )
            );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public' AND tablename = 'soundboard_sounds'
           AND policyname = 'soundboard_sounds_auth_select'
    ) THEN
        CREATE POLICY soundboard_sounds_auth_select
            ON public.soundboard_sounds
            FOR SELECT TO authenticated
            USING (
                auth.uid() = creator_id
                OR (
                    enabled = true
                    AND (
                        creator_id IS NULL
                        OR EXISTS (
                            SELECT 1 FROM public.creator_profiles cp
                             WHERE cp.id = soundboard_sounds.creator_id
                               AND cp.public_page_enabled = true
                        )
                    )
                )
            );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public' AND tablename = 'soundboard_sounds'
           AND policyname = 'soundboard_sounds_owner_insert'
    ) THEN
        CREATE POLICY soundboard_sounds_owner_insert
            ON public.soundboard_sounds
            FOR INSERT TO authenticated
            WITH CHECK (creator_id IS NOT NULL AND auth.uid() = creator_id);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public' AND tablename = 'soundboard_sounds'
           AND policyname = 'soundboard_sounds_owner_update'
    ) THEN
        CREATE POLICY soundboard_sounds_owner_update
            ON public.soundboard_sounds
            FOR UPDATE TO authenticated
            USING (auth.uid() = creator_id)
            WITH CHECK (auth.uid() = creator_id);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public' AND tablename = 'soundboard_sounds'
           AND policyname = 'soundboard_sounds_owner_delete'
    ) THEN
        CREATE POLICY soundboard_sounds_owner_delete
            ON public.soundboard_sounds
            FOR DELETE TO authenticated
            USING (auth.uid() = creator_id);
    END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 3. creator_interactions — owner only; viewers read via the RPC
-- ---------------------------------------------------------------------------
ALTER TABLE public.creator_interactions ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.creator_interactions FROM anon;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public' AND tablename = 'creator_interactions'
           AND policyname = 'creator_interactions_owner_isolation'
    ) THEN
        CREATE POLICY creator_interactions_owner_isolation
            ON public.creator_interactions
            FOR ALL TO authenticated
            USING (auth.uid() = creator_id)
            WITH CHECK (auth.uid() = creator_id);
    END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 4. creator_profiles — owner isolation, and overlay_key stays secret
-- ---------------------------------------------------------------------------
ALTER TABLE public.creator_profiles ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public' AND tablename = 'creator_profiles'
           AND policyname = 'creator_profiles_owner_select'
    ) THEN
        CREATE POLICY creator_profiles_owner_select
            ON public.creator_profiles
            FOR SELECT TO authenticated
            USING (auth.uid() = id OR public_page_enabled = true);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public' AND tablename = 'creator_profiles'
           AND policyname = 'creator_profiles_owner_update'
    ) THEN
        CREATE POLICY creator_profiles_owner_update
            ON public.creator_profiles
            FOR UPDATE TO authenticated
            USING (auth.uid() = id)
            WITH CHECK (auth.uid() = id);
    END IF;
END $$;

-- An authenticated creator visiting another creator's public page evaluates
-- this table's RLS, because public_creator_profiles uses security_invoker. The
-- SELECT policy above therefore exposes every column of a public profile to any
-- signed-in user, including email and overlay_key. Column grants close that.
REVOKE SELECT (email, overlay_key) ON public.creator_profiles FROM authenticated;
-- NOTE: no blanket "REVOKE ALL ... FROM anon" here. public_creator_profiles
-- is a security_invoker view, so anon needs column-level SELECT on the public
-- columns of this table for public pages to work. The live project grants
-- exactly those columns (see 0000_live_schema_alignment.sql); a blanket revoke
-- removed them and broke every public creator page.

-- anon reads public profiles exclusively through the view.
GRANT SELECT ON public.public_creator_profiles TO anon, authenticated;

-- Confirm the view does not select overlay_key or email. If it does, recreate
-- it without them — the audit script prints its definition.
DO $$
DECLARE
    v_definition text;
BEGIN
    SELECT pg_get_viewdef(c.oid, true) INTO v_definition
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND c.relname = 'public_creator_profiles';

    IF v_definition IS NULL THEN
        RAISE WARNING
            'public_creator_profiles view not found; create it before serving public pages';
    ELSIF v_definition ILIKE '%overlay_key%' OR v_definition ILIKE '%email%' THEN
        RAISE EXCEPTION
            'public_creator_profiles exposes overlay_key or email; recreate the view without them before continuing';
    END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 5. creator_youtube_tokens — OAuth refresh tokens, owner only
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.creator_youtube_tokens (
    creator_id    uuid PRIMARY KEY
                  REFERENCES public.creator_profiles(id) ON DELETE CASCADE,
    access_token  text,
    refresh_token text,
    expires_at    timestamptz,
    updated_at    timestamptz DEFAULT now()
);

ALTER TABLE public.creator_youtube_tokens ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.creator_youtube_tokens FROM anon;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE tablename = 'creator_youtube_tokens'
           AND policyname = 'creator_tokens_isolation'
    ) THEN
        CREATE POLICY creator_tokens_isolation
            ON public.creator_youtube_tokens
            FOR ALL TO authenticated
            USING (auth.uid() = creator_id)
            WITH CHECK (auth.uid() = creator_id);
    END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 6. interaction_pricing — read-only reference data
-- ---------------------------------------------------------------------------
ALTER TABLE public.interaction_pricing ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'public' AND tablename = 'interaction_pricing'
           AND policyname = 'interaction_pricing_read_all'
    ) THEN
        CREATE POLICY interaction_pricing_read_all
            ON public.interaction_pricing
            FOR SELECT TO anon, authenticated
            USING (true);
    END IF;
END $$;

REVOKE INSERT, UPDATE, DELETE ON public.interaction_pricing FROM anon, authenticated;

-- ---------------------------------------------------------------------------
-- 7. Storage policies
-- ---------------------------------------------------------------------------
-- Audit finding: anon could call storage.from('interaction-audio').list('') and
-- enumerate top-level folder names, which are creator_id UUIDs.
--
-- Two changes close it:
--   a) Viewers no longer upload directly from the browser. The server issues a
--      signed upload URL scoped to one object path, so anon needs no INSERT on
--      the bucket at all.
--   b) anon gets no SELECT, so listing returns nothing. Playback uses
--      server-minted signed URLs, which do not consult RLS.
--
-- Review the existing policies with the audit script and drop the permissive
-- ones before relying on these.

DO $$
BEGIN
    -- A creator may read and manage objects under their own folder.
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'storage' AND tablename = 'objects'
           AND policyname = 'interaction_audio_owner_access'
    ) THEN
        CREATE POLICY interaction_audio_owner_access
            ON storage.objects
            FOR SELECT TO authenticated
            USING (
                bucket_id = 'interaction-audio'
                AND (storage.foldername(name))[1] = auth.uid()::text
            );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'storage' AND tablename = 'objects'
           AND policyname = 'soundboard_audio_owner_write'
    ) THEN
        CREATE POLICY soundboard_audio_owner_write
            ON storage.objects
            FOR INSERT TO authenticated
            WITH CHECK (
                bucket_id = 'soundboard-audio'
                AND (storage.foldername(name))[1] = auth.uid()::text
            );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'storage' AND tablename = 'objects'
           AND policyname = 'soundboard_audio_owner_select'
    ) THEN
        CREATE POLICY soundboard_audio_owner_select
            ON storage.objects
            FOR SELECT TO authenticated
            USING (
                bucket_id = 'soundboard-audio'
                AND (storage.foldername(name))[1] = auth.uid()::text
            );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
         WHERE schemaname = 'storage' AND tablename = 'objects'
           AND policyname = 'soundboard_audio_owner_delete'
    ) THEN
        CREATE POLICY soundboard_audio_owner_delete
            ON storage.objects
            FOR DELETE TO authenticated
            USING (
                bucket_id = 'soundboard-audio'
                AND (storage.foldername(name))[1] = auth.uid()::text
            );
    END IF;
END $$;

-- Verify bucket privacy. soundboard-audio and interaction-audio must stay
-- private: playback is by signed URL only.
DO $$
DECLARE
    v_public_buckets text;
BEGIN
    SELECT string_agg(id, ', ')
      INTO v_public_buckets
      FROM storage.buckets
     WHERE id IN ('soundboard-audio', 'interaction-audio')
       AND public = true;

    IF v_public_buckets IS NOT NULL THEN
        RAISE EXCEPTION
            'Buckets must not be public: %. Set public = false before continuing.',
            v_public_buckets;
    END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Rollback
-- ---------------------------------------------------------------------------
-- Dropping these policies re-opens the audited leaks. Restore the previous
-- permissive policies by name from the audit output captured before applying,
-- rather than by dropping these and leaving the tables with no policy at all —
-- with RLS enabled and no policy, legitimate creator access breaks too.


-- >>>>>>>>>>>>>>>> 0005_get_public_interactions.sql >>>>>>>>>>>>>>>>
-- ==============================================================================
-- StreamLounge: Secure Public Interaction Access RPC
-- File: supabase/migrations/0005_get_public_interactions.sql
-- Status: Idempotent (CREATE OR REPLACE). Safe to re-run.
--
-- Carried forward from the previous implementation essentially unchanged: this
-- function was the one piece of the original security model that was already
-- correct. It is the ONLY public read path for interaction configuration now --
-- the application's direct-table fallback, which bypassed this function's
-- public-page gate whenever the RPC reported an interaction disabled, has been
-- removed.
--
-- Objective:
-- Safely allow public/anonymous viewers to retrieve only the interaction data
-- required for public creator pages (/[username]), without exposing private
-- creator settings, credentials, internal IDs, or timestamps.
--
-- Hardened Security & Isolation Model:
-- 1. Empty search_path: 'SET search_path = '''' enforces total immunity against
--    search-path hijacking in SECURITY DEFINER contexts. System functions and
--    schema tables are explicitly qualified. Special SQL forms (e.g. COALESCE)
--    and catalog functions (e.g. pg_catalog.btrim) use valid PostgreSQL syntax.
-- 2. Strict Unambiguous Username Resolution (UUID-Safe, No min(uuid)):
--    Because case-insensitive uniqueness on 'creator_profiles.username' cannot
--    be verified from available metadata, the function requires an unambiguous match:
--      a) Priority 1: Exact case match.
--         - If exactly 1 profile matches, verify 'public_page_enabled = true'.
--           If disabled, return no rows immediately (do NOT fall back to another creator).
--         - If more than 1 profile matches exact case -> ambiguous, return no rows.
--      b) Priority 2: If 0 exact matches, attempt case-insensitive match.
--         - If exactly 1 profile matches, verify 'public_page_enabled = true'.
--           If disabled, return no rows.
--         - If 0 or >1 profiles match case-insensitively (e.g. case-only duplicates
--           like 'Aryan' and 'aryan') -> ambiguous, return no rows.
--      c) Interaction rows are queried strictly for the resolved single creator_id.
-- 3. Strict public gate: Only creator profiles with 'public_page_enabled = true'
--    can match. Private or non-existent creators return zero rows.
-- 4. Enabled & allowlisted interactions only:
--    - Filters strictly on 'ci.enabled = true'.
--    - Enforces explicit allowlist of supported public interaction types:
--      ('text', 'audio', 'soundboard', 'stickers', 'spin_wheel', 'tasks').
--      Any internal, draft, or unknown interaction types are rejected.
-- 5. Value-level validation for tasks & options: The raw 'settings' JSONB column is
--    never returned. Legacy objects are supported by extracting only recognized
--    text fields ('task', 'label', 'name', 'text'), but returned values are
--    strictly plain string primitives (no arbitrary JSON objects, nested keys, or
--    internal configs).
-- 6. Strict column allowlist:
--      - interaction_type (text)
--      - price (numeric)
--      - enabled (boolean)
--      - tasks (jsonb array of strings)
--      - options (jsonb array of strings)
-- 7. Least-privilege execution: Execution is explicitly REVOKED from PUBLIC and
--    GRANTED only to 'anon' (unauthenticated viewers) and 'authenticated' roles.
-- ==============================================================================

CREATE OR REPLACE FUNCTION public.get_public_interactions(p_username text)
RETURNS TABLE (
    interaction_type text,
    price numeric,
    enabled boolean,
    tasks jsonb,
    options jsonb
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_clean_username text;
    v_exact_count integer;
    v_ci_count integer;
    v_creator_id uuid;
    v_public_enabled boolean;
BEGIN
    -- Guard: Return empty result set immediately if username parameter is null or blank
    IF p_username IS NULL OR pg_catalog.btrim(p_username) = '' THEN
        RETURN;
    END IF;

    v_clean_username := pg_catalog.btrim(p_username);

    -- Priority 1: Check for exact case matches across all profiles
    SELECT pg_catalog.count(*)
      INTO v_exact_count
      FROM public.creator_profiles cp
     WHERE cp.username = v_clean_username;

    IF v_exact_count = 1 THEN
        -- Exactly one exact match: verify public_page_enabled
        SELECT cp.id, cp.public_page_enabled
          INTO v_creator_id, v_public_enabled
          FROM public.creator_profiles cp
         WHERE cp.username = v_clean_username;

        -- If the matching profile has disabled public page, abort (do NOT fall through to another creator)
        IF v_public_enabled IS NOT TRUE THEN
            RETURN;
        END IF;

    ELSIF v_exact_count > 1 THEN
        -- Multiple profiles share the exact same username -> ambiguous, return no rows
        RETURN;

    ELSE
        -- Priority 2: No exact match found; attempt case-insensitive lookup
        SELECT pg_catalog.count(*)
          INTO v_ci_count
          FROM public.creator_profiles cp
         WHERE pg_catalog.lower(cp.username) = pg_catalog.lower(v_clean_username);

        IF v_ci_count = 1 THEN
            -- Exactly one case-insensitive match: verify public_page_enabled
            SELECT cp.id, cp.public_page_enabled
              INTO v_creator_id, v_public_enabled
              FROM public.creator_profiles cp
             WHERE pg_catalog.lower(cp.username) = pg_catalog.lower(v_clean_username);

            IF v_public_enabled IS NOT TRUE THEN
                RETURN;
            END IF;
        ELSE
            -- Either 0 matches or multiple case-only duplicates -> ambiguous or not found, return no rows
            RETURN;
        END IF;
    END IF;

    -- At this point, v_creator_id is guaranteed to belong to exactly ONE unambiguous public creator
    -- with public_page_enabled = true.
    -- Return sanitized interactions strictly for this single creator.
    RETURN QUERY
    SELECT
        ci.interaction_type::text,
        ci.price::numeric,
        ci.enabled::boolean,
        -- Extract and validate tasks: GUARANTEED JSON array containing only string primitives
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
        -- Extract and validate wheel options: GUARANTEED JSON array containing only string primitives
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
$$;

-- Revoke default public execution privileges
REVOKE ALL ON FUNCTION public.get_public_interactions(text) FROM PUBLIC;

-- Grant execution to unauthenticated (anon) and authenticated viewers
GRANT EXECUTE ON FUNCTION public.get_public_interactions(text) TO anon, authenticated;

-- Ensure standard administrative ownership for SECURITY DEFINER execution in Supabase
-- Note: In standard Supabase projects, the administrative database role is 'postgres'.
-- If your environment uses a different admin role (e.g. 'supabase_admin'), adjust accordingly.
ALTER FUNCTION public.get_public_interactions(text) OWNER TO postgres;

-- Document function purpose in PostgreSQL catalog
COMMENT ON FUNCTION public.get_public_interactions(text) IS
'Returns sanitized public interaction configuration for an unambiguous public creator. Enforces empty search_path, strict UUID-safe single-creator resolution (returning no rows for ambiguous matches or disabled profiles), enabled and allowlisted interaction filtering, and validates that tasks and options contain only clean string arrays.';


-- >>>>>>>>>>>>>>>> 0006_profile_bootstrap.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0006  Create a creator profile on signup
-- =============================================================================
-- Purpose
--   Guarantee that every authenticated user has a `creator_profiles` row.
--
-- Why
--   The signup page calls `supabase.auth.signUp` and nothing else. If the live
--   project has no trigger doing this, a brand-new creator signs in to a
--   dashboard with no profile, and every page that reads their profile shows an
--   error. If the project DOES already have such a trigger, this one is
--   harmless — see below.
--
-- Safety
--   Idempotent, and safe alongside an existing equivalent trigger: the insert
--   is ON CONFLICT DO NOTHING against the primary key, so whichever trigger
--   runs second is a no-op. Nothing is dropped and no existing row is modified.
--
-- Pre-flight
--   List the triggers already on auth.users before applying, so you know what
--   you are adding to:
--
--     SELECT tgname, pg_get_triggerdef(oid)
--       FROM pg_trigger
--      WHERE tgrelid = 'auth.users'::regclass AND NOT tgisinternal;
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
        -- The signup form passes creator_name through to user metadata.
        -- Falling back to the email local part means the dashboard always has
        -- something to display.
        COALESCE(
            NULLIF(pg_catalog.btrim(NEW.raw_user_meta_data->>'creator_name'), ''),
            pg_catalog.split_part(NEW.email, '@', 1)
        )
    )
    ON CONFLICT (id) DO NOTHING;

    RETURN NEW;
END;
$$;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger
         WHERE tgname = 'streamlounge_create_creator_profile'
           AND tgrelid = 'auth.users'::regclass
    ) THEN
        CREATE TRIGGER streamlounge_create_creator_profile
            AFTER INSERT ON auth.users
            FOR EACH ROW
            EXECUTE FUNCTION public.create_creator_profile_for_new_user();
    END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Backfill: existing users with no profile row
-- ---------------------------------------------------------------------------
INSERT INTO public.creator_profiles (id, email, creator_name)
SELECT
    u.id,
    u.email,
    COALESCE(
        NULLIF(btrim(u.raw_user_meta_data->>'creator_name'), ''),
        split_part(u.email, '@', 1)
    )
  FROM auth.users AS u
  LEFT JOIN public.creator_profiles AS cp ON cp.id = u.id
 WHERE cp.id IS NULL
ON CONFLICT (id) DO NOTHING;

-- ---------------------------------------------------------------------------
-- Seed the platform pricing floor, if it is empty
-- ---------------------------------------------------------------------------
-- The application falls back to the values in lib/interactions/registry.ts when
-- a row is missing, and logs that it did. Seeding keeps the database as the
-- source of truth. Existing rows are left untouched.
INSERT INTO public.interaction_pricing (interaction_type, minimum_price)
VALUES
    ('text',       10),
    ('audio',      20),
    ('soundboard', 15),
    ('stickers',   30),
    ('spin_wheel', 25),
    ('tasks',      25)
ON CONFLICT (interaction_type) DO NOTHING;

-- ---------------------------------------------------------------------------
-- Rollback
-- ---------------------------------------------------------------------------
-- DROP TRIGGER IF EXISTS streamlounge_create_creator_profile ON auth.users;
-- DROP FUNCTION IF EXISTS public.create_creator_profile_for_new_user();
-- The backfilled profile rows and seeded pricing are left in place: deleting
-- them would remove real creator accounts and pricing configuration.


-- >>>>>>>>>>>>>>>> 0007_sticker_images_bucket.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0007  Private bucket for generated AI stickers
-- =============================================================================
-- /api/stickers/generate used to return the image to the viewer's browser only.
-- Nothing stored it, so the OBS overlay had no image to show for a paid
-- sticker. The route now uploads each image to this bucket at
-- '<creator_id>/<razorpay_payment_id>.png', and the overlay receives a
-- short-lived signed URL for it.
--
-- No storage policies are created: anon and authenticated get no access, and
-- only the server (service role) reads or writes this bucket.
--
-- Safety: idempotent. Creates or tightens one bucket; touches no other data.
-- =============================================================================

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('sticker-images', 'sticker-images', false, 8388608, ARRAY['image/png'])
ON CONFLICT (id) DO UPDATE
   SET public             = false,
       file_size_limit    = EXCLUDED.file_size_limit,
       allowed_mime_types = EXCLUDED.allowed_mime_types;


-- >>>>>>>>>>>>>>>> 0008_payments_ledger.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0008  Payments, immutable ledger, refunds, disputes, payouts, admin audit
-- =============================================================================
-- Money is stored as integer paise (bigint). No floating point anywhere.
--
-- Model
--   payments        one row per Razorpay payment, with the fee split frozen at
--                   capture time (the fee rate in force then, not now).
--   ledger_entries  append-only. Every money movement is a set of entries
--                   whose amounts sum to the movement. Entries are never
--                   updated or deleted (enforced by trigger); a correction is a
--                   new, audited 'adjustment' entry.
--   webhook_events  every verified Razorpay webhook, keyed by Razorpay's event
--                   id, so a replayed event is detected and ignored.
--   refunds / disputes / payouts   provider objects mirrored for reporting.
--   admin_users / admin_audit_log  owner/admin roles and an immutable audit
--                   trail of every privileged action.
--
-- Creator balance
--   A creator entry becomes withdrawable at `available_at` (capture time plus
--   the settlement hold). Payout requests reserve balance immediately; a
--   failed or cancelled payout releases it. "completed" is only ever set from
--   a provider confirmation (see sl_set_payout_status).
--
-- Fee split (frozen per payment, configurable in platform_settings)
--   platform_fee   = round(gross * platform_fee_bps / 10000)
--   gateway fee    = Razorpay's actual fee + GST on it, read from the captured
--                    payment entity
--   bearer 'platform' (default): creator = gross - platform_fee
--                                platform keeps platform_fee - gateway fee
--   bearer 'creator':            creator = gross - platform_fee - gateway fee
--
-- Safety: additive only. Creates new tables/functions; changes no existing
-- table. Idempotent.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Platform settings (single row). Owner-editable through the admin panel only.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.platform_settings (
  id                      boolean PRIMARY KEY DEFAULT true CHECK (id),
  platform_fee_bps        integer NOT NULL DEFAULT 1000 CHECK (platform_fee_bps BETWEEN 0 AND 5000),
  gateway_fee_bearer      text    NOT NULL DEFAULT 'platform' CHECK (gateway_fee_bearer IN ('platform','creator')),
  settlement_hold_days    integer NOT NULL DEFAULT 7 CHECK (settlement_hold_days BETWEEN 0 AND 60),
  min_payout_paise        bigint  NOT NULL DEFAULT 50000 CHECK (min_payout_paise >= 100),
  message_limit_default   integer NOT NULL DEFAULT 50 CHECK (message_limit_default BETWEEN 10 AND 500),
  message_limit_min       integer NOT NULL DEFAULT 10 CHECK (message_limit_min >= 1),
  message_limit_max       integer NOT NULL DEFAULT 200 CHECK (message_limit_max <= 500),
  -- LoungePoints (see 0010). Points per whole rupee paid, and redemption rate.
  points_per_rupee        integer NOT NULL DEFAULT 1 CHECK (points_per_rupee BETWEEN 0 AND 100),
  points_per_redemption   integer NOT NULL DEFAULT 1000 CHECK (points_per_redemption > 0),
  redemption_value_paise  bigint  NOT NULL DEFAULT 1000 CHECK (redemption_value_paise >= 0),
  points_enabled          boolean NOT NULL DEFAULT false,
  updated_at              timestamptz NOT NULL DEFAULT now(),
  updated_by              uuid
);
INSERT INTO public.platform_settings (id) VALUES (true) ON CONFLICT (id) DO NOTHING;
ALTER TABLE public.platform_settings ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS platform_settings_public_read ON public.platform_settings;
CREATE POLICY platform_settings_public_read ON public.platform_settings FOR SELECT TO anon, authenticated USING (true);
REVOKE ALL ON public.platform_settings FROM anon, authenticated;
-- Fees are disclosed publicly on purpose: creators must see them before pricing.
GRANT SELECT (platform_fee_bps, gateway_fee_bearer, settlement_hold_days, min_payout_paise,
              message_limit_default, message_limit_min, message_limit_max,
              points_per_rupee, points_per_redemption, redemption_value_paise, points_enabled)
  ON public.platform_settings TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- Admin roles and audit log
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.admin_users (
  user_id     uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  role        text NOT NULL CHECK (role IN ('owner','admin')),
  granted_at  timestamptz NOT NULL DEFAULT now(),
  granted_by  text NOT NULL,
  revoked_at  timestamptz
);
ALTER TABLE public.admin_users ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.admin_users FROM anon, authenticated;

CREATE TABLE IF NOT EXISTS public.admin_audit_log (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  admin_id    uuid,
  action      text NOT NULL,
  target_type text,
  target_id   text,
  reason      text,
  before      jsonb,
  after       jsonb,
  created_at  timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.admin_audit_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.admin_audit_log FROM anon, authenticated;

-- ---------------------------------------------------------------------------
-- Payments
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.payments (
  id                   text PRIMARY KEY CHECK (id ~ '^pay_[A-Za-z0-9]+$'),
  order_id             text NOT NULL UNIQUE,
  creator_id           uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE RESTRICT,
  submission_id        uuid REFERENCES public.creator_submissions(id) ON DELETE SET NULL,
  interaction_type     text NOT NULL,
  -- Real payer account, when the viewer was signed in. Never exposed to creators.
  viewer_user_id       uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  display_name         text NOT NULL DEFAULT 'Anonymous',
  currency             text NOT NULL DEFAULT 'INR',
  amount_paise         bigint NOT NULL CHECK (amount_paise > 0),
  platform_fee_bps     integer NOT NULL,
  gateway_fee_bearer   text NOT NULL,
  platform_fee_paise   bigint NOT NULL CHECK (platform_fee_paise >= 0),
  gateway_fee_paise    bigint NOT NULL DEFAULT 0 CHECK (gateway_fee_paise >= 0),
  gateway_tax_paise    bigint NOT NULL DEFAULT 0 CHECK (gateway_tax_paise >= 0),
  creator_share_paise  bigint NOT NULL,
  refunded_paise       bigint NOT NULL DEFAULT 0 CHECK (refunded_paise >= 0),
  status               text NOT NULL DEFAULT 'captured'
                       CHECK (status IN ('captured','partially_refunded','refunded','disputed','dispute_lost')),
  method               text,
  captured_at          timestamptz NOT NULL DEFAULT now(),
  created_at           timestamptz NOT NULL DEFAULT now(),
  updated_at           timestamptz NOT NULL DEFAULT now(),
  CHECK (refunded_paise <= amount_paise)
);
CREATE INDEX IF NOT EXISTS payments_creator_captured_idx ON public.payments (creator_id, captured_at DESC);
CREATE INDEX IF NOT EXISTS payments_viewer_idx ON public.payments (viewer_user_id) WHERE viewer_user_id IS NOT NULL;
ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.payments FROM anon, authenticated;
DROP POLICY IF EXISTS payments_creator_select ON public.payments;
CREATE POLICY payments_creator_select ON public.payments FOR SELECT TO authenticated
  USING (creator_id = (SELECT auth.uid()));
-- Creators see what they need for their dashboard; viewer_user_id is withheld.
GRANT SELECT (id, creator_id, submission_id, interaction_type, display_name, currency, amount_paise,
              platform_fee_bps, gateway_fee_bearer, platform_fee_paise, gateway_fee_paise,
              gateway_tax_paise, creator_share_paise, refunded_paise, status, method, captured_at)
  ON public.payments TO authenticated;

-- ---------------------------------------------------------------------------
-- Ledger (append-only)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.ledger_entries (
  id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  idempotency_key  text NOT NULL,
  account          text NOT NULL CHECK (account IN ('creator','platform_revenue','gateway_fees')),
  kind             text NOT NULL CHECK (kind IN ('capture','refund','dispute_hold','dispute_release','adjustment')),
  creator_id       uuid REFERENCES public.creator_profiles(id) ON DELETE RESTRICT,
  payment_id       text REFERENCES public.payments(id) ON DELETE RESTRICT,
  amount_paise     bigint NOT NULL,
  available_at     timestamptz NOT NULL DEFAULT now(),
  created_at       timestamptz NOT NULL DEFAULT now(),
  created_by       uuid,
  note             text,
  UNIQUE (idempotency_key, account)
);
CREATE INDEX IF NOT EXISTS ledger_creator_idx ON public.ledger_entries (creator_id, available_at) WHERE account = 'creator';
ALTER TABLE public.ledger_entries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ledger_entries FROM anon, authenticated;
DROP POLICY IF EXISTS ledger_creator_select ON public.ledger_entries;
CREATE POLICY ledger_creator_select ON public.ledger_entries FOR SELECT TO authenticated
  USING (account = 'creator' AND creator_id = (SELECT auth.uid()));
GRANT SELECT (id, account, kind, creator_id, payment_id, amount_paise, available_at, created_at, note)
  ON public.ledger_entries TO authenticated;

-- ---------------------------------------------------------------------------
-- Provider mirrors
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.webhook_events (
  event_id     text PRIMARY KEY,
  event        text NOT NULL,
  payload      jsonb NOT NULL,
  received_at  timestamptz NOT NULL DEFAULT now(),
  processed_at timestamptz,
  error        text
);
ALTER TABLE public.webhook_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.webhook_events FROM anon, authenticated;

CREATE TABLE IF NOT EXISTS public.refunds (
  id           text PRIMARY KEY,
  payment_id   text NOT NULL REFERENCES public.payments(id) ON DELETE RESTRICT,
  amount_paise bigint NOT NULL CHECK (amount_paise > 0),
  status       text NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.refunds ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.refunds FROM anon, authenticated;

CREATE TABLE IF NOT EXISTS public.disputes (
  id           text PRIMARY KEY,
  payment_id   text NOT NULL REFERENCES public.payments(id) ON DELETE RESTRICT,
  amount_paise bigint NOT NULL CHECK (amount_paise > 0),
  status       text NOT NULL CHECK (status IN ('open','won','lost','closed')),
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.disputes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.disputes FROM anon, authenticated;

CREATE TABLE IF NOT EXISTS public.payouts (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creator_id       uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE RESTRICT,
  amount_paise     bigint NOT NULL CHECK (amount_paise > 0),
  status           text NOT NULL DEFAULT 'requested'
                   CHECK (status IN ('requested','approved','processing','completed','failed','cancelled')),
  provider         text NOT NULL DEFAULT 'razorpay_route',
  provider_ref     text UNIQUE,
  failure_reason   text,
  requested_at     timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  completed_at     timestamptz
);
CREATE INDEX IF NOT EXISTS payouts_creator_idx ON public.payouts (creator_id, requested_at DESC);
CREATE INDEX IF NOT EXISTS payouts_status_idx ON public.payouts (status, requested_at);
ALTER TABLE public.payouts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.payouts FROM anon, authenticated;
DROP POLICY IF EXISTS payouts_creator_select ON public.payouts;
CREATE POLICY payouts_creator_select ON public.payouts FOR SELECT TO authenticated
  USING (creator_id = (SELECT auth.uid()));
GRANT SELECT (id, creator_id, amount_paise, status, failure_reason, requested_at, updated_at, completed_at)
  ON public.payouts TO authenticated;

-- ---------------------------------------------------------------------------
-- Immutability
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sl_forbid_mutation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION '% is append-only; record a new audited entry instead', TG_TABLE_NAME
    USING ERRCODE = 'insufficient_privilege';
END $$;
DROP TRIGGER IF EXISTS ledger_entries_immutable ON public.ledger_entries;
CREATE TRIGGER ledger_entries_immutable BEFORE UPDATE OR DELETE ON public.ledger_entries
  FOR EACH ROW EXECUTE FUNCTION public.sl_forbid_mutation();
DROP TRIGGER IF EXISTS admin_audit_log_immutable ON public.admin_audit_log;
CREATE TRIGGER admin_audit_log_immutable BEFORE UPDATE OR DELETE ON public.admin_audit_log
  FOR EACH ROW EXECUTE FUNCTION public.sl_forbid_mutation();

-- ---------------------------------------------------------------------------
-- Balances
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sl_creator_balance(p_creator_id uuid)
RETURNS TABLE (earned_paise bigint, pending_paise bigint, available_paise bigint,
               reserved_paise bigint, paid_out_paise bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  WITH l AS (
    SELECT coalesce(sum(amount_paise),0)::bigint AS total,
           coalesce(sum(amount_paise) FILTER (WHERE available_at > now()),0)::bigint AS pending
      FROM public.ledger_entries WHERE account = 'creator' AND creator_id = p_creator_id
  ), p AS (
    SELECT coalesce(sum(amount_paise) FILTER (WHERE status IN ('requested','approved','processing')),0)::bigint AS reserved,
           coalesce(sum(amount_paise) FILTER (WHERE status = 'completed'),0)::bigint AS paid
      FROM public.payouts WHERE creator_id = p_creator_id
  )
  SELECT l.total, greatest(l.pending, 0), (l.total - l.pending - p.reserved - p.paid), p.reserved, p.paid FROM l, p
$$;
REVOKE ALL ON FUNCTION public.sl_creator_balance(uuid) FROM PUBLIC, anon;
-- Authenticated callers may only read their own balance (checked in sl_my_balance).
CREATE OR REPLACE FUNCTION public.sl_my_balance()
RETURNS TABLE (earned_paise bigint, pending_paise bigint, available_paise bigint,
               reserved_paise bigint, paid_out_paise bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT * FROM public.sl_creator_balance((SELECT auth.uid())) WHERE (SELECT auth.uid()) IS NOT NULL
$$;
REVOKE ALL ON FUNCTION public.sl_my_balance() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sl_my_balance() TO authenticated;
REVOKE ALL ON FUNCTION public.sl_creator_balance(uuid) FROM authenticated;

-- ---------------------------------------------------------------------------
-- Capture: record a verified, captured payment exactly once.
-- Called by the server (service role) after it has fetched the payment from
-- Razorpay and validated amount, currency, order and status itself.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sl_record_payment_capture(
  p_payment_id text, p_order_id text, p_creator_id uuid, p_interaction_type text,
  p_amount_paise bigint, p_currency text, p_gateway_fee_paise bigint, p_gateway_tax_paise bigint,
  p_method text, p_viewer_user_id uuid, p_display_name text, p_submission_id uuid, p_captured_at timestamptz
) RETURNS public.payments
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  s public.platform_settings;
  existing public.payments;
  v_platform bigint; v_creator bigint; v_gw bigint; v_platform_net bigint;
  v_avail timestamptz;
  r public.payments;
BEGIN
  SELECT * INTO existing FROM public.payments WHERE id = p_payment_id;
  IF FOUND THEN
    IF existing.order_id <> p_order_id OR existing.creator_id <> p_creator_id OR existing.amount_paise <> p_amount_paise THEN
      RAISE EXCEPTION 'payment % already recorded with different details', p_payment_id USING ERRCODE = 'unique_violation';
    END IF;
    -- Late-arriving link to the submission is allowed; nothing else changes.
    IF existing.submission_id IS NULL AND p_submission_id IS NOT NULL THEN
      UPDATE public.payments SET submission_id = p_submission_id, updated_at = now() WHERE id = p_payment_id RETURNING * INTO existing;
    END IF;
    RETURN existing;
  END IF;

  SELECT * INTO s FROM public.platform_settings WHERE id;
  v_gw := coalesce(p_gateway_fee_paise,0);  -- Razorpay's fee already includes its tax
  v_platform := round(p_amount_paise * s.platform_fee_bps / 10000.0)::bigint;
  IF s.gateway_fee_bearer = 'creator' THEN
    v_creator := p_amount_paise - v_platform - v_gw;
    v_platform_net := v_platform;
  ELSE
    v_creator := p_amount_paise - v_platform;
    v_platform_net := v_platform - v_gw;
  END IF;
  v_avail := coalesce(p_captured_at, now()) + make_interval(days => s.settlement_hold_days);

  INSERT INTO public.payments (id, order_id, creator_id, submission_id, interaction_type, viewer_user_id,
      display_name, currency, amount_paise, platform_fee_bps, gateway_fee_bearer, platform_fee_paise,
      gateway_fee_paise, gateway_tax_paise, creator_share_paise, method, captured_at)
  VALUES (p_payment_id, p_order_id, p_creator_id, p_submission_id, p_interaction_type, p_viewer_user_id,
      left(coalesce(nullif(btrim(p_display_name),''),'Anonymous'), 40), upper(p_currency), p_amount_paise,
      s.platform_fee_bps, s.gateway_fee_bearer, v_platform, v_gw, coalesce(p_gateway_tax_paise,0), v_creator,
      p_method, coalesce(p_captured_at, now()))
  RETURNING * INTO r;

  INSERT INTO public.ledger_entries (idempotency_key, account, kind, creator_id, payment_id, amount_paise, available_at) VALUES
    ('capture:'||p_payment_id, 'creator',          'capture', p_creator_id, p_payment_id, v_creator, v_avail),
    ('capture:'||p_payment_id, 'platform_revenue', 'capture', p_creator_id, p_payment_id, v_platform_net, now()),
    ('capture:'||p_payment_id, 'gateway_fees',     'capture', p_creator_id, p_payment_id, v_gw, now());
  RETURN r;
END $$;

-- ---------------------------------------------------------------------------
-- Refund: reverse proportionally, once per Razorpay refund id.
-- Gateway fees are not returned by Razorpay, so the platform absorbs them.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sl_record_refund(p_refund_id text, p_payment_id text, p_amount_paise bigint, p_status text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE pay public.payments; v_creator bigint;
BEGIN
  IF EXISTS (SELECT 1 FROM public.refunds WHERE id = p_refund_id) THEN
    UPDATE public.refunds SET status = p_status WHERE id = p_refund_id; RETURN;
  END IF;
  SELECT * INTO pay FROM public.payments WHERE id = p_payment_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown payment %', p_payment_id; END IF;
  IF pay.refunded_paise + p_amount_paise > pay.amount_paise THEN
    RAISE EXCEPTION 'refund exceeds captured amount for %', p_payment_id;
  END IF;
  INSERT INTO public.refunds (id, payment_id, amount_paise, status) VALUES (p_refund_id, p_payment_id, p_amount_paise, p_status);
  v_creator := round(pay.creator_share_paise * p_amount_paise / pay.amount_paise::numeric)::bigint;
  INSERT INTO public.ledger_entries (idempotency_key, account, kind, creator_id, payment_id, amount_paise) VALUES
    ('refund:'||p_refund_id, 'creator',          'refund', pay.creator_id, p_payment_id, -v_creator),
    ('refund:'||p_refund_id, 'platform_revenue', 'refund', pay.creator_id, p_payment_id, -(p_amount_paise - v_creator));
  UPDATE public.payments SET refunded_paise = refunded_paise + p_amount_paise,
         status = CASE WHEN refunded_paise + p_amount_paise >= amount_paise THEN 'refunded' ELSE 'partially_refunded' END,
         updated_at = now()
   WHERE id = p_payment_id;
END $$;

-- ---------------------------------------------------------------------------
-- Disputes: hold the creator's share while open; release if won.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sl_record_dispute(p_dispute_id text, p_payment_id text, p_amount_paise bigint, p_status text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE pay public.payments; d public.disputes; v_hold bigint;
BEGIN
  SELECT * INTO pay FROM public.payments WHERE id = p_payment_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown payment %', p_payment_id; END IF;
  v_hold := round(pay.creator_share_paise * least(p_amount_paise, pay.amount_paise) / pay.amount_paise::numeric)::bigint;
  SELECT * INTO d FROM public.disputes WHERE id = p_dispute_id;
  IF NOT FOUND THEN
    INSERT INTO public.disputes (id, payment_id, amount_paise, status) VALUES (p_dispute_id, p_payment_id, p_amount_paise, 'open');
    INSERT INTO public.ledger_entries (idempotency_key, account, kind, creator_id, payment_id, amount_paise)
    VALUES ('dispute_hold:'||p_dispute_id, 'creator', 'dispute_hold', pay.creator_id, p_payment_id, -v_hold)
    ON CONFLICT DO NOTHING;
    UPDATE public.payments SET status = 'disputed', updated_at = now() WHERE id = p_payment_id;
  END IF;
  IF p_status IN ('won','lost','closed') THEN
    UPDATE public.disputes SET status = p_status, updated_at = now() WHERE id = p_dispute_id;
    IF p_status = 'won' THEN
      INSERT INTO public.ledger_entries (idempotency_key, account, kind, creator_id, payment_id, amount_paise)
      VALUES ('dispute_release:'||p_dispute_id, 'creator', 'dispute_release', pay.creator_id, p_payment_id, v_hold)
      ON CONFLICT DO NOTHING;
      UPDATE public.payments SET status = CASE WHEN refunded_paise > 0 THEN 'partially_refunded' ELSE 'captured' END,
             updated_at = now() WHERE id = p_payment_id;
    ELSIF p_status = 'lost' THEN
      UPDATE public.payments SET status = 'dispute_lost', updated_at = now() WHERE id = p_payment_id;
    END IF;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Payouts
-- ---------------------------------------------------------------------------
-- A creator requests a withdrawal of available balance. Serialised per creator
-- so two concurrent requests cannot both spend the same balance.
CREATE OR REPLACE FUNCTION public.sl_request_payout(p_amount_paise bigint)
RETURNS public.payouts LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_uid uuid := (SELECT auth.uid()); b record; s public.platform_settings; r public.payouts;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not signed in' USING ERRCODE = 'insufficient_privilege'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('payout:'||v_uid::text, 0));
  SELECT * INTO s FROM public.platform_settings WHERE id;
  IF p_amount_paise < s.min_payout_paise THEN RAISE EXCEPTION 'below minimum payout' USING ERRCODE = 'check_violation'; END IF;
  SELECT * INTO b FROM public.sl_creator_balance(v_uid);
  IF p_amount_paise > b.available_paise THEN RAISE EXCEPTION 'insufficient available balance' USING ERRCODE = 'check_violation'; END IF;
  INSERT INTO public.payouts (creator_id, amount_paise) VALUES (v_uid, p_amount_paise) RETURNING * INTO r;
  RETURN r;
END $$;
REVOKE ALL ON FUNCTION public.sl_request_payout(bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sl_request_payout(bigint) TO authenticated;

-- Status transitions. 'completed' requires a provider reference: it is set only
-- from a payout-provider confirmation, never by hand.
CREATE OR REPLACE FUNCTION public.sl_set_payout_status(
  p_payout_id uuid, p_status text, p_actor uuid, p_provider_ref text, p_reason text)
RETURNS public.payouts LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE cur public.payouts; r public.payouts; ok boolean;
BEGIN
  SELECT * INTO cur FROM public.payouts WHERE id = p_payout_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown payout'; END IF;
  ok := (cur.status, p_status) IN (('requested','approved'),('requested','cancelled'),('approved','processing'),
                                   ('approved','cancelled'),('processing','completed'),('processing','failed'));
  IF NOT ok THEN RAISE EXCEPTION 'invalid payout transition % -> %', cur.status, p_status USING ERRCODE = 'check_violation'; END IF;
  IF p_status = 'completed' AND coalesce(p_provider_ref, cur.provider_ref) IS NULL THEN
    RAISE EXCEPTION 'completed requires a provider confirmation reference' USING ERRCODE = 'check_violation';
  END IF;
  UPDATE public.payouts SET status = p_status, provider_ref = coalesce(p_provider_ref, provider_ref),
         failure_reason = CASE WHEN p_status IN ('failed','cancelled') THEN p_reason ELSE failure_reason END,
         completed_at = CASE WHEN p_status = 'completed' THEN now() ELSE completed_at END, updated_at = now()
   WHERE id = p_payout_id RETURNING * INTO r;
  INSERT INTO public.admin_audit_log (admin_id, action, target_type, target_id, reason, before, after)
  VALUES (p_actor, 'payout_status', 'payout', p_payout_id::text, p_reason,
          jsonb_build_object('status', cur.status), jsonb_build_object('status', p_status, 'provider_ref', r.provider_ref));
  RETURN r;
END $$;

-- ---------------------------------------------------------------------------
-- Audited manual adjustment (owner/admin only; reason mandatory)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sl_admin_adjust_creator(p_admin uuid, p_creator uuid, p_amount_paise bigint, p_reason text)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE before_b record; after_b record; v_id bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = p_admin AND revoked_at IS NULL) THEN
    RAISE EXCEPTION 'not an administrator' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_reason IS NULL OR length(btrim(p_reason)) < 10 THEN RAISE EXCEPTION 'a reason of at least 10 characters is required'; END IF;
  IF p_amount_paise = 0 THEN RAISE EXCEPTION 'amount must be non-zero'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('payout:'||p_creator::text, 0));
  SELECT * INTO before_b FROM public.sl_creator_balance(p_creator);
  INSERT INTO public.ledger_entries (idempotency_key, account, kind, creator_id, amount_paise, created_by, note)
  VALUES ('adjust:'||gen_random_uuid(), 'creator', 'adjustment', p_creator, p_amount_paise, p_admin, p_reason)
  RETURNING id INTO v_id;
  INSERT INTO public.ledger_entries (idempotency_key, account, kind, creator_id, amount_paise, created_by, note)
  SELECT idempotency_key, 'platform_revenue', 'adjustment', p_creator, -p_amount_paise, p_admin, p_reason
    FROM public.ledger_entries WHERE id = v_id;
  SELECT * INTO after_b FROM public.sl_creator_balance(p_creator);
  INSERT INTO public.admin_audit_log (admin_id, action, target_type, target_id, reason, before, after)
  VALUES (p_admin, 'ledger_adjustment', 'creator', p_creator::text, p_reason, to_jsonb(before_b), to_jsonb(after_b));
  RETURN v_id;
END $$;

-- Links the recorded payment to the submission the viewer sent, and records the
-- display name they chose. Only fills a missing link; never rewrites one.
CREATE OR REPLACE FUNCTION public.sl_link_payment_submission(p_payment_id text, p_submission_id uuid, p_display_name text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  UPDATE public.payments
     SET submission_id = p_submission_id,
         display_name = left(coalesce(nullif(btrim(p_display_name),''), display_name), 40),
         updated_at = now()
   WHERE id = p_payment_id AND submission_id IS NULL
$$;
REVOKE ALL ON FUNCTION public.sl_link_payment_submission(text,uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sl_link_payment_submission(text,uuid,text) TO service_role;

-- Only the server (service role) may call the money-moving functions.
REVOKE ALL ON FUNCTION public.sl_record_payment_capture(text,text,uuid,text,bigint,text,bigint,bigint,text,uuid,text,uuid,timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sl_record_refund(text,text,bigint,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sl_record_dispute(text,text,bigint,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sl_set_payout_status(uuid,text,uuid,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sl_admin_adjust_creator(uuid,uuid,bigint,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sl_forbid_mutation() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sl_record_payment_capture(text,text,uuid,text,bigint,text,bigint,bigint,text,uuid,text,uuid,timestamptz),
  public.sl_record_refund(text,text,bigint,text), public.sl_record_dispute(text,text,bigint,text),
  public.sl_set_payout_status(uuid,text,uuid,text,text), public.sl_admin_adjust_creator(uuid,uuid,bigint,text),
  public.sl_creator_balance(uuid) TO service_role;
GRANT ALL ON public.platform_settings, public.admin_users, public.admin_audit_log, public.payments,
  public.ledger_entries, public.webhook_events, public.refunds, public.disputes, public.payouts TO service_role;


-- >>>>>>>>>>>>>>>> 0009_creator_preferences.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0009  Creator preferences: Manage Interactions, announcer, overlay, LoungeBoard
-- =============================================================================
-- One validated row per creator, instead of more untyped keys in
-- creator_interactions.settings. Every value has a database-level bound, and
-- the API additionally enforces the owner-configurable message-length bounds
-- in platform_settings.
--
-- Safety: additive. Backfills a default row for every existing creator.
-- =============================================================================

CREATE TABLE IF NOT EXISTS public.creator_preferences (
  creator_id              uuid PRIMARY KEY REFERENCES public.creator_profiles(id) ON DELETE CASCADE,
  message_max_length      integer NOT NULL DEFAULT 50  CHECK (message_max_length BETWEEN 10 AND 500),
  -- Alerts
  alert_duration_ms       integer NOT NULL DEFAULT 8000 CHECK (alert_duration_ms BETWEEN 3000 AND 30000),
  alert_position          text    NOT NULL DEFAULT 'top-center'
                          CHECK (alert_position IN ('top-left','top-center','top-right','center','bottom-left','bottom-center','bottom-right')),
  show_amount             boolean NOT NULL DEFAULT true,
  show_sender             boolean NOT NULL DEFAULT true,
  animated_alerts_enabled boolean NOT NULL DEFAULT true,
  sound_alerts_enabled    boolean NOT NULL DEFAULT true,
  emoji_reactions_enabled boolean NOT NULL DEFAULT true,
  -- Automatic announcer (TTS)
  announcer_enabled       boolean NOT NULL DEFAULT true,
  announcer_muted         boolean NOT NULL DEFAULT false,   -- emergency mute
  announcer_voice         text    NOT NULL DEFAULT 'default' CHECK (length(announcer_voice) <= 40),
  announcer_rate          numeric(3,2) NOT NULL DEFAULT 1.00 CHECK (announcer_rate BETWEEN 0.50 AND 2.00),
  announcer_volume        numeric(3,2) NOT NULL DEFAULT 1.00 CHECK (announcer_volume BETWEEN 0.00 AND 1.00),
  announcer_read_emojis   boolean NOT NULL DEFAULT true,
  announcer_read_message  boolean NOT NULL DEFAULT true,
  announcer_min_paise     bigint  NOT NULL DEFAULT 0 CHECK (announcer_min_paise >= 0),
  -- Per streaming tool overlay tweaks (OBS / Streamlabs / StreamYard); small JSON only.
  overlay_overrides       jsonb   NOT NULL DEFAULT '{}'::jsonb
                          CHECK (jsonb_typeof(overlay_overrides) = 'object' AND pg_column_size(overlay_overrides) < 4096),
  -- LoungeBoard: hidden unless the creator opts in; coarse locations only.
  leaderboard_opt_in      boolean NOT NULL DEFAULT false,
  location_city           text CHECK (length(location_city) <= 60),
  location_district       text CHECK (length(location_district) <= 60),
  location_state          text CHECK (length(location_state) <= 60),
  location_country        text CHECK (location_country ~ '^[A-Z]{2}$'),
  location_continent      text CHECK (location_continent IN ('AF','AN','AS','EU','NA','OC','SA')),
  updated_at              timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.creator_preferences (creator_id)
SELECT id FROM public.creator_profiles ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION public.sl_create_creator_preferences() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO public.creator_preferences (creator_id) VALUES (NEW.id) ON CONFLICT DO NOTHING;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.sl_create_creator_preferences() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS creator_profiles_create_preferences ON public.creator_profiles;
CREATE TRIGGER creator_profiles_create_preferences AFTER INSERT ON public.creator_profiles
  FOR EACH ROW EXECUTE FUNCTION public.sl_create_creator_preferences();

ALTER TABLE public.creator_preferences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.creator_preferences FROM anon, authenticated;
DROP POLICY IF EXISTS creator_preferences_owner_select ON public.creator_preferences;
DROP POLICY IF EXISTS creator_preferences_owner_update ON public.creator_preferences;
CREATE POLICY creator_preferences_owner_select ON public.creator_preferences FOR SELECT TO authenticated
  USING (creator_id = (SELECT auth.uid()));
CREATE POLICY creator_preferences_owner_update ON public.creator_preferences FOR UPDATE TO authenticated
  USING (creator_id = (SELECT auth.uid())) WITH CHECK (creator_id = (SELECT auth.uid()));
GRANT SELECT ON public.creator_preferences TO authenticated;
GRANT UPDATE (message_max_length, alert_duration_ms, alert_position, show_amount, show_sender,
  animated_alerts_enabled, sound_alerts_enabled, emoji_reactions_enabled, announcer_enabled,
  announcer_muted, announcer_voice, announcer_rate, announcer_volume, announcer_read_emojis,
  announcer_read_message, announcer_min_paise, overlay_overrides, leaderboard_opt_in,
  location_city, location_district, location_state, location_country, location_continent, updated_at)
  ON public.creator_preferences TO authenticated;
GRANT ALL ON public.creator_preferences TO service_role;

-- Public, read-only subset the viewer page needs (no locations, no overlay data).
CREATE OR REPLACE FUNCTION public.get_public_creator_settings(p_username text)
RETURNS TABLE (message_max_length integer)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT cp2.message_max_length
    FROM public.creator_profiles cp
    JOIN public.creator_preferences cp2 ON cp2.creator_id = cp.id
   WHERE cp.public_page_enabled AND lower(cp.username) = lower(btrim(p_username))
   LIMIT 1
$$;
REVOKE ALL ON FUNCTION public.get_public_creator_settings(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_creator_settings(text) TO anon, authenticated, service_role;


-- >>>>>>>>>>>>>>>> 0010_admin_streams.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0010  Owner/admin provisioning, business analytics, stream sessions
-- =============================================================================
-- Admin access is never granted by signing up with a particular email. The
-- owner role is provisioned explicitly, by an operator running
-- sl_provision_owner() with the service role / SQL editor, and only for an
-- account whose email is already verified. The app additionally requires MFA
-- (AAL2) for every admin request.
--
-- Stream time: StreamLounge cannot see inside OBS/Streamlabs/StreamYard. A
-- "stream session" is the period the creator's overlay is open and polling,
-- recorded by heartbeat. Reported as "overlay online time", not as platform
-- broadcast time.
--
-- Safety: additive, idempotent.
-- =============================================================================

CREATE OR REPLACE FUNCTION public.sl_provision_owner(p_email text, p_operator text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_id uuid; v_confirmed timestamptz;
BEGIN
  SELECT id, email_confirmed_at INTO v_id, v_confirmed FROM auth.users WHERE lower(email) = lower(btrim(p_email));
  IF v_id IS NULL THEN RAISE EXCEPTION 'no account with that email'; END IF;
  IF v_confirmed IS NULL THEN RAISE EXCEPTION 'email not verified; verify the account before granting owner'; END IF;
  INSERT INTO public.admin_users (user_id, role, granted_by) VALUES (v_id, 'owner', p_operator)
  ON CONFLICT (user_id) DO UPDATE SET role = 'owner', revoked_at = NULL, granted_by = EXCLUDED.granted_by, granted_at = now();
  INSERT INTO public.admin_audit_log (admin_id, action, target_type, target_id, reason, after)
  VALUES (NULL, 'provision_owner', 'user', v_id::text, 'provisioned by '||p_operator, jsonb_build_object('role','owner'));
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION public.sl_provision_owner(text, text) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.sl_is_admin(p_user uuid)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT role FROM public.admin_users WHERE user_id = p_user AND revoked_at IS NULL
$$;
REVOKE ALL ON FUNCTION public.sl_is_admin(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sl_is_admin(uuid) TO service_role;

-- ---------------------------------------------------------------------------
-- Stream sessions (overlay heartbeats)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.stream_sessions (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creator_id  uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE CASCADE,
  started_at  timestamptz NOT NULL DEFAULT now(),
  last_seen   timestamptz NOT NULL DEFAULT now(),
  CHECK (last_seen >= started_at)
);
CREATE INDEX IF NOT EXISTS stream_sessions_creator_idx ON public.stream_sessions (creator_id, last_seen DESC);
ALTER TABLE public.stream_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stream_sessions FROM anon, authenticated;
DROP POLICY IF EXISTS stream_sessions_owner_select ON public.stream_sessions;
CREATE POLICY stream_sessions_owner_select ON public.stream_sessions FOR SELECT TO authenticated
  USING (creator_id = (SELECT auth.uid()));
GRANT SELECT ON public.stream_sessions TO authenticated;
GRANT ALL ON public.stream_sessions TO service_role;

-- Extends the open session, or starts a new one after a 5-minute gap.
CREATE OR REPLACE FUNCTION public.sl_overlay_heartbeat(p_creator_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_id uuid;
BEGIN
  SELECT id INTO v_id FROM public.stream_sessions
   WHERE creator_id = p_creator_id AND last_seen > now() - interval '5 minutes'
   ORDER BY last_seen DESC LIMIT 1 FOR UPDATE;
  IF v_id IS NULL THEN
    INSERT INTO public.stream_sessions (creator_id) VALUES (p_creator_id);
  ELSE
    UPDATE public.stream_sessions SET last_seen = now() WHERE id = v_id;
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.sl_overlay_heartbeat(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sl_overlay_heartbeat(uuid) TO service_role;

-- Sessions shorter than a minute (a page reload, a test) are not streams.
CREATE OR REPLACE VIEW public.sl_stream_stats AS
SELECT creator_id,
       count(*) FILTER (WHERE last_seen - started_at >= interval '1 minute') AS streams,
       coalesce(sum(extract(epoch FROM last_seen - started_at)) FILTER (WHERE last_seen - started_at >= interval '1 minute'), 0)::bigint AS seconds,
       bool_or(last_seen > now() - interval '2 minutes') AS live_now
  FROM public.stream_sessions GROUP BY creator_id;
REVOKE ALL ON public.sl_stream_stats FROM anon, authenticated;
GRANT SELECT ON public.sl_stream_stats TO service_role;

-- ---------------------------------------------------------------------------
-- Admin analytics (service role only; the API checks admin + MFA first)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sl_admin_overview()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'creators_total',   (SELECT count(*) FROM public.creator_profiles),
    'creators_public',  (SELECT count(*) FROM public.creator_profiles WHERE public_page_enabled),
    'creators_active_30d', (SELECT count(DISTINCT creator_id) FROM public.payments WHERE captured_at > now() - interval '30 days'),
    'viewers_registered', (SELECT count(*) FROM auth.users u WHERE NOT EXISTS (
                             SELECT 1 FROM public.creator_profiles p WHERE p.id = u.id AND p.username IS NOT NULL)),
    'payers_signed_in', (SELECT count(DISTINCT viewer_user_id) FROM public.payments WHERE viewer_user_id IS NOT NULL),
    'superchats',       (SELECT count(*) FROM public.payments WHERE status NOT IN ('refunded')),
    'volume_paise',     (SELECT coalesce(sum(amount_paise),0) FROM public.payments),
    'refunds_paise',    (SELECT coalesce(sum(refunded_paise),0) FROM public.payments),
    'platform_revenue_paise', (SELECT coalesce(sum(amount_paise),0) FROM public.ledger_entries WHERE account = 'platform_revenue'),
    'gateway_fees_paise', (SELECT coalesce(sum(amount_paise),0) FROM public.ledger_entries WHERE account = 'gateway_fees'),
    'creator_earnings_paise', (SELECT coalesce(sum(amount_paise),0) FROM public.ledger_entries WHERE account = 'creator'),
    'payouts_pending_paise',  (SELECT coalesce(sum(amount_paise),0) FROM public.payouts WHERE status IN ('requested','approved','processing')),
    'payouts_completed_paise',(SELECT coalesce(sum(amount_paise),0) FROM public.payouts WHERE status = 'completed'),
    'payouts_failed_count',   (SELECT count(*) FROM public.payouts WHERE status = 'failed'),
    'disputes_open',    (SELECT count(*) FROM public.disputes WHERE status = 'open'),
    'live_now',         (SELECT count(*) FROM public.sl_stream_stats WHERE live_now),
    'stream_seconds',   (SELECT coalesce(sum(seconds),0) FROM public.sl_stream_stats),
    'growth', jsonb_build_object(
      'signups_1d',  (SELECT count(*) FROM auth.users WHERE created_at > now() - interval '1 day'),
      'signups_7d',  (SELECT count(*) FROM auth.users WHERE created_at > now() - interval '7 days'),
      'signups_30d', (SELECT count(*) FROM auth.users WHERE created_at > now() - interval '30 days'),
      'volume_1d_paise',  (SELECT coalesce(sum(amount_paise),0) FROM public.payments WHERE captured_at > now() - interval '1 day'),
      'volume_7d_paise',  (SELECT coalesce(sum(amount_paise),0) FROM public.payments WHERE captured_at > now() - interval '7 days'),
      'volume_30d_paise', (SELECT coalesce(sum(amount_paise),0) FROM public.payments WHERE captured_at > now() - interval '30 days')
    ),
    'webhook_failures', (SELECT count(*) FROM public.webhook_events WHERE processed_at IS NULL AND received_at < now() - interval '1 hour')
  )
$$;

CREATE OR REPLACE FUNCTION public.sl_admin_creators(p_search text, p_limit integer, p_offset integer)
RETURNS TABLE (
  creator_id uuid, username text, creator_name text, registered_at timestamptz, public_page boolean,
  youtube_connected boolean, streams bigint, stream_seconds bigint, superchats bigint,
  gross_paise bigint, creator_share_paise bigint, platform_share_paise bigint,
  pending_payout_paise bigint, paid_out_paise bigint, available_paise bigint
) LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT p.id, p.username, p.creator_name, p.created_at, p.public_page_enabled, p.youtube_connected,
         coalesce(s.streams,0), coalesce(s.seconds,0),
         (SELECT count(*) FROM public.payments x WHERE x.creator_id = p.id),
         (SELECT coalesce(sum(amount_paise),0) FROM public.payments x WHERE x.creator_id = p.id)::bigint,
         (SELECT coalesce(sum(amount_paise),0) FROM public.ledger_entries l WHERE l.creator_id = p.id AND l.account = 'creator')::bigint,
         (SELECT coalesce(sum(amount_paise),0) FROM public.ledger_entries l WHERE l.creator_id = p.id AND l.account = 'platform_revenue')::bigint,
         b.reserved_paise, b.paid_out_paise, b.available_paise
    FROM public.creator_profiles p
    LEFT JOIN public.sl_stream_stats s ON s.creator_id = p.id
    CROSS JOIN LATERAL public.sl_creator_balance(p.id) b
   WHERE p_search IS NULL OR p.username ILIKE '%'||replace(replace(p_search,'%','\%'),'_','\_')||'%'
                          OR p.creator_name ILIKE '%'||replace(replace(p_search,'%','\%'),'_','\_')||'%'
   ORDER BY p.created_at DESC
   LIMIT least(greatest(coalesce(p_limit,50),1),200) OFFSET greatest(coalesce(p_offset,0),0)
$$;

-- Owner-editable platform settings, with before/after audit and a reason.
CREATE OR REPLACE FUNCTION public.sl_admin_update_settings(p_admin uuid, p_changes jsonb, p_reason text)
RETURNS public.platform_settings LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE before_s public.platform_settings; after_s public.platform_settings; k text;
  allowed text[] := ARRAY['platform_fee_bps','gateway_fee_bearer','settlement_hold_days','min_payout_paise',
    'message_limit_default','message_limit_min','message_limit_max','points_per_rupee','points_per_redemption',
    'redemption_value_paise','points_enabled'];
BEGIN
  IF (SELECT role FROM public.admin_users WHERE user_id = p_admin AND revoked_at IS NULL) IS DISTINCT FROM 'owner' THEN
    RAISE EXCEPTION 'only the owner can change platform settings' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_reason IS NULL OR length(btrim(p_reason)) < 10 THEN RAISE EXCEPTION 'a reason of at least 10 characters is required'; END IF;
  FOR k IN SELECT jsonb_object_keys(p_changes) LOOP
    IF NOT k = ANY (allowed) THEN RAISE EXCEPTION 'setting % cannot be changed here', k; END IF;
  END LOOP;
  SELECT * INTO before_s FROM public.platform_settings WHERE id FOR UPDATE;
  UPDATE public.platform_settings s SET
    platform_fee_bps       = coalesce((p_changes->>'platform_fee_bps')::int, s.platform_fee_bps),
    gateway_fee_bearer     = coalesce(p_changes->>'gateway_fee_bearer', s.gateway_fee_bearer),
    settlement_hold_days   = coalesce((p_changes->>'settlement_hold_days')::int, s.settlement_hold_days),
    min_payout_paise       = coalesce((p_changes->>'min_payout_paise')::bigint, s.min_payout_paise),
    message_limit_default  = coalesce((p_changes->>'message_limit_default')::int, s.message_limit_default),
    message_limit_min      = coalesce((p_changes->>'message_limit_min')::int, s.message_limit_min),
    message_limit_max      = coalesce((p_changes->>'message_limit_max')::int, s.message_limit_max),
    points_per_rupee       = coalesce((p_changes->>'points_per_rupee')::int, s.points_per_rupee),
    points_per_redemption  = coalesce((p_changes->>'points_per_redemption')::int, s.points_per_redemption),
    redemption_value_paise = coalesce((p_changes->>'redemption_value_paise')::bigint, s.redemption_value_paise),
    points_enabled         = coalesce((p_changes->>'points_enabled')::boolean, s.points_enabled),
    updated_at = now(), updated_by = p_admin
  WHERE id RETURNING * INTO after_s;
  IF after_s.message_limit_min > after_s.message_limit_default OR after_s.message_limit_default > after_s.message_limit_max THEN
    RAISE EXCEPTION 'message limits must satisfy min <= default <= max';
  END IF;
  INSERT INTO public.admin_audit_log (admin_id, action, target_type, target_id, reason, before, after)
  VALUES (p_admin, 'update_settings', 'platform_settings', 'singleton', p_reason, to_jsonb(before_s), to_jsonb(after_s));
  RETURN after_s;
END $$;

REVOKE ALL ON FUNCTION public.sl_admin_overview(), public.sl_admin_creators(text,integer,integer),
  public.sl_admin_update_settings(uuid,jsonb,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sl_admin_overview(), public.sl_admin_creators(text,integer,integer),
  public.sl_admin_update_settings(uuid,jsonb,text) TO service_role;


-- >>>>>>>>>>>>>>>> 0011_loungepoints_loungeboard.sql >>>>>>>>>>>>>>>>
-- =============================================================================
-- 0011  LoungePoints (viewer rewards) and LoungeBoard (creator leaderboard)
-- =============================================================================
-- LoungePoints
--   * Earned only by signed-in viewers, only on a captured payment, exactly
--     once per payment (idempotency key), and only while the owner has
--     switched points on in platform_settings.
--   * Reversed proportionally when the payment is refunded; a dispute freezes
--     nothing here because disputed payments are already excluded from new
--     earning by status.
--   * Append-only ledger. Balance = sum of entries.
--   * Redemption requests are recorded with the value frozen at request time.
--     Fulfilment (applying the value at checkout) is NOT wired yet; requests
--     stay 'pending' and are visible to the owner as reward liability.
--
-- LoungeBoard
--   * Ranks creators who opted in, by captured superchat money net of refunds,
--     excluding payments that are disputed, refunded or lost a dispute.
--   * Coarse, creator-entered locations only (city / district / state /
--     country / continent). No addresses, no coordinates.
--
-- Safety: additive, idempotent.
-- =============================================================================

CREATE TABLE IF NOT EXISTS public.loungepoints_ledger (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id         uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  kind            text NOT NULL CHECK (kind IN ('earn','reverse','redeem','redeem_cancel','bonus','adjust')),
  points          integer NOT NULL CHECK (points <> 0),
  payment_id      text REFERENCES public.payments(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL UNIQUE,
  note            text,
  created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS loungepoints_user_idx ON public.loungepoints_ledger (user_id, created_at DESC);
ALTER TABLE public.loungepoints_ledger ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.loungepoints_ledger FROM anon, authenticated;
DROP POLICY IF EXISTS loungepoints_owner_select ON public.loungepoints_ledger;
CREATE POLICY loungepoints_owner_select ON public.loungepoints_ledger FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));
GRANT SELECT (id, kind, points, payment_id, note, created_at) ON public.loungepoints_ledger TO authenticated;
GRANT ALL ON public.loungepoints_ledger TO service_role;
DROP TRIGGER IF EXISTS loungepoints_immutable ON public.loungepoints_ledger;
CREATE TRIGGER loungepoints_immutable BEFORE UPDATE OR DELETE ON public.loungepoints_ledger
  FOR EACH ROW EXECUTE FUNCTION public.sl_forbid_mutation();

CREATE TABLE IF NOT EXISTS public.loungepoints_redemptions (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id      uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  points       integer NOT NULL CHECK (points > 0),
  value_paise  bigint NOT NULL CHECK (value_paise >= 0),
  status       text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','fulfilled','cancelled')),
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.loungepoints_redemptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.loungepoints_redemptions FROM anon, authenticated;
DROP POLICY IF EXISTS loungepoints_redemptions_owner ON public.loungepoints_redemptions;
CREATE POLICY loungepoints_redemptions_owner ON public.loungepoints_redemptions FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));
GRANT SELECT ON public.loungepoints_redemptions TO authenticated;
GRANT ALL ON public.loungepoints_redemptions TO service_role;

-- Signed-in viewers can see the payments they made (display name, creator,
-- amount, time). Column grants from 0008 already exclude viewer_user_id.
DROP POLICY IF EXISTS payments_viewer_select ON public.payments;
CREATE POLICY payments_viewer_select ON public.payments FOR SELECT TO authenticated
  USING (viewer_user_id = (SELECT auth.uid()));

-- ---------------------------------------------------------------------------
-- Earning and reversal
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sl_award_points_on_capture() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE s public.platform_settings; v_points integer;
BEGIN
  IF NEW.viewer_user_id IS NULL OR NEW.viewer_user_id = NEW.creator_id THEN RETURN NEW; END IF;
  SELECT * INTO s FROM public.platform_settings WHERE id;
  IF NOT s.points_enabled OR s.points_per_rupee = 0 THEN RETURN NEW; END IF;
  v_points := (NEW.amount_paise / 100) * s.points_per_rupee;
  IF v_points > 0 THEN
    INSERT INTO public.loungepoints_ledger (user_id, kind, points, payment_id, idempotency_key)
    VALUES (NEW.viewer_user_id, 'earn', v_points, NEW.id, 'earn:'||NEW.id)
    ON CONFLICT (idempotency_key) DO NOTHING;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS payments_award_points ON public.payments;
CREATE TRIGGER payments_award_points AFTER INSERT ON public.payments
  FOR EACH ROW EXECUTE FUNCTION public.sl_award_points_on_capture();

CREATE OR REPLACE FUNCTION public.sl_reverse_points_on_refund() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE earned integer; pay public.payments; v_rev integer;
BEGIN
  SELECT * INTO pay FROM public.payments WHERE id = NEW.payment_id;
  SELECT points INTO earned FROM public.loungepoints_ledger WHERE idempotency_key = 'earn:'||NEW.payment_id;
  IF earned IS NULL OR pay.viewer_user_id IS NULL THEN RETURN NEW; END IF;
  v_rev := ceil(earned * NEW.amount_paise / pay.amount_paise::numeric)::integer;
  IF v_rev > 0 THEN
    INSERT INTO public.loungepoints_ledger (user_id, kind, points, payment_id, idempotency_key, note)
    VALUES (pay.viewer_user_id, 'reverse', -v_rev, NEW.payment_id, 'reverse:'||NEW.id, 'refund '||NEW.id)
    ON CONFLICT (idempotency_key) DO NOTHING;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS refunds_reverse_points ON public.refunds;
CREATE TRIGGER refunds_reverse_points AFTER INSERT ON public.refunds
  FOR EACH ROW EXECUTE FUNCTION public.sl_reverse_points_on_refund();

-- ---------------------------------------------------------------------------
-- Balance and redemption
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sl_my_points()
RETURNS TABLE (balance integer, points_per_redemption integer, redemption_value_paise bigint, enabled boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce((SELECT sum(points) FROM public.loungepoints_ledger WHERE user_id = (SELECT auth.uid())), 0)::integer,
         s.points_per_redemption, s.redemption_value_paise, s.points_enabled
    FROM public.platform_settings s WHERE s.id AND (SELECT auth.uid()) IS NOT NULL
$$;
REVOKE ALL ON FUNCTION public.sl_my_points() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sl_my_points() TO authenticated;

-- Redeems whole multiples of points_per_redemption. Serialised per user.
CREATE OR REPLACE FUNCTION public.sl_redeem_points(p_units integer)
RETURNS public.loungepoints_redemptions LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_uid uuid := (SELECT auth.uid()); s public.platform_settings; bal integer; r public.loungepoints_redemptions;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not signed in' USING ERRCODE = 'insufficient_privilege'; END IF;
  IF p_units IS NULL OR p_units < 1 OR p_units > 100 THEN RAISE EXCEPTION 'invalid redemption' USING ERRCODE = 'check_violation'; END IF;
  SELECT * INTO s FROM public.platform_settings WHERE id;
  IF NOT s.points_enabled THEN RAISE EXCEPTION 'LoungePoints are not active' USING ERRCODE = 'check_violation'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('points:'||v_uid::text, 0));
  SELECT coalesce(sum(points),0) INTO bal FROM public.loungepoints_ledger WHERE user_id = v_uid;
  IF bal < p_units * s.points_per_redemption THEN RAISE EXCEPTION 'not enough points' USING ERRCODE = 'check_violation'; END IF;
  INSERT INTO public.loungepoints_redemptions (user_id, points, value_paise)
  VALUES (v_uid, p_units * s.points_per_redemption, p_units * s.redemption_value_paise) RETURNING * INTO r;
  INSERT INTO public.loungepoints_ledger (user_id, kind, points, idempotency_key, note)
  VALUES (v_uid, 'redeem', -(p_units * s.points_per_redemption), 'redeem:'||r.id, 'redemption '||r.id);
  RETURN r;
END $$;
REVOKE ALL ON FUNCTION public.sl_redeem_points(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sl_redeem_points(integer) TO authenticated;

-- Outstanding reward liability for the owner console.
CREATE OR REPLACE FUNCTION public.sl_reward_liability()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'points_outstanding', coalesce((SELECT sum(points) FROM public.loungepoints_ledger), 0),
    'liability_paise', coalesce((SELECT sum(points) FROM public.loungepoints_ledger), 0) * s.redemption_value_paise / s.points_per_redemption,
    'pending_redemptions_paise', coalesce((SELECT sum(value_paise) FROM public.loungepoints_redemptions WHERE status = 'pending'), 0)
  ) FROM public.platform_settings s WHERE s.id
$$;
REVOKE ALL ON FUNCTION public.sl_reward_liability() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sl_reward_liability() TO service_role;

-- ---------------------------------------------------------------------------
-- LoungeBoard
-- ---------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS payments_board_idx ON public.payments (captured_at, creator_id)
  WHERE status IN ('captured','partially_refunded');

CREATE OR REPLACE FUNCTION public.sl_loungeboard(p_scope text, p_value text, p_period text, p_limit integer)
RETURNS TABLE (rank bigint, username text, creator_name text, profile_image_url text,
               total_paise bigint, superchats bigint, location text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  WITH eligible AS (
    SELECT p.creator_id, sum(p.amount_paise - p.refunded_paise)::bigint AS total, count(*) AS n
      FROM public.payments p
     WHERE p.status IN ('captured','partially_refunded')
       AND p.captured_at >= CASE p_period
             WHEN 'today' THEN date_trunc('day', now())
             WHEN 'week'  THEN now() - interval '7 days'
             WHEN 'month' THEN now() - interval '30 days'
             ELSE '-infinity'::timestamptz END
       -- A creator paying their own page while signed in never counts.
       AND (p.viewer_user_id IS NULL OR p.viewer_user_id <> p.creator_id)
     GROUP BY p.creator_id
  )
  SELECT rank() OVER (ORDER BY e.total DESC, e.n DESC), c.username, c.creator_name, c.profile_image_url, e.total, e.n,
         CASE p_scope
           WHEN 'city' THEN pr.location_city WHEN 'district' THEN pr.location_district
           WHEN 'state' THEN pr.location_state WHEN 'country' THEN pr.location_country
           WHEN 'continent' THEN pr.location_continent ELSE NULL END
    FROM eligible e
    JOIN public.creator_profiles c ON c.id = e.creator_id AND c.public_page_enabled AND c.username IS NOT NULL
    JOIN public.creator_preferences pr ON pr.creator_id = e.creator_id AND pr.leaderboard_opt_in
   WHERE e.total > 0
     AND (p_scope = 'global' OR p_value IS NULL OR lower(CASE p_scope
           WHEN 'city' THEN pr.location_city WHEN 'district' THEN pr.location_district
           WHEN 'state' THEN pr.location_state WHEN 'country' THEN pr.location_country
           WHEN 'continent' THEN pr.location_continent END) = lower(btrim(p_value)))
   ORDER BY e.total DESC, e.n DESC
   LIMIT least(greatest(coalesce(p_limit, 50), 1), 100)
$$;
REVOKE ALL ON FUNCTION public.sl_loungeboard(text,text,text,integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.sl_loungeboard(text,text,text,integer) TO anon, authenticated, service_role;

-- Filter options: the locations that opted-in public creators have set.
CREATE OR REPLACE FUNCTION public.sl_loungeboard_locations(p_scope text)
RETURNS TABLE (value text, creators bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT v, count(*) FROM (
    SELECT CASE p_scope WHEN 'city' THEN pr.location_city WHEN 'district' THEN pr.location_district
             WHEN 'state' THEN pr.location_state WHEN 'country' THEN pr.location_country
             WHEN 'continent' THEN pr.location_continent END AS v
      FROM public.creator_preferences pr
      JOIN public.creator_profiles c ON c.id = pr.creator_id AND c.public_page_enabled
     WHERE pr.leaderboard_opt_in
  ) x WHERE v IS NOT NULL GROUP BY v ORDER BY count(*) DESC, v LIMIT 200
$$;
REVOKE ALL ON FUNCTION public.sl_loungeboard_locations(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.sl_loungeboard_locations(text) TO anon, authenticated, service_role;


-- >>>>>>>>>>>>>>>> 0012_platform_connections.sql >>>>>>>>>>>>>>>>
-- 0012: Twitch / Kick platform connections.
--
-- Tokens are AES-256-GCM encrypted by the application before they reach this
-- table, and the table grants nothing to anon/authenticated: only the
-- service-role server code reads or writes it. Creators see connection status
-- (never tokens) through sl_my_connections().
-- Idempotent and additive: no existing table or column is altered or dropped.

create table if not exists public.creator_platform_connections (
  creator_id        uuid not null references auth.users(id) on delete cascade,
  platform          text not null check (platform in ('twitch', 'kick')),
  platform_user_id  text not null,
  platform_login    text,
  display_name      text,
  avatar_url        text,
  access_token      text not null,
  refresh_token     text,
  expires_at        timestamptz,
  scopes            text[] not null default '{}',
  connected_at      timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  primary key (creator_id, platform)
);

-- One platform account can be bound to only one StreamLounge creator.
create unique index if not exists creator_platform_connections_account_uq
  on public.creator_platform_connections (platform, platform_user_id);

alter table public.creator_platform_connections enable row level security;
revoke all on public.creator_platform_connections from anon, authenticated;
grant select, insert, update, delete on public.creator_platform_connections to service_role;

create or replace function public.sl_my_connections()
returns table (
  platform       text,
  connected      boolean,
  account_login  text,
  display_name   text,
  avatar_url     text,
  connected_at   timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select 'youtube'::text,
         coalesce(p.youtube_connected, false),
         p.youtube_handle,
         p.youtube_channel_name,
         p.youtube_avatar_url,
         null::timestamptz
    from public.creator_profiles p
   where p.id = auth.uid()
  union all
  select c.platform, true, c.platform_login, c.display_name, c.avatar_url, c.connected_at
    from public.creator_platform_connections c
   where c.creator_id = auth.uid();
$$;

revoke all on function public.sl_my_connections() from public, anon;
grant execute on function public.sl_my_connections() to authenticated;

-- ---------------------------------------------------------------------------
-- Withdrawal gate. Off until Razorpay Route (or another licensed payout
-- provider) is approved for this account. Only the owner flips it, from the
-- Supabase SQL editor — deliberately not from the web admin panel:
--   update public.platform_settings set payouts_enabled = true where id;
-- ---------------------------------------------------------------------------
alter table public.platform_settings
  add column if not exists payouts_enabled boolean not null default false;
grant select (payouts_enabled) on public.platform_settings to anon, authenticated;

create or replace function public.sl_request_payout(p_amount_paise bigint)
returns public.payouts language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := (select auth.uid()); b record; s public.platform_settings; r public.payouts;
begin
  if v_uid is null then raise exception 'not signed in' using errcode = 'insufficient_privilege'; end if;
  perform pg_advisory_xact_lock(hashtextextended('payout:'||v_uid::text, 0));
  select * into s from public.platform_settings where id;
  if not s.payouts_enabled then
    raise exception 'withdrawals are not enabled yet' using errcode = 'feature_not_supported';
  end if;
  if p_amount_paise < s.min_payout_paise then raise exception 'below minimum payout' using errcode = 'check_violation'; end if;
  select * into b from public.sl_creator_balance(v_uid);
  if p_amount_paise > b.available_paise then raise exception 'insufficient available balance' using errcode = 'check_violation'; end if;
  insert into public.payouts (creator_id, amount_paise) values (v_uid, p_amount_paise) returning * into r;
  return r;
end $$;
revoke all on function public.sl_request_payout(bigint) from public, anon;
grant execute on function public.sl_request_payout(bigint) to authenticated;

-- ---------------------------------------------------------------------------
-- Creator earnings summary (own data only). Supporters are identified by the
-- alias they chose; the real payer account is never returned.
-- ---------------------------------------------------------------------------
create or replace function public.sl_my_earnings_summary()
returns jsonb language sql stable security definer set search_path = '' as $$
  with me as (select (select auth.uid()) as uid),
  pay as (
    select p.* from public.payments p, me where p.creator_id = me.uid
  ),
  st as (
    select count(*) filter (where s.last_seen - s.started_at >= interval '1 minute') as streams,
           coalesce(sum(extract(epoch from s.last_seen - s.started_at))
                    filter (where s.last_seen - s.started_at >= interval '1 minute'), 0)::bigint as seconds,
           coalesce(bool_or(s.last_seen > now() - interval '2 minutes'), false) as live_now
      from public.stream_sessions s, me where s.creator_id = me.uid
  )
  select case when (select uid from me) is null then null else jsonb_build_object(
    'superchats',       (select count(*) from pay where status <> 'refunded'),
    'supporters',       (select count(distinct coalesce(viewer_user_id::text, 'alias:'||lower(display_name))) from pay),
    'gross_paise',      (select coalesce(sum(amount_paise - refunded_paise), 0) from pay),
    'last_30d_paise',   (select coalesce(sum(creator_share_paise), 0) from pay where captured_at > now() - interval '30 days'),
    'streams',          (select streams from st),
    'stream_seconds',   (select seconds from st),
    'live_now',         (select live_now from st),
    'top_supporters',   coalesce((
        select jsonb_agg(t order by t.total_paise desc)
          from (select display_name, count(*) as superchats, sum(amount_paise - refunded_paise) as total_paise
                  from pay where status not in ('refunded', 'dispute_lost')
                 group by display_name order by 3 desc limit 10) t), '[]'::jsonb),
    'payouts_enabled',  (select payouts_enabled from public.platform_settings where id),
    'min_payout_paise', (select min_payout_paise from public.platform_settings where id)
  ) end
$$;
revoke all on function public.sl_my_earnings_summary() from public, anon;
grant execute on function public.sl_my_earnings_summary() to authenticated;


-- >>>>>>>>>>>>>>>> 0013_signup_trigger_email.sql >>>>>>>>>>>>>>>>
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


COMMIT;

-- Post-release checklist -------------------------------------------------------
SELECT check_name, CASE WHEN passed THEN 'ok' ELSE 'FAILED' END AS result FROM (VALUES
  ('every creator has an overlay key',
     NOT EXISTS (SELECT 1 FROM public.creator_profiles WHERE overlay_key IS NULL)),
  ('every creator has an email',
     NOT EXISTS (SELECT 1 FROM public.creator_profiles WHERE email IS NULL)),
  ('every creator has preferences',
     NOT EXISTS (SELECT 1 FROM public.creator_profiles p
                  WHERE NOT EXISTS (SELECT 1 FROM public.creator_preferences c WHERE c.creator_id = p.id))),
  ('public profile view hides email and overlay key',
     NOT EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = 'public_creator_profiles'
                    AND column_name IN ('email', 'overlay_key'))),
  ('audio buckets are private',
     NOT EXISTS (SELECT 1 FROM storage.buckets
                  WHERE id IN ('soundboard-audio', 'interaction-audio', 'sticker-images') AND public)),
  ('no open viewer upload policy',
     NOT EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'sl_interaction_audio_viewer_upload')),
  ('payouts stay switched off until Razorpay Route is approved',
     (SELECT NOT payouts_enabled FROM public.platform_settings LIMIT 1)),
  ('RLS on every public table',
     NOT EXISTS (SELECT 1 FROM pg_class WHERE relnamespace = 'public'::regnamespace
                    AND relkind = 'r' AND NOT relrowsecurity))
) AS t(check_name, passed);
