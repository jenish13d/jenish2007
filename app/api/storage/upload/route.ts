import { put } from "@vercel/blob";

import { checkUploadAllowed, claimObject, verifyUploadTicket } from "@/lib/platform/storage";

/**
 * PUT target of a server-issued upload ticket (viewer voice notes:
 * /api/uploads/audio-ticket issues it after payment). The ticket binds one
 * bucket + path for 10 minutes; the file can be written once.
 */
export const dynamic = "force-dynamic";

// Vercel functions accept request bodies up to 4.5 MB.
const MAX_TICKET_UPLOAD_BYTES = 4 * 1024 * 1024;

export async function PUT(request: Request) {
  const url = new URL(request.url);
  const bucket = url.searchParams.get("b") ?? "";
  const path = url.searchParams.get("p") ?? "";
  const token = (request.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!verifyUploadTicket(bucket, path, token)) {
    return Response.json({ error: "Upload link invalid or expired" }, { status: 403 });
  }

  const declared = Number(request.headers.get("content-length") ?? 0);
  if (declared > MAX_TICKET_UPLOAD_BYTES) {
    return Response.json({ error: "Recording is too large" }, { status: 413 });
  }
  const body = Buffer.from(await request.arrayBuffer());
  if (!body.length || body.length > MAX_TICKET_UPLOAD_BYTES) {
    return Response.json({ error: body.length ? "Recording is too large" : "Empty upload" }, { status: body.length ? 413 : 400 });
  }

  const contentType = (request.headers.get("content-type") ?? "application/octet-stream").split(";")[0].trim();
  const refused = await checkUploadAllowed(bucket, body.length, contentType);
  if (refused) return Response.json({ error: refused.message }, { status: Number(refused.code) || 400 });

  const claim = await claimObject({ kind: "service" }, bucket, path, { size: body.length, contentType, upsert: false });
  if (claim) return Response.json({ error: claim.message }, { status: Number(claim.code) || 409 });

  try {
    await put(`${bucket}/${path}`, body, { access: "private", contentType, addRandomSuffix: false, allowOverwrite: false });
  } catch (error) {
    console.error("[storage/upload] blob put failed:", error instanceof Error ? error.message : error);
    return Response.json({ error: "Upload failed" }, { status: 500 });
  }
  return Response.json({ Key: `${bucket}/${path}` });
}
