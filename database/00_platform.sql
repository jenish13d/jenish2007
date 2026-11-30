-- =============================================================================
-- 00_platform.sql — the platform layer StreamLounge's schema runs on
-- =============================================================================
-- StreamLounge's tables, Row Level Security policies and SQL functions were
-- written against Supabase. They rely on four platform features:
--
--   roles anon / authenticated  the identity a request runs as
--   auth.uid() / auth.jwt()     who the signed-in user is
--   auth.users                  one row per login (profiles reference it)
--   storage.objects / buckets   file metadata guarded by RLS policies
--
-- This file provides exactly those on plain Postgres (Neon in production, a
-- throwaway Postgres in tests), so every policy and function keeps its tested
-- meaning. lib/platform/db.ts runs each request in a transaction that does
--   SET LOCAL ROLE authenticated;                       -- or anon
--   SELECT set_config('request.jwt.claims', '{"sub":"<user id>","role":"authenticated"}', true);
-- which is what Supabase's API gateway did.
--
-- Server-side "service" work (webhooks, overlay, admin) connects as the
-- database owner, which owns every table and therefore bypasses RLS — the same
-- trust level as Supabase's service_role key. RLS is never FORCEd.
--
-- Idempotent: safe to run more than once. Run before the baseline.
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- Roles --------------------------------------------------------------------
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;
  -- Grant target only: migrations GRANT/REVOKE to service_role. Nothing logs
  -- in as it; server-side service work uses the owner connection.
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN;
  END IF;
END $$;

-- The connecting (owner) role must be able to SET ROLE to the request roles.
DO $$ BEGIN
  EXECUTE format('GRANT anon, authenticated, service_role TO %I', current_user);
END $$;

-- auth: identity ------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS auth;

-- One row per login. Written by the auth server (lib/platform/auth.ts) when a
-- user signs up and when they verify their email. Profiles and every
-- creator-owned table reference auth.users(id).
CREATE TABLE IF NOT EXISTS auth.users (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email               text,
  raw_user_meta_data  jsonb NOT NULL DEFAULT '{}'::jsonb,
  email_confirmed_at  timestamptz,
  phone               text,
  created_at          timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS auth_users_email_key ON auth.users (lower(email));
REVOKE ALL ON auth.users FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb
LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb
$$;

CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid
LANGUAGE sql STABLE AS $$
  SELECT nullif(auth.jwt() ->> 'sub', '')::uuid
$$;

CREATE OR REPLACE FUNCTION auth.role() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT auth.jwt() ->> 'role'
$$;

GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.jwt(), auth.uid(), auth.role() TO anon, authenticated, service_role;

-- storage: file metadata ----------------------------------------------------
-- File bytes live in Vercel Blob (private). Each file has a row here; the app
-- inserts, reads and deletes these rows AS THE REQUESTING USER, so the storage
-- policies defined by the schema decide who may upload, see or remove a file,
-- exactly as they did on Supabase.
CREATE SCHEMA IF NOT EXISTS storage;

CREATE TABLE IF NOT EXISTS storage.buckets (
  id                  text PRIMARY KEY,
  name                text NOT NULL,
  public              boolean NOT NULL DEFAULT false,
  file_size_limit     bigint,
  allowed_mime_types  text[],
  created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS storage.objects (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  bucket_id     text NOT NULL REFERENCES storage.buckets(id),
  name          text NOT NULL,
  owner         uuid,
  blob_url      text,
  size          bigint,
  content_type  text,
  metadata      jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);
-- Older test databases created storage.objects without these columns.
ALTER TABLE storage.objects
  ADD COLUMN IF NOT EXISTS blob_url text,
  ADD COLUMN IF NOT EXISTS size bigint,
  ADD COLUMN IF NOT EXISTS content_type text,
  ADD COLUMN IF NOT EXISTS metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
CREATE UNIQUE INDEX IF NOT EXISTS storage_objects_bucket_name_key ON storage.objects (bucket_id, name);
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION storage.foldername(name text) RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$
  SELECT (string_to_array(name, '/'))[1:array_length(string_to_array(name, '/'), 1) - 1]
$$;

CREATE OR REPLACE FUNCTION storage.filename(name text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT (string_to_array(name, '/'))[array_length(string_to_array(name, '/'), 1)]
$$;

GRANT USAGE ON SCHEMA storage TO anon, authenticated, service_role;
GRANT SELECT ON storage.buckets TO anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON storage.objects TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION storage.foldername(text), storage.filename(text) TO anon, authenticated, service_role;

-- public: request roles may use the schema; table access is granted per table
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO service_role;
-- Functions keep Postgres's default EXECUTE-to-PUBLIC, matching Supabase:
-- every sensitive function in the migrations REVOKEs it explicitly, and the
-- database tests check those functions are refused to anon/authenticated.
