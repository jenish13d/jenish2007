import { AiUnavailableError, generateStickerImage } from "@/lib/ai/providers";
import { stickerPromptProblem } from "@/lib/moderation/sticker-prompt";
import {
  apiError,
  apiSuccess,
  readJsonBody,
  withErrorHandling,
} from "@/lib/http/responses";
import {
  authorizePaymentToken,
  claimAiGeneration,
  releaseAiGeneration,
} from "@/lib/payments/authorize";
import {
  RATE_LIMITS,
  clientIdentifier,
  consume,
} from "@/lib/security/rate-limit";
import {
  STICKER_IMAGE_BUCKET,
  stickerPathFor,
} from "@/lib/storage/soundboard";
import { getServiceClient } from "@/lib/platform/server";
import { fieldErrors, stickerSchema } from "@/lib/validation/schemas";

/**
 * POST /api/stickers/generate
 *
 * Generates one AI sticker for one paid sticker interaction.
 *
 * What changed
 * ------------
 * The route already required a payment, but it recorded nothing about having
 * spent it. A payment token is valid for fifteen minutes, so one ₹30 payment
 * could be replayed for as many images as fit in that window, each one a call
 * to the image provider. It also accepted the "signature optional, then
 * just fetch the payment from Razorpay" fallback that let a known payment id
 * stand in for proof of purchase.
 *
 * Now: a signed token is the only accepted proof, it must have been issued for
 * a `stickers` interaction specifically, and a ledger row makes the payment
 * redeemable exactly once.
 */
export const POST = withErrorHandling("stickers/generate", async (request: Request) => {
  const body = await readJsonBody(request, 8 * 1024);
  if (!body.ok) return body.response;

  const parsed = stickerSchema.safeParse(body.value);
  if (!parsed.success) {
    return apiError("validation_failed", "Check the prompt and try again.", {
      fields: fieldErrors(parsed.error),
    });
  }

  const problem = stickerPromptProblem(parsed.data.prompt);
  if (problem) {
    return apiError("validation_failed", problem);
  }

  // Bound to the sticker interaction type: a cheaper text payment cannot be
  // redeemed for an image generation.
  const authorization = authorizePaymentToken(parsed.data.payment_token, {
    interactionType: "stickers",
  });
  if (!authorization.ok) {
    return apiError(authorization.status, authorization.reason);
  }

  const { paymentId, creatorId } = authorization.claims;

  const limit = consume(
    `sticker:${clientIdentifier(request)}`,
    RATE_LIMITS.aiGeneration,
  );
  if (!limit.allowed) {
    return apiError("rate_limited", "Too many requests. Please wait a moment.", {
      retryAfterSeconds: limit.retryAfterSeconds,
    });
  }

  const supabase = getServiceClient();

  const claimed = await claimAiGeneration(
    supabase,
    paymentId,
    "stickers",
    creatorId,
  );
  if (!claimed) {
    return apiError(
      "conflict",
      "This payment has already been used to generate a sticker.",
    );
  }

  let image: Awaited<ReturnType<typeof generateStickerImage>>;
  try {
    image = await generateStickerImage(parsed.data.prompt);
  } catch (error) {
    console.error("[stickers] generation failed:", error instanceof Error ? error.message : error);
    await releaseAiGeneration(supabase, paymentId, "stickers");
    const retryable = error instanceof AiUnavailableError ? error.retryable : true;
    return apiError("upstream_unavailable", "Could not generate a sticker right now. Please try again.", {
      retryable,
    });
  }

  // Stored server-side so the overlay can show it. The path comes from the
  // verified token, and /api/interactions looks it up the same way.
  const stickerPath = stickerPathFor(creatorId, paymentId);
  if (!stickerPath) {
    await releaseAiGeneration(supabase, paymentId, "stickers");
    return apiError("bad_request", "That payment cannot be used for a sticker.");
  }

  const { error: uploadError } = await supabase.storage
    .from(STICKER_IMAGE_BUCKET)
    .upload(stickerPath, image.bytes, {
      // The stored name always ends in .png (it is the lookup key used by
      // /api/interactions); the real type travels with the file.
      contentType: image.contentType,
      upsert: true,
    });

  if (uploadError) {
    console.error("[stickers] could not store sticker:", uploadError.message);
    await releaseAiGeneration(supabase, paymentId, "stickers");
    return apiError("upstream_unavailable", "Could not save the sticker. Please retry.", {
      retryable: true,
    });
  }

  return apiSuccess({
    image_data: `data:${image.contentType};base64,${image.bytes.toString("base64")}`,
  });
});
