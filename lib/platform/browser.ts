"use client";

import { upload as blobUpload } from "@vercel/blob/client";
import { twoFactorClient } from "better-auth/client/plugins";
import { createAuthClient } from "better-auth/react";

import { DataClient, type PlatformError, type QueryAst, type QueryResult } from "./query.ts";

/**
 * Browser client (replaces lib/supabase/browser.ts). Same calling style the
 * pages already use:
 *   client.from(t).select(...)…   → POST /api/db (runs as the signed-in user)
 *   client.rpc(fn, args)           → POST /api/db
 *   client.storage.from(b)…        → /api/storage/* (RLS-checked) and direct
 *                                     browser→Blob uploads for large files
 *   client.auth.getUser()/signOut  → Better Auth session
 * Logins themselves (sign-up, sign-in, reset, two-step) use `authClient`.
 */

export const authClient = createAuthClient({
  basePath: "/api/account",
  plugins: [twoFactorClient()],
});

const REQUEST_TIMEOUT_MS = 15_000;

async function postJson<T>(url: string, body: unknown): Promise<T> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), REQUEST_TIMEOUT_MS);
  try {
    const response = await fetch(url, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      credentials: "same-origin",
      body: JSON.stringify(body),
      signal: controller.signal,
    });
    return (await response.json()) as T;
  } finally {
    clearTimeout(timer);
  }
}

function failure(error: unknown, code = "network_error"): { data: null; error: PlatformError } {
  const aborted = error instanceof DOMException && error.name === "AbortError";
  return {
    data: null,
    error: { code: aborted ? "timeout" : code, message: aborted ? "The request timed out." : error instanceof Error ? error.message : "Request failed" },
  };
}

async function executeRemote(ast: QueryAst): Promise<QueryResult> {
  try {
    return await postJson<QueryResult>("/api/db", ast);
  } catch (error) {
    return failure(error);
  }
}

export interface BrowserUser {
  id: string;
  email: string;
  email_confirmed_at: string | null;
  user_metadata: { creator_name?: string; full_name?: string };
}

type AuthError = { name: string; message: string; status?: number };
export type UserResponse = { data: { user: BrowserUser }; error: null } | { data: { user: null }; error: AuthError };

class BrowserAuth {
  async getUser(): Promise<UserResponse> {
    try {
      const { data, error } = await authClient.getSession();
      if (error) {
        const status = error.status ?? 500;
        return {
          data: { user: null },
          error: { name: status === 401 ? "AuthSessionMissingError" : "AuthRetryableFetchError", message: error.message ?? "Session error", status },
        };
      }
      if (!data?.user) return { data: { user: null }, error: { name: "AuthSessionMissingError", message: "Auth session missing!", status: 401 } };
      const u = data.user;
      return {
        data: {
          user: {
            id: u.id,
            email: u.email,
            email_confirmed_at: u.emailVerified ? new Date(u.updatedAt).toISOString() : null,
            user_metadata: { creator_name: u.name, full_name: u.name },
          },
        },
        error: null,
      };
    } catch (error) {
      return { data: { user: null }, error: { name: "AuthRetryableFetchError", message: error instanceof Error ? error.message : "Network error" } };
    }
  }

  async signOut(): Promise<{ error: { message: string } | null }> {
    try {
      const { error } = await authClient.signOut();
      return { error: error ? { message: error.message ?? "Sign out failed" } : null };
    } catch (error) {
      return { error: { message: error instanceof Error ? error.message : "Sign out failed" } };
    }
  }
}

type StorageResult<T> = { data: T | null; error: PlatformError | null };

class BrowserBucket {
  private bucket: string;

  constructor(bucket: string) {
    this.bucket = bucket;
  }

  private op<T>(body: Record<string, unknown>): Promise<StorageResult<T>> {
    return postJson<StorageResult<T>>("/api/storage/op", { bucket: this.bucket, ...body }).catch((error) => failure(error));
  }

  async upload(
    path: string,
    file: File | Blob,
    options: { contentType?: string; upsert?: boolean; cacheControl?: string } = {},
  ): Promise<StorageResult<{ path: string }>> {
    const contentType = options.contentType || file.type || "application/octet-stream";
    try {
      await blobUpload(`${this.bucket}/${path}`, file, {
        access: "private",
        handleUploadUrl: "/api/storage/blob",
        contentType,
        clientPayload: JSON.stringify({ size: file.size, contentType, upsert: Boolean(options.upsert) }),
      });
      return { data: { path }, error: null };
    } catch (error) {
      const message = error instanceof Error ? error.message : "Upload failed";
      // A refused token leaves nothing behind; a failed transfer leaves a
      // claimed row — release it so the path can be retried.
      if (!/already exists|can't upload|Sign in|Invalid/i.test(message)) {
        await this.remove([path]).catch(() => {});
      }
      return { data: null, error: { code: /already exists/i.test(message) ? "409" : "400", message } };
    }
  }

  createSignedUrl(path: string, expiresIn?: number) {
    return this.op<{ signedUrl: string }>({ op: "sign", path, expiresIn });
  }

  createSignedUrls(paths: string[], expiresIn?: number) {
    return this.op<{ path: string; signedUrl: string | null; error: string | null }[]>({ op: "signMany", paths, expiresIn });
  }

  remove(paths: string[]) {
    return this.op<{ name: string }[]>({ op: "remove", paths });
  }

  list(prefix = "", options: { search?: string; limit?: number; offset?: number } = {}) {
    return this.op<{ name: string; id: string; created_at: string; updated_at: string; metadata: { size: number | null; mimetype: string | null } }[]>({
      op: "list",
      prefix,
      ...options,
    });
  }
}

class BrowserStorage {
  from(bucket: string): BrowserBucket {
    return new BrowserBucket(bucket);
  }
}

export class BrowserDataClient extends DataClient {
  readonly auth = new BrowserAuth();
  readonly storage = new BrowserStorage();

  constructor() {
    super(executeRemote);
  }
}

let client: BrowserDataClient | null = null;

export function getBrowserClient(): BrowserDataClient {
  if (!client) client = new BrowserDataClient();
  return client;
}
