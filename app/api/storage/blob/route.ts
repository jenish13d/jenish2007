import { handleUpload, type HandleUploadBody } from "@vercel/blob/client";

import { getSessionUser } from "@/lib/platform/auth";
import { claimsFor } from "@/lib/platform/server";
import { checkUploadAllowed, claimObject, isSafeObjectPath } from "@/lib/platform/storage";

/**
 * Direct browser→Blob uploads for files that may exceed the 4.5 MB function
 * limit (creator soundboard audio and images). Before a client token is
 * issued, the file's row is claimed AS THE SIGNED-IN USER, so the storage RLS
 * policy (creators may only write inside their own folder) decides, and the
 * bucket's size and type limits are enforced on the token itself.
 */
export const dynamic = "force-dynamic";

interface ClientPayload {
  size: number;
  contentType: string;
  upsert?: boolean;
}

export async function POST(request: Request) {
  const body = (await request.json()) as HandleUploadBody;
  const user = await getSessionUser(request.headers);

  try {
    const result = await handleUpload({
      body,
      request,
      onBeforeGenerateToken: async (pathname, clientPayload) => {
        if (!user) throw new Error("Sign in to upload files.");
        const slash = pathname.indexOf("/");
        const bucket = pathname.slice(0, slash);
        const path = pathname.slice(slash + 1);
        if (slash < 1 || !isSafeObjectPath(path)) throw new Error("Invalid file path.");

        let payload: ClientPayload;
        try {
          payload = JSON.parse(clientPayload ?? "{}") as ClientPayload;
        } catch {
          throw new Error("Invalid upload request.");
        }
        const size = Number(payload.size);
        const contentType = String(payload.contentType || "");
        if (!Number.isFinite(size) || size <= 0 || !contentType) throw new Error("Invalid upload request.");

        const refused = await checkUploadAllowed(bucket, size, contentType);
        if (refused) throw new Error(refused.message);

        const claim = await claimObject({ kind: "user", claims: claimsFor(user) }, bucket, path, {
          size,
          contentType,
          upsert: Boolean(payload.upsert),
        });
        if (claim) throw new Error(claim.code === "409" ? "The resource already exists" : "You can't upload to that location.");

        return {
          allowedContentTypes: [contentType],
          maximumSizeInBytes: size,
          addRandomSuffix: false,
          allowOverwrite: Boolean(payload.upsert),
          tokenPayload: JSON.stringify({ bucket, path, userId: user.id }),
        };
      },
      onUploadCompleted: async () => {
        // The row was claimed before the token was issued; nothing to do.
      },
    });
    return Response.json(result);
  } catch (error) {
    return Response.json({ error: error instanceof Error ? error.message : "Upload refused" }, { status: 400 });
  }
}
