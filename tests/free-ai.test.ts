import assert from "node:assert/strict";
import { test } from "node:test";

import { aiStatus, stickerPrompt } from "../lib/ai/providers.ts";
import { stickerPromptProblem } from "../lib/moderation/sticker-prompt.ts";

test("ordinary sticker ideas pass the prompt filter", () => {
  for (const idea of [
    "a cat wearing a gaming headset",
    "GG EZ trophy",
    "pixel art dragon eating samosa",
    "Valorant sheriff one tap",
    "shooting star over mountains",
  ]) {
    assert.equal(stickerPromptProblem(idea), null, idea);
  }
});

test("obvious unsafe ideas are refused, including simple disguises", () => {
  for (const idea of ["naked streamer", "N4KED girl", "s3xy pose", "bloody zombie gore", "swastika flag", "nsfw meme", "nudes"]) {
    assert.notEqual(stickerPromptProblem(idea), null, idea);
  }
});

test("the viewer's idea is wrapped in safe sticker styling", () => {
  const prompt = stickerPrompt("a happy frog");
  assert.match(prompt, /a happy frog/);
  assert.match(prompt, /no text, no watermark, safe for all ages/);
});

test("stickers always have a provider; speech needs Cloudflare", () => {
  const saved = { a: process.env.CLOUDFLARE_ACCOUNT_ID, t: process.env.CLOUDFLARE_AI_TOKEN };
  delete process.env.CLOUDFLARE_ACCOUNT_ID;
  delete process.env.CLOUDFLARE_AI_TOKEN;
  assert.deepEqual(
    { stickers: aiStatus().stickers, speech: aiStatus().speech },
    { stickers: true, speech: false },
  );
  process.env.CLOUDFLARE_ACCOUNT_ID = "acc";
  process.env.CLOUDFLARE_AI_TOKEN = "tok";
  assert.equal(aiStatus().speech, true);
  if (saved.a === undefined) delete process.env.CLOUDFLARE_ACCOUNT_ID; else process.env.CLOUDFLARE_ACCOUNT_ID = saved.a;
  if (saved.t === undefined) delete process.env.CLOUDFLARE_AI_TOKEN; else process.env.CLOUDFLARE_AI_TOKEN = saved.t;
});
