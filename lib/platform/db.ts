import { Pool, neonConfig, types, type PoolClient } from "@neondatabase/serverless";

import { MissingConfigError } from "../env.ts";

/**
 * Postgres access (Neon in production).
 *
 * Two trust levels, mirroring what Supabase provided:
 *
 *  - `withRequestRole(claims, fn)` runs `fn` in a transaction as the database
 *    role `anon` or `authenticated`, with `request.jwt.claims` set so that
 *    `auth.uid()` returns the signed-in user. Every Row Level Security policy
 *    and column grant in the schema applies, exactly as it did behind
 *    Supabase's API gateway.
 *  - `withService(fn)` runs as the database owner, which owns every table and
 *    so bypasses RLS. Server-only work: webhooks, the overlay endpoint, admin.
 */

if (typeof window !== "undefined") {
  throw new Error("lib/platform/db.ts is server-only.");
}

// Neon's driver speaks the Postgres protocol over WebSockets; Node 22 has a
// global WebSocket, which the driver picks up.
neonConfig.poolQueryViaFetch = false;

// Match PostgREST's JSON shapes so existing app callers keep working: bigint
// and numeric as JS numbers, timestamps as ISO strings. Scoped to the APP pool
// only — Better Auth gets its own pool with the driver's defaults, because it
// compares expiry timestamps as Date objects.
const INT8 = 20;
const NUMERIC = 1700;
const TIMESTAMP = 1114;
const TIMESTAMPTZ = 1184;
const DATE = 1082;
const appTypeParsers: Record<number, (value: string) => unknown> = {
  [INT8]: (v) => Number(v),
  [NUMERIC]: (v) => Number(v),
  [TIMESTAMPTZ]: (v) => new Date(v).toISOString(),
  [TIMESTAMP]: (v) => new Date(`${v}Z`).toISOString(),
  [DATE]: (v) => v,
};
const appTypes = {
  getTypeParser(oid: number, format?: "text" | "binary") {
    const custom = appTypeParsers[oid];
    if (custom && (format === undefined || format === "text")) return custom;
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    return (types.getTypeParser as any)(oid, format);
  },
};

function connectionString(): string {
  const value = process.env.DATABASE_URL?.trim();
  if (!value) {
    throw new MissingConfigError(
      "DATABASE_URL",
      "Create the Neon database from the Vercel project's Storage tab and connect it.",
    );
  }
  return value;
}

let pool: Pool | null = null;
let authPool: Pool | null = null;

function getPool(): Pool {
  if (!pool) {
    pool = new Pool({ connectionString: connectionString(), max: 5, idleTimeoutMillis: 10_000, types: appTypes });
  }
  return pool;
}

export type RequestClaims =
  | { role: "anon" }
  | { role: "authenticated"; sub: string; email?: string | null };

export type Queryable = Pick<PoolClient, "query">;

async function inTransaction<T>(
  setup: ((client: PoolClient) => Promise<void>) | null,
  fn: (client: Queryable) => Promise<T>,
): Promise<T> {
  const client = await getPool().connect();
  try {
    await client.query("BEGIN");
    await client.query("SET LOCAL statement_timeout = '15s'");
    await client.query("SET LOCAL TIME ZONE 'UTC'");
    if (setup) await setup(client);
    const result = await fn(client);
    await client.query("COMMIT");
    return result;
  } catch (error) {
    try {
      await client.query("ROLLBACK");
    } catch {
      // connection already broken; the pool discards it on release(error)
    }
    throw error;
  } finally {
    client.release();
  }
}

/** Run as the requesting user (or anonymous visitor). RLS applies. */
export function withRequestRole<T>(claims: RequestClaims, fn: (client: Queryable) => Promise<T>): Promise<T> {
  return inTransaction(async (client) => {
    if (claims.role === "authenticated" && !/^[0-9a-f-]{36}$/i.test(claims.sub)) {
      throw new Error("Invalid user id in request claims.");
    }
    // Claims first (as owner), then drop privileges for the rest of the transaction.
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
    await client.query(claims.role === "authenticated" ? "SET LOCAL ROLE authenticated" : "SET LOCAL ROLE anon");
  }, fn);
}

/** Run as the database owner. Bypasses RLS — server-only, trusted work. */
export function withService<T>(fn: (client: Queryable) => Promise<T>): Promise<T> {
  return inTransaction(async (client) => {
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ role: "service_role" })]);
  }, fn);
}

/**
 * A separate pool for Better Auth, with the driver's default type parsing
 * (timestamps as Date objects). Better Auth runs its own queries and only
 * touches the auth_* tables, as the database owner.
 */
export function getAuthPool(): Pool {
  if (!authPool) {
    authPool = new Pool({ connectionString: connectionString(), max: 3, idleTimeoutMillis: 10_000 });
  }
  return authPool;
}
