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
| Faster stickers + backup OBS voice | Free Cloudflare account → `CLOUDFLARE_ACCOUNT_ID`, `CLOUDFLARE_AI_TOKEN` (Workers AI) | Stickers already work via Pollinations (keyless, rate-limited). OBS uses the browser's own voices; if OBS has none, the on-screen alert carries the message. |
| Twitch / Kick connect | OAuth apps + keys | Not shown as available. YouTube account connection was removed on purpose (1 Dec); the channel link field remains. |
| Custom domain | Done 6 Dec 2026 | Site runs on `https://streamlounge.in` (GoDaddy DNS: two A records for @, CNAME www). Old `streamlounge-rho.vercel.app` pages redirect there; its `/api/*` stays live so old webhook/overlay URLs keep working. |
| Email from a branded address | A domain verified in Resend | Mail is sent from `streamlounge.lumvik@gmail.com` (Gmail limit ~500/day). |

## 2. Content

- **Soundboard presets: done (30 Nov).** Nine original sounds (Air Horn, Vine
  Boom, Applause, Suspense, Drumroll, Sad Trombone, Rimshot, Victory, Ding) live
  in `database/presets/` and are loaded by `scripts/seed-presets.mjs` on every
  build (idempotent). There is no voice preset ("Bruh", "Laugh"): those need a
  recorded or licensed clip. To add one, drop an mp3 into
  `database/presets/sounds/`, list it in `sounds.json`, and redeploy.

## 3. Engineering follow-ups

- **Commit a regenerated `package-lock.json`.** The lockfile was edited by
  hand during the switch. Vercel installs correctly; `npm ci` refuses. Verified
  fix (30 Nov, clean machine): `rm package-lock.json && npm install`, then
  commit the new lockfile — `npm ci`, tsc, lint, tests and build all pass on it.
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

## 4. Devices and browsers (30 Nov)

Checked on the live site at 320, 360, 768 px and desktop widths: home page,
dashboard and every studio page, with no sideways scrolling or clipped text.
Site-wide rules in `app/globals.css` (shrinkable grid items, `dvh` full-height
screens, no iOS zoom on form fields, wrapping links); Safari gets
`-webkit-backdrop-filter` on all frosted-glass effects. The public creator page
and sign-up were reviewed in code (mobile-first layouts with breakpoints) but not
yet seen with a real public creator on a phone.

## 5. What is verified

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
