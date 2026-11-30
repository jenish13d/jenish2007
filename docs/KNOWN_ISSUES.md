# Known issues and unfinished work

An honest list, current as of the Neon / Better Auth / Vercel Blob switch
(30 Nov 2026). Nothing here is hidden behind a passing test.

---

## 1. Needs an outside account or approval

| Item | What's missing | Until then |
| --- | --- | --- |
| Real payments | Razorpay account approval → `RAZORPAY_KEY_ID`, `RAZORPAY_KEY_SECRET`, `RAZORPAY_WEBHOOK_SECRET` | Checkout returns "Could not reach the payment gateway". Razorpay **test** keys work the same way for demos. |
| Webhook delivery | Same keys + webhook URL in Razorpay | — |
| Creator payouts | Razorpay Route approval, then `update public.platform_settings set payouts_enabled = true;` | Withdrawals are refused inside the database. |
| AI stickers, server TTS voice | `OPENAI_API_KEY` | Those interactions stay off. |
| YouTube / Twitch / Kick connect | OAuth apps + keys; Google verification for YouTube (weeks) | Only listed test users can connect YouTube. |
| Custom domain | The client buys it and adds DNS records | Site runs on `streamlounge-rho.vercel.app`. |
| Email from a branded address | A domain verified in Resend | Mail is sent from `streamlounge.lumvik@gmail.com` (Gmail limit ~500/day). |

## 2. Content gaps (not code)

- **Soundboard preset library is empty.** The interaction settings reference
  presets (Air Horn, Bruh, Vine Boom…), but there are no preset sound files —
  there were none in the old Supabase project either. Upload them once as
  global presets (`soundboard_sounds` rows with `creator_id = NULL`).

## 3. Engineering follow-ups

- **Commit a regenerated `package-lock.json`.** The switch was made without
  registry access, so the lockfile was edited by hand (Supabase packages
  removed; the four new packages are pinned exactly in `package.json`). Vercel's
  install resolves them correctly, but `npm ci` will refuse until someone runs
  `npm install` once on a dev machine and commits the lockfile.
- **Rate limits are per server instance** (`lib/security/rate-limit.ts`). Fine
  at launch volume; back them with Upstash Redis before high traffic. Better
  Auth has its own login rate limiting.
- **Preview and production share one Neon database.** Migrations are additive
  and idempotent, so this is safe today. Turn on Neon preview branches before
  anyone writes a destructive migration.
- **Files are served whole** (no byte-range requests), so long audio can't be
  scrubbed. Sounds and voice notes are short, so this is not visible today.
- **Viewer voice notes are limited to 4 MB** (Vercel's request-body limit for
  the ticketed upload). Creator soundboard uploads go directly to Blob and keep
  the 10 MB limit.
- **React Compiler lint warnings** (55) remain in large client components carried
  over from the original project. They are advisories, not runtime bugs.
- Local variables in several files are still named `supabase`; they now hold the
  platform client. Rename opportunistically.

## 4. What is verified

On the preview deployment against the real Neon database, Blob store and Gmail:

- sign-up → confirmation email → confirm → signed in → dashboard;
- sign-out, wrong password refused, sign-in;
- password reset email → reset page → new password works, old one refused;
- creator saves profile and interaction prices; reads blocked for other
  creators' data, the email column, login tables, the payment ledger and admin
  functions; anonymous writes refused; tampered queries rejected;
- public creator page and interactions load for anonymous viewers;
- file upload to private Blob and back (bytes match), tampered and expired links
  refused, raw Blob URL refused, upload into another creator's folder refused,
  size/type/path limits enforced, delete removes the bytes;
- OBS overlay key issued, overlay poll works, wrong key refused;
- all studio pages load their data without failed requests.

Automated: `tsc` clean, ESLint 0 errors, 141 unit tests, and the database suites
(`scripts/db-test.sh`) as a non-superuser owner, like Neon.
