import { z } from "zod";

import { getServerClient } from "@/lib/platform/server";
import { RATE_LIMITS, clientIdentifier, consume } from "@/lib/security/rate-limit";

/**
 * Browser storage operations, run as the signed-in user (or anon) so the
 * storage RLS policies apply: sign read links, list a folder, delete files.
 */
export const dynamic = "force-dynamic";

const bucket = z.string().regex(/^[a-z0-9][a-z0-9-]{0,62}$/);
const path = z.string().min(1).max(512);
const schema = z.discriminatedUnion("op", [
  z.object({ op: z.literal("sign"), bucket, path, expiresIn: z.number().int().positive().max(604_800).optional() }),
  z.object({ op: z.literal("signMany"), bucket, paths: z.array(path).max(200), expiresIn: z.number().int().positive().max(604_800).optional() }),
  z.object({ op: z.literal("remove"), bucket, paths: z.array(path).max(100) }),
  z.object({
    op: z.literal("list"), bucket, prefix: z.string().max(512).optional(),
    search: z.string().max(200).optional(), limit: z.number().int().min(1).max(1000).optional(), offset: z.number().int().min(0).optional(),
  }),
]);

export async function POST(request: Request) {
  const limit = consume(`storage:${clientIdentifier(request)}`, RATE_LIMITS.storageOp);
  if (!limit.allowed) return Response.json({ data: null, error: { code: "429", message: "Too many requests" } }, { status: 429 });

  const parsed = schema.safeParse(await request.json().catch(() => null));
  if (!parsed.success) return Response.json({ data: null, error: { code: "400", message: "Invalid request" } }, { status: 400 });

  const client = await getServerClient(request.headers);
  const store = client.storage.from(parsed.data.bucket);
  const body = parsed.data;
  const result =
    body.op === "sign" ? await store.createSignedUrl(body.path, body.expiresIn)
      : body.op === "signMany" ? await store.createSignedUrls(body.paths, body.expiresIn)
        : body.op === "remove" ? await store.remove(body.paths)
          : await store.list(body.prefix ?? "", { search: body.search, limit: body.limit, offset: body.offset });
  return Response.json(result, { headers: { "Cache-Control": "no-store" } });
}
