import { createHmac, timingSafeEqual } from "node:crypto";

import { del, put } from "@vercel/blob";

import { MissingConfigError } from "../env.ts";
import { withRequestRole, withService, type Queryable, type RequestClaims } from "./db.ts";
import type { PlatformError } from "./query.ts";

/**
 * File storage (replaces Supabase Storage).
 *
 * Bytes live in a PRIVATE Vercel Blob store at `<bucket>/<path>`. Every file
 * also has a row in `storage.objects`, and that row is inserted, read and
 * deleted AS THE REQUESTING USER — so the storage RLS policies in the schema
 * (owner-folder rules, public soundboard images, viewer voice notes) decide
 * access exactly as they did on Supabase. Service mode (server-only code) runs
 * as the owner and bypasses them, like Supabase's service_role.
 *
 * Reading a private file goes through a short-lived signed link to
 * /api/storage/object, minted only after the RLS check passes.
 */

export type StorageMode = { kind: "user"; claims: RequestClaims } | { kind: "service" };

type Result<T> = { data: T | null; error: PlatformError | null };

const DEFAULT_SIGN_SECONDS = 60 * 60;
const MAX_SIGN_SECONDS = 60 * 60 * 24 * 7;
const UPLOAD_TICKET_SECONDS = 60 * 10;

function signingSecret(): string {
  const value = process.env.STORAGE_SIGNING_SECRET?.trim();
  if (!value || value.length < 32) {
    throw new MissingConfigError("STORAGE_SIGNING_SECRET", "At least 32 random characters.");
  }
  return value;
}

function sign(payload: string): string {
  return createHmac("sha256", signingSecret()).update(payload).digest("base64url");
}

function safeEqual(a: string, b: string): boolean {
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
}

/** Rejects traversal, absolute paths, empty segments and odd characters. */
export function isSafeObjectPath(path: string): boolean {
  if (!path || path.length > 512 || path.startsWith("/") || path.endsWith("/")) return false;
  return path.split("/").every((seg) => seg.length > 0 && seg !== "." && seg !== ".." && /^[A-Za-z0-9._\-]+$/.test(seg));
}

const BUCKET_ID = /^[a-z0-9][a-z0-9-]{0,62}$/;

function blobPathname(bucket: string, path: string): string {
  return `${bucket}/${path}`;
}

export function signedObjectUrl(bucket: string, path: string, expiresIn: number): string {
  const exp = Math.floor(Date.now() / 1000) + Math.min(Math.max(Math.trunc(expiresIn), 1), MAX_SIGN_SECONDS);
  const sig = sign(`read\n${bucket}\n${path}\n${exp}`);
  const qs = new URLSearchParams({ b: bucket, p: path, e: String(exp), s: sig });
  return `/api/storage/object?${qs.toString()}`;
}

/** Verifies a read link from signedObjectUrl. Returns the blob pathname. */
export function verifyReadLink(params: URLSearchParams): { bucket: string; path: string } | null {
  const bucket = params.get("b") ?? "";
  const path = params.get("p") ?? "";
  const exp = Number(params.get("e"));
  const sig = params.get("s") ?? "";
  if (!BUCKET_ID.test(bucket) || !isSafeObjectPath(path) || !Number.isFinite(exp)) return null;
  if (exp < Math.floor(Date.now() / 1000)) return null;
  if (!safeEqual(sig, sign(`read\n${bucket}\n${path}\n${exp}`))) return null;
  return { bucket, path };
}

export function uploadTicket(bucket: string, path: string): { token: string; url: string } {
  const exp = Math.floor(Date.now() / 1000) + UPLOAD_TICKET_SECONDS;
  const token = `${exp}.${sign(`upload\n${bucket}\n${path}\n${exp}`)}`;
  const qs = new URLSearchParams({ b: bucket, p: path });
  return { token, url: `/api/storage/upload?${qs.toString()}` };
}

export function verifyUploadTicket(bucket: string, path: string, token: string): boolean {
  const [expRaw, sig] = token.split(".");
  const exp = Number(expRaw);
  if (!BUCKET_ID.test(bucket) || !isSafeObjectPath(path) || !Number.isFinite(exp) || !sig) return false;
  if (exp < Math.floor(Date.now() / 1000)) return false;
  return safeEqual(sig, sign(`upload\n${bucket}\n${path}\n${exp}`));
}

function err(code: string, message: string): PlatformError {
  return { code, message };
}

function run<T>(mode: StorageMode, fn: (db: Queryable) => Promise<T>): Promise<T> {
  return mode.kind === "service" ? withService(fn) : withRequestRole(mode.claims, fn);
}

interface BucketRules {
  file_size_limit: number | null;
  allowed_mime_types: string[] | null;
}

async function bucketRules(bucket: string): Promise<BucketRules | null> {
  return withService(async (db) => {
    const { rows } = await db.query("SELECT file_size_limit, allowed_mime_types FROM storage.buckets WHERE id = $1", [bucket]);
    return (rows[0] as BucketRules | undefined) ?? null;
  });
}

export async function checkUploadAllowed(bucket: string, size: number, contentType: string): Promise<PlatformError | null> {
  const rules = await bucketRules(bucket);
  if (!rules) return err("404", `Bucket not found: ${bucket}`);
  if (rules.file_size_limit && size > rules.file_size_limit) return err("413", "The object exceeded the maximum allowed size");
  const base = contentType.split(";")[0].trim().toLowerCase();
  if (rules.allowed_mime_types?.length && !rules.allowed_mime_types.includes(base)) {
    return err("415", `mime type ${base} is not supported`);
  }
  return null;
}

/**
 * Records the object row (RLS-checked for user mode). Returns an error if the
 * policy refuses, or if the object exists and upsert is false.
 */
export async function claimObject(
  mode: StorageMode,
  bucket: string,
  path: string,
  meta: { size: number; contentType: string; upsert: boolean; owner?: string | null },
): Promise<PlatformError | null> {
  try {
    const inserted = await run(mode, async (db) => {
      const owner = meta.owner ?? (mode.kind === "user" && mode.claims.role === "authenticated" ? mode.claims.sub : null);
      const sql = meta.upsert
        ? `INSERT INTO storage.objects (bucket_id, name, owner, size, content_type)
           VALUES ($1, $2, $3, $4, $5)
           ON CONFLICT (bucket_id, name) DO UPDATE SET size = EXCLUDED.size, content_type = EXCLUDED.content_type, updated_at = now()
           RETURNING id`
        : `INSERT INTO storage.objects (bucket_id, name, owner, size, content_type)
           VALUES ($1, $2, $3, $4, $5)
           ON CONFLICT (bucket_id, name) DO NOTHING
           RETURNING id`;
      const { rows } = await db.query(sql, [bucket, path, owner, meta.size, meta.contentType]);
      return rows.length > 0;
    });
    return inserted ? null : err("409", "The resource already exists");
  } catch (error) {
    const e = error as { code?: string; message?: string };
    if (e.code === "42501") return err("403", "new row violates row-level security policy");
    return err(e.code ?? "500", e.message ?? "Could not record the file");
  }
}

async function releaseObject(bucket: string, path: string): Promise<void> {
  await withService((db) => db.query("DELETE FROM storage.objects WHERE bucket_id = $1 AND name = $2", [bucket, path]));
}

async function toBuffer(body: unknown): Promise<Buffer> {
  if (Buffer.isBuffer(body)) return body;
  if (body instanceof ArrayBuffer) return Buffer.from(body);
  if (ArrayBuffer.isView(body)) return Buffer.from(body.buffer, body.byteOffset, body.byteLength);
  if (body && typeof (body as Blob).arrayBuffer === "function") return Buffer.from(await (body as Blob).arrayBuffer());
  if (typeof body === "string") return Buffer.from(body);
  throw new Error("Unsupported upload body");
}

export class StorageBucket {
  private mode: StorageMode;
  private bucket: string;

  constructor(mode: StorageMode, bucket: string) {
    this.mode = mode;
    this.bucket = bucket;
  }

  async upload(
    path: string,
    body: unknown,
    options: { contentType?: string; upsert?: boolean; cacheControl?: string } = {},
  ): Promise<Result<{ path: string }>> {
    if (!BUCKET_ID.test(this.bucket) || !isSafeObjectPath(path)) return { data: null, error: err("400", "Invalid path") };
    let bytes: Buffer;
    try {
      bytes = await toBuffer(body);
    } catch (error) {
      return { data: null, error: err("400", error instanceof Error ? error.message : "Invalid body") };
    }
    const contentType = options.contentType || (body as Blob)?.type || "application/octet-stream";
    const limit = await checkUploadAllowed(this.bucket, bytes.length, contentType);
    if (limit) return { data: null, error: limit };

    const claim = await claimObject(this.mode, this.bucket, path, { size: bytes.length, contentType, upsert: Boolean(options.upsert) });
    if (claim) return { data: null, error: claim };

    try {
      await put(blobPathname(this.bucket, path), bytes, {
        access: "private",
        contentType,
        addRandomSuffix: false,
        allowOverwrite: true,
      });
    } catch (error) {
      await releaseObject(this.bucket, path).catch(() => {});
      return { data: null, error: err("500", error instanceof Error ? error.message : "Upload failed") };
    }
    return { data: { path }, error: null };
  }

  /** RLS-checked: true if the caller may read this object. */
  private async visible(paths: string[]): Promise<Set<string>> {
    const safe = paths.filter(isSafeObjectPath);
    if (!safe.length) return new Set();
    const rows = await run(this.mode, async (db) => {
      const { rows } = await db.query(
        "SELECT name FROM storage.objects WHERE bucket_id = $1 AND name = ANY($2::text[])",
        [this.bucket, safe],
      );
      return rows as { name: string }[];
    });
    return new Set(rows.map((r) => r.name));
  }

  async createSignedUrl(path: string, expiresIn = DEFAULT_SIGN_SECONDS): Promise<Result<{ signedUrl: string }>> {
    try {
      const ok = await this.visible([path]);
      if (!ok.has(path)) return { data: null, error: err("404", "Object not found") };
      return { data: { signedUrl: signedObjectUrl(this.bucket, path, expiresIn) }, error: null };
    } catch (error) {
      return { data: null, error: err("500", error instanceof Error ? error.message : "Could not sign") };
    }
  }

  async createSignedUrls(
    paths: string[],
    expiresIn = DEFAULT_SIGN_SECONDS,
  ): Promise<Result<{ path: string; signedUrl: string | null; error: string | null }[]>> {
    try {
      const ok = await this.visible(paths);
      return {
        data: paths.map((path) =>
          ok.has(path)
            ? { path, signedUrl: signedObjectUrl(this.bucket, path, expiresIn), error: null }
            : { path, signedUrl: null, error: "Object not found" },
        ),
        error: null,
      };
    } catch (error) {
      return { data: null, error: err("500", error instanceof Error ? error.message : "Could not sign") };
    }
  }

  /**
   * Server-issued, single-path upload ticket (viewer voice notes). The caller
   * has already authorised the upload; the PUT to /api/storage/upload stores
   * the bytes and records the row in service mode.
   */
  async createSignedUploadUrl(path: string): Promise<Result<{ signedUrl: string; token: string; path: string }>> {
    if (!BUCKET_ID.test(this.bucket) || !isSafeObjectPath(path)) return { data: null, error: err("400", "Invalid path") };
    try {
      const { token, url } = uploadTicket(this.bucket, path);
      return { data: { signedUrl: url, token, path }, error: null };
    } catch (error) {
      return { data: null, error: err("500", error instanceof Error ? error.message : "Could not sign") };
    }
  }

  async remove(paths: string[]): Promise<Result<{ name: string }[]>> {
    const safe = paths.filter(isSafeObjectPath);
    if (!safe.length) return { data: [], error: null };
    try {
      const removed = await run(this.mode, async (db) => {
        const { rows } = await db.query(
          "DELETE FROM storage.objects WHERE bucket_id = $1 AND name = ANY($2::text[]) RETURNING name",
          [this.bucket, safe],
        );
        return rows as { name: string }[];
      });
      if (removed.length) {
        await del(removed.map((r) => blobPathname(this.bucket, r.name))).catch((error) => {
          console.error("[storage] blob delete failed (row removed):", error instanceof Error ? error.message : error);
        });
      }
      return { data: removed, error: null };
    } catch (error) {
      return { data: null, error: err("500", error instanceof Error ? error.message : "Could not delete") };
    }
  }

  /** Immediate children of `prefix` (Supabase semantics), optionally filtered. */
  async list(
    prefix = "",
    options: { search?: string; limit?: number; offset?: number } = {},
  ): Promise<Result<{ name: string; id: string; created_at: string; updated_at: string; metadata: { size: number | null; mimetype: string | null } }[]>> {
    const clean = prefix.replace(/^\/+|\/+$/g, "");
    if (clean && !isSafeObjectPath(clean)) return { data: null, error: err("400", "Invalid prefix") };
    const limit = Math.min(Math.max(options.limit ?? 100, 1), 1000);
    try {
      const rows = await run(this.mode, async (db) => {
        const { rows } = await db.query(
          `SELECT id, name, size, content_type, created_at, updated_at
             FROM storage.objects
            WHERE bucket_id = $1
              AND ($2 = '' OR name LIKE $2 || '/%')
              AND position('/' in substr(name, char_length($2) + CASE WHEN $2 = '' THEN 1 ELSE 2 END)) = 0
              AND ($3::text IS NULL OR storage.filename(name) ILIKE '%' || $3 || '%')
            ORDER BY name
            LIMIT $4 OFFSET $5`,
          [this.bucket, clean, options.search ?? null, limit, Math.max(options.offset ?? 0, 0)],
        );
        return rows as { id: string; name: string; size: number | null; content_type: string | null; created_at: Date | string; updated_at: Date | string }[];
      });
      return {
        data: rows.map((r) => ({
          id: r.id,
          name: r.name.slice(clean ? clean.length + 1 : 0),
          created_at: new Date(r.created_at).toISOString(),
          updated_at: new Date(r.updated_at).toISOString(),
          metadata: { size: r.size, mimetype: r.content_type },
        })),
        error: null,
      };
    } catch (error) {
      return { data: null, error: err("500", error instanceof Error ? error.message : "Could not list") };
    }
  }
}

export class StorageClient {
  private mode: StorageMode;

  constructor(mode: StorageMode) {
    this.mode = mode;
  }

  from(bucket: string): StorageBucket {
    return new StorageBucket(this.mode, bucket);
  }
}
