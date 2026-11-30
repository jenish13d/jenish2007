import { z } from "zod";

import { getSessionUser } from "@/lib/platform/auth";
import { withRequestRole } from "@/lib/platform/db";
import type { QueryAst } from "@/lib/platform/query";
import { claimsFor } from "@/lib/platform/server";
import { executeAst } from "@/lib/platform/sql";
import { RATE_LIMITS, clientIdentifier, consume } from "@/lib/security/rate-limit";

/**
 * Data bridge for browser pages (replaces Supabase's REST API).
 *
 * The browser sends a query DESCRIPTION, never SQL. This route resolves the
 * session from the cookie and runs the query as that user's database role
 * (`authenticated`, or `anon` when signed out). Row Level Security and column
 * grants decide what comes back — the same guarantees the pages relied on when
 * they talked to Supabase directly. lib/platform/sql.ts validates every name
 * against the catalog and binds every value.
 */
export const dynamic = "force-dynamic";

const ident = z.string().regex(/^[a-z_][a-z0-9_]{0,62}$/);
const scalar = z.union([z.string().max(10_000), z.number(), z.boolean(), z.null()]);
const filter = z.object({
  col: ident,
  op: z.enum(["eq", "neq", "gt", "gte", "lt", "lte", "like", "ilike", "is", "in"]),
  value: z.union([scalar, z.array(scalar).max(500)]),
});
const single = z.enum(["one", "maybe"]).nullable();
const record = z.record(z.string(), z.unknown());

const astSchema = z.discriminatedUnion("kind", [
  z.object({
    kind: z.literal("table"),
    table: ident,
    action: z.enum(["select", "insert", "update", "upsert", "delete"]),
    columns: z.string().max(2000).nullable(),
    values: z.union([record, z.array(record).max(500)]).optional(),
    onConflict: z.string().max(200).optional(),
    ignoreDuplicates: z.boolean().optional(),
    filters: z.array(filter).max(50),
    or: z.array(z.array(filter).max(20)).max(10),
    order: z.array(z.object({ col: ident, ascending: z.boolean(), nullsFirst: z.boolean().optional() })).max(10),
    limit: z.number().int().min(0).max(1000).optional(),
    offset: z.number().int().min(0).max(1_000_000).optional(),
    returning: z.string().max(2000).nullable(),
    single,
  }),
  z.object({
    kind: z.literal("rpc"),
    fn: ident,
    args: record,
    single,
  }),
]);

const MAX_BODY_BYTES = 512 * 1024;

function json(body: unknown, status = 200) {
  return Response.json(body, { status, headers: { "Cache-Control": "no-store" } });
}

export async function POST(request: Request) {
  const limit = consume(`db:${clientIdentifier(request)}`, RATE_LIMITS.dataBridge);
  if (!limit.allowed) {
    return json({ data: null, error: { code: "rate_limited", message: "Too many requests" } }, 429);
  }

  const length = Number(request.headers.get("content-length") ?? 0);
  if (length > MAX_BODY_BYTES) {
    return json({ data: null, error: { code: "payload_too_large", message: "Request too large" } }, 413);
  }

  let parsed: QueryAst;
  try {
    const body = await request.json();
    const result = astSchema.safeParse(body);
    if (!result.success) {
      return json({ data: null, error: { code: "bad_request", message: "Invalid query" } }, 400);
    }
    parsed = result.data as QueryAst;
  } catch {
    return json({ data: null, error: { code: "bad_request", message: "Invalid JSON" } }, 400);
  }

  const user = await getSessionUser(request.headers);
  try {
    const result = await withRequestRole(claimsFor(user), (db) => executeAst(db, parsed));
    return json(result);
  } catch (error) {
    console.error("[db] bridge failed:", error instanceof Error ? error.message : error);
    return json({ data: null, error: { code: "internal_error", message: "Database unavailable" } }, 503);
  }
}
