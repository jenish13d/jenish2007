/**
 * Free AI providers for stickers and the backup announcer voice.
 *
 *  Images (stickers)
 *   1. Cloudflare Workers AI, FLUX.1 [schnell] — used when CLOUDFLARE_ACCOUNT_ID
 *      and CLOUDFLARE_AI_TOKEN are set. Free daily allowance (~200 images/day),
 *      no card needed, no watermark.
 *   2. Pollinations (image.pollinations.ai) — keyless fallback so stickers work
 *      with zero setup. Anonymous use is rate-limited; set POLLINATIONS_TOKEN
 *      (free signup) to lift the limits.
 *
 *  Speech (only when the OBS browser has no built-in voices)
 *   Cloudflare Workers AI, Deepgram Aura 2. Without Cloudflare configured
 *   there is no server voice and the on-screen alert carries the message.
 *
 * No provider ever sees who the viewer or creator is: only the prompt text.
 */

const CF_BASE = "https://api.cloudflare.com/client/v4/accounts";
const CF_IMAGE_MODEL = "@cf/black-forest-labs/flux-1-schnell";
const CF_SPEECH_MODEL = "@cf/deepgram/aura-2-en";
const POLLINATIONS_IMAGE = "https://image.pollinations.ai/prompt/";
const MAX_IMAGE_BYTES = 8 * 1024 * 1024;

export class AiUnavailableError extends Error {
  constructor(message: string, readonly retryable = true) {
    super(message);
    this.name = "AiUnavailableError";
  }
}

function env(name: string): string | null {
  const value = process.env[name]?.trim();
  return value ? value : null;
}

function cloudflare(): { account: string; token: string } | null {
  const account = env("CLOUDFLARE_ACCOUNT_ID");
  const token = env("CLOUDFLARE_AI_TOKEN");
  return account && token ? { account, token } : null;
}

export function aiStatus() {
  return {
    cloudflare: Boolean(cloudflare()),
    pollinationsToken: Boolean(env("POLLINATIONS_TOKEN")),
    // Stickers always have a provider: Pollinations needs no key.
    stickers: true,
    speech: Boolean(cloudflare()),
  };
}

export type GeneratedFile = { bytes: Buffer; contentType: "image/jpeg" | "image/png" | "image/webp" | "audio/mpeg"; provider: string };

function sniffImage(bytes: Buffer): GeneratedFile["contentType"] | null {
  if (bytes.length > 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return "image/jpeg";
  if (bytes.length > 8 && bytes.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))) return "image/png";
  if (bytes.length > 12 && bytes.subarray(0, 4).toString("ascii") === "RIFF" && bytes.subarray(8, 12).toString("ascii") === "WEBP") return "image/webp";
  return null;
}

/** Wraps a viewer's idea in sticker styling. The idea is the only user text sent. */
export function stickerPrompt(idea: string): string {
  return (
    `Die-cut sticker illustration of: ${idea}. ` +
    "Fun expressive cartoon style for a gaming livestream, single centered subject, " +
    "bold clean lines, vibrant colours, thick white outline, plain solid light background, " +
    "no text, no watermark, safe for all ages."
  );
}

function randomSeed(): number {
  return Math.floor(Math.random() * 2_000_000_000) + 1;
}

async function cloudflareImage(prompt: string, cf: { account: string; token: string }): Promise<GeneratedFile> {
  const response = await fetch(`${CF_BASE}/${cf.account}/ai/run/${CF_IMAGE_MODEL}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${cf.token}`, "Content-Type": "application/json" },
    body: JSON.stringify({ prompt: prompt.slice(0, 2048), steps: 6, seed: randomSeed() }),
    signal: AbortSignal.timeout(60_000),
  });
  if (!response.ok) {
    const detail = (await response.text().catch(() => "")).slice(0, 300);
    throw new AiUnavailableError(`Cloudflare image ${response.status}: ${detail}`, response.status >= 500 || response.status === 429);
  }
  const payload = (await response.json()) as { result?: { image?: string }; success?: boolean };
  const base64 = payload.result?.image;
  if (!base64) throw new AiUnavailableError("Cloudflare returned no image");
  const bytes = Buffer.from(base64, "base64");
  const contentType = sniffImage(bytes);
  if (!contentType || bytes.length > MAX_IMAGE_BYTES) throw new AiUnavailableError("Cloudflare returned an unreadable image");
  return { bytes, contentType, provider: "cloudflare" };
}

async function pollinationsImage(prompt: string): Promise<GeneratedFile> {
  const params = new URLSearchParams({
    width: "768",
    height: "768",
    model: "flux",
    nologo: "true",
    safe: "true",
    private: "true",
    seed: String(randomSeed()),
  });
  const token = env("POLLINATIONS_TOKEN");
  const response = await fetch(`${POLLINATIONS_IMAGE}${encodeURIComponent(prompt.slice(0, 1500))}?${params}`, {
    headers: token ? { Authorization: `Bearer ${token}` } : undefined,
    signal: AbortSignal.timeout(90_000),
  });
  if (!response.ok) {
    throw new AiUnavailableError(`Pollinations ${response.status}`, response.status >= 500 || response.status === 429);
  }
  const bytes = Buffer.from(await response.arrayBuffer());
  const contentType = sniffImage(bytes);
  if (!contentType || bytes.length > MAX_IMAGE_BYTES) throw new AiUnavailableError("Pollinations returned an unreadable image");
  return { bytes, contentType, provider: "pollinations" };
}

/** Generates one sticker image, trying Cloudflare first, then Pollinations. */
export async function generateStickerImage(idea: string): Promise<GeneratedFile> {
  const prompt = stickerPrompt(idea);
  const cf = cloudflare();
  if (cf) {
    try {
      return await cloudflareImage(prompt, cf);
    } catch (error) {
      console.warn("[ai] Cloudflare image failed, falling back:", error instanceof Error ? error.message : error);
    }
  }
  try {
    return await pollinationsImage(prompt);
  } catch (error) {
    if (error instanceof AiUnavailableError) throw error;
    throw new AiUnavailableError("The image service is unreachable.");
  }
}

/** Server-side voice for the OBS overlay. Null when no free voice is configured. */
export async function synthesizeSpeech(text: string): Promise<GeneratedFile | null> {
  const cf = cloudflare();
  if (!cf) return null;
  const response = await fetch(`${CF_BASE}/${cf.account}/ai/run/${CF_SPEECH_MODEL}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${cf.token}`, "Content-Type": "application/json" },
    body: JSON.stringify({ text: text.slice(0, 500), speaker: "asteria", encoding: "mp3" }),
    signal: AbortSignal.timeout(20_000),
  }).catch(() => null);
  if (!response || !response.ok) return null;

  const type = response.headers.get("content-type") ?? "";
  let bytes: Buffer;
  if (type.includes("application/json")) {
    const payload = (await response.json().catch(() => null)) as { result?: { audio?: string } } | null;
    if (!payload?.result?.audio) return null;
    bytes = Buffer.from(payload.result.audio, "base64");
  } else {
    bytes = Buffer.from(await response.arrayBuffer());
  }
  if (bytes.length < 64 || bytes.length > 5 * 1024 * 1024) return null;
  return { bytes, contentType: "audio/mpeg", provider: "cloudflare" };
}
