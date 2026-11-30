import { get } from "@vercel/blob";

import { getSessionUser } from "@/lib/platform/auth";
import { withRequestRole } from "@/lib/platform/db";
import { claimsFor } from "@/lib/platform/server";
import { isSafeObjectPath } from "@/lib/platform/storage";

/**
 * Serves creator profile photos and banners (/api/media/profile-media/<uid>/<file>).
 *
 * The file is only served if the storage.objects row is visible to the person
 * asking under RLS: anyone may see the photo/banner a public creator page is
 * using; a creator may always see the files in their own folder. Everything
 * else — replaced images, private pages, other buckets — is a 404.
 */
export const dynamic = "force-dynamic";

const SERVABLE_BUCKETS = new Set(["profile-media"]);

export async function GET(
  request: Request,
  { params }: { params: Promise<{ bucket: string; path: string[] }> },
) {
  const { bucket, path: segments } = await params;
  const path = (segments ?? []).join("/");
  if (!SERVABLE_BUCKETS.has(bucket) || !isSafeObjectPath(path)) {
    return new Response("Not found", { status: 404 });
  }

  const user = await getSessionUser(request.headers).catch(() => null);
  const claims = claimsFor(user);

  const visible = await withRequestRole(claims, async (db) => {
    const result = await db.query(
      "SELECT 1 FROM storage.objects WHERE bucket_id = $1 AND name = $2",
      [bucket, path],
    );
    return (result.rowCount ?? 0) > 0;
  }).catch(() => false);
  if (!visible) return new Response("Not found", { status: 404 });

  const blob = await get(`${bucket}/${path}`, { access: "private" }).catch(() => null);
  if (!blob || blob.statusCode !== 200 || !blob.stream) {
    return new Response("Not found", { status: 404 });
  }

  const contentType = blob.blob.contentType || "application/octet-stream";
  if (!/^image\/(jpeg|png|webp)$/.test(contentType)) {
    return new Response("Not found", { status: 404 });
  }

  return new Response(blob.stream, {
    status: 200,
    headers: {
      "Content-Type": contentType,
      "X-Content-Type-Options": "nosniff",
      "Content-Disposition": "inline",
      // File names are unique per upload, so a short private cache is safe.
      "Cache-Control": user ? "private, max-age=300" : "public, max-age=300, s-maxage=300",
      "Content-Security-Policy": "default-src 'none'; sandbox",
    },
  });
}
