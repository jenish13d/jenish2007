"use client";

import { useRef, useState } from "react";

import { getBrowserClient } from "@/lib/platform/browser";

/**
 * Upload field for a creator's profile photo or banner.
 *
 * The picked image is resized and re-encoded in the browser (strips location
 * and camera metadata, keeps uploads small), uploaded to the creator's own
 * folder in the private profile-media bucket, saved to their profile straight
 * away, and the previous file is deleted. Pages show it via /api/media/...
 */

const BUCKET = "profile-media";
const MEDIA_PREFIX = `/api/media/${BUCKET}/`;
const MAX_INPUT_BYTES = 15 * 1024 * 1024;

type Kind = "avatar" | "banner";

const SPEC: Record<Kind, { column: "profile_image_url" | "banner_image_url"; width: number; height: number; crop: boolean; hint: string }> = {
  avatar: { column: "profile_image_url", width: 512, height: 512, crop: true, hint: "Square works best. JPG, PNG or WebP." },
  banner: { column: "banner_image_url", width: 1600, height: 600, crop: true, hint: "Wide image, about 1600 × 600. JPG, PNG or WebP." },
};

function loadImage(file: File): Promise<HTMLImageElement> {
  return new Promise((resolve, reject) => {
    const url = URL.createObjectURL(file);
    const img = new Image();
    img.onload = () => { URL.revokeObjectURL(url); resolve(img); };
    img.onerror = () => { URL.revokeObjectURL(url); reject(new Error("This image couldn't be opened. Try a JPG or PNG.")); };
    img.src = url;
  });
}

function canvasToBlob(canvas: HTMLCanvasElement, type: string, quality: number): Promise<Blob | null> {
  return new Promise((resolve) => canvas.toBlob(resolve, type, quality));
}

async function prepare(file: File, kind: Kind): Promise<{ blob: Blob; ext: string; type: string }> {
  const spec = SPEC[kind];
  const img = await loadImage(file);
  const sw = img.naturalWidth;
  const sh = img.naturalHeight;
  if (!sw || !sh) throw new Error("This image couldn't be opened. Try a JPG or PNG.");

  // Cover-crop to the target shape, never upscaling.
  const targetRatio = spec.width / spec.height;
  let cropW = sw;
  let cropH = sh;
  if (spec.crop) {
    if (sw / sh > targetRatio) cropW = Math.round(sh * targetRatio);
    else cropH = Math.round(sw / targetRatio);
  }
  const scale = Math.min(1, spec.width / cropW);
  const outW = Math.max(1, Math.round(cropW * scale));
  const outH = Math.max(1, Math.round(cropH * scale));

  const canvas = document.createElement("canvas");
  canvas.width = outW;
  canvas.height = outH;
  const ctx = canvas.getContext("2d");
  if (!ctx) throw new Error("Your browser couldn't process this image.");
  ctx.imageSmoothingQuality = "high";
  ctx.drawImage(img, Math.round((sw - cropW) / 2), Math.round((sh - cropH) / 2), cropW, cropH, 0, 0, outW, outH);

  // WebP where the browser can encode it (Chrome, Firefox, Edge, newer
  // Safari); JPEG otherwise.
  const webp = await canvasToBlob(canvas, "image/webp", 0.86);
  if (webp && webp.type === "image/webp") return { blob: webp, ext: "webp", type: "image/webp" };
  const jpeg = await canvasToBlob(canvas, "image/jpeg", 0.88);
  if (!jpeg) throw new Error("Your browser couldn't process this image.");
  return { blob: jpeg, ext: "jpg", type: "image/jpeg" };
}

function ownPath(url: string, userId: string): string | null {
  if (!url.startsWith(MEDIA_PREFIX)) return null;
  const path = url.slice(MEDIA_PREFIX.length);
  return path.startsWith(`${userId}/`) ? path : null;
}

export default function ImageUploadField({
  kind,
  label,
  value,
  userId,
  onChange,
}: {
  kind: Kind;
  label: string;
  value: string;
  userId: string | null;
  onChange: (url: string) => void;
}) {
  const input = useRef<HTMLInputElement>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [failed, setFailed] = useState(false);
  const spec = SPEC[kind];

  async function persist(url: string, previous: string) {
    if (!userId) throw new Error("Please sign in again.");
    const supabase = getBrowserClient();
    const { error: saveError } = await supabase
      .from("creator_profiles")
      .update({ [spec.column]: url })
      .eq("id", userId);
    if (saveError) throw new Error(saveError.message || "Couldn't save the image.");
    onChange(url);
    setFailed(false);
    const old = ownPath(previous, userId);
    if (old && old !== ownPath(url, userId)) {
      await supabase.storage.from(BUCKET).remove([old]).catch(() => undefined);
    }
  }

  async function onPick(file: File | undefined) {
    if (!file) return;
    setError(null);
    if (!userId) { setError("Please sign in again."); return; }
    if (!file.type.startsWith("image/") || file.type === "image/gif" || file.type === "image/svg+xml") {
      setError("Please choose a JPG, PNG or WebP image.");
      return;
    }
    if (file.size > MAX_INPUT_BYTES) { setError("That image is over 15 MB. Please choose a smaller one."); return; }

    setBusy(true);
    try {
      const { blob, ext, type } = await prepare(file, kind);
      const stamp = `${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`;
      const path = `${userId}/${kind}-${stamp}.${ext}`;
      const supabase = getBrowserClient();
      const { error: uploadError } = await supabase.storage.from(BUCKET).upload(path, blob, { contentType: type, upsert: false });
      if (uploadError) throw new Error(uploadError.message || "Upload failed. Please try again.");
      await persist(`${MEDIA_PREFIX}${path}`, value);
    } catch (e) {
      setError(e instanceof Error ? e.message : "Upload failed. Please try again.");
    } finally {
      setBusy(false);
      if (input.current) input.current.value = "";
    }
  }

  async function onRemove() {
    setError(null);
    setBusy(true);
    try {
      await persist("", value);
    } catch (e) {
      setError(e instanceof Error ? e.message : "Couldn't remove the image.");
    } finally {
      setBusy(false);
    }
  }

  const hasImage = Boolean(value) && !failed;

  return (
    <div>
      <p className="mb-2 text-xs font-semibold text-[#CBD5E1]">{label}</p>
      <div className="flex items-center gap-3 rounded-2xl border border-white/10 bg-white/[0.04] p-3">
        <div
          className={`shrink-0 overflow-hidden border border-white/10 bg-gradient-to-br from-[#101A4A] to-[#3B1B6E] ${
            kind === "avatar" ? "h-14 w-14 rounded-2xl" : "h-14 w-24 rounded-xl"
          }`}
        >
          {hasImage && (
            // eslint-disable-next-line @next/next/no-img-element
            <img src={value} alt="" onError={() => setFailed(true)} className="h-full w-full object-cover" />
          )}
        </div>
        <div className="min-w-0 flex-1">
          <div className="flex flex-wrap gap-2">
            <button
              type="button"
              disabled={busy}
              onClick={() => input.current?.click()}
              className="rounded-full bg-[#5EEAD4] px-4 py-2 text-xs font-semibold text-[#04201C] hover:bg-[#7DF0DF] disabled:opacity-60"
            >
              {busy ? "Uploading…" : hasImage ? "Replace" : "Upload"}
            </button>
            {hasImage && !busy && (
              <button
                type="button"
                onClick={onRemove}
                className="rounded-full border border-white/10 bg-white/[0.05] px-4 py-2 text-xs font-semibold text-[#CBD5E1] hover:border-rose-300/40 hover:text-rose-200"
              >
                Remove
              </button>
            )}
          </div>
          <p className="mt-1.5 text-[11px] leading-4 text-[#8A97B5]">{spec.hint}</p>
        </div>
      </div>
      {error && <p role="alert" className="mt-2 text-xs text-rose-300">{error}</p>}
      <input
        ref={input}
        type="file"
        accept="image/jpeg,image/png,image/webp"
        className="sr-only"
        tabIndex={-1}
        onChange={(e) => onPick(e.target.files?.[0])}
      />
    </div>
  );
}
