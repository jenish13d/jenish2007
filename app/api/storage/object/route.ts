import { get } from "@vercel/blob";

import { verifyReadLink } from "@/lib/platform/storage";

/**
 * Serves a private file to a holder of a valid, unexpired signed link
 * (minted by StorageBucket.createSignedUrl after the RLS check passed).
 * Served whole (no byte ranges): sounds and voice notes are small.
 */
export const dynamic = "force-dynamic";

export async function GET(request: Request) {
  const link = verifyReadLink(new URL(request.url).searchParams);
  if (!link) return new Response("Link invalid or expired", { status: 403 });

  const result = await get(`${link.bucket}/${link.path}`, { access: "private" }).catch(() => null);

  if (!result || result.statusCode !== 200 || !result.stream) {
    return new Response("Not found", { status: 404 });
  }

  const headers = new Headers({
    "Content-Type": result.blob.contentType || "application/octet-stream",
    "X-Content-Type-Options": "nosniff",
    "Cache-Control": "private, max-age=300",
    "Content-Disposition": "inline",
  });
  return new Response(result.stream, { status: 200, headers });
}
