# StreamLounge

Viewer-triggered alerts for live streamers. Viewers send messages, voice notes,
soundboard clips, AI stickers, spin-wheel results and challenges; each appears
on the creator's stream through a single OBS browser source. Creators control
which interactions are on offer and what each costs.

Next.js 16 (App Router) · React 19 · TypeScript · Neon Postgres · Better Auth · Vercel Blob · Razorpay.

---

## 1. Running it

```bash
npm install
cp .env.example .env.local      # then fill in the values
npm run dev
```

Checks:

```bash
npm run typecheck   # tsc --noEmit
npm run lint        # eslint
npm test            # node --test
npm run check       # all three
npm run build       # production build
```

Node 20.9 or newer is required (Next.js 16 minimum).

---

## 2. Architecture

```
app/
  page.tsx                     landing (server component, no client JS)
  [username]/                  public creator page — the viewer's interaction UI
  obs/                         OBS browser source overlay (authorised by overlay key)
  login/ signup/               auth
  creator/                     public-page editor
  dashboard/                   overview, interactions, earnings, analytics, soundboard
  api/                         route handlers
lib/
  env.ts                       validated configuration, no fallback secrets
  db/types.ts                  typed database records
  interactions/registry.ts     the interaction catalogue — single source of truth
  validation/schemas.ts        Zod request schemas, shared with the tests
  http/responses.ts            API envelopes and error redaction
  security/rate-limit.ts       per-endpoint limits
  payments/                    Razorpay client, signatures, tokens, pricing, authorisation
  overlay/                     overlay keys, playback tokens, themes
  storage/                     bucket paths, upload limits, signed URLs
  submissions/repository.ts    submission insertion and overlay queue
  integrations/youtube.ts      OAuth and Data API
  platform/                    database, logins, files and mail (see below)
database/
  00_platform.sql              roles, auth.uid(), auth.users, storage.objects
  baseline/                    the original StreamLounge schema
  migrations/                  versioned SQL, applied in order on every deploy
  tests/                       RLS / ledger / admin / sign-up database tests
scripts/
  migrate.mjs                  runs before `next build` on Vercel
  db-test.sh                   loads everything into a throwaway Postgres and tests it
tests/                         node --test suites
proxy.ts                       session check and dashboard redirects
```

Authenticated pages are thin dynamic server shells over client components, so
they are never prerendered at build time.

### The platform layer (`lib/platform/`)

StreamLounge's tables, Row Level Security policies and SQL functions were
written for Supabase. They now run unchanged on **Neon Postgres**, because
`database/00_platform.sql` provides what they relied on: the `anon` /
`authenticated` roles, `auth.uid()`, `auth.users` and `storage.objects`.

| Need | Module | How |
| --- | --- | --- |
| Data, as the signed-in creator (or anon) | `server.ts` → `getServerClient()`; `browser.ts` → `getBrowserClient()` | Same `.from().select().eq()` / `.rpc()` API as before. Each request runs in a transaction as role `authenticated`/`anon` with `request.jwt.claims` set, so **every RLS policy applies**. Browser queries go to `/api/db` as a description (never SQL); `sql.ts` validates every name against the catalog and binds every value. |
| Data, trusted server work | `server.ts` → `getServiceClient()` | Runs as the database owner, bypassing RLS — webhook, overlay, admin only. |
| Logins | `auth.ts` (server), `browser.ts` → `authClient` | Better Auth at `/api/account/*`: email + password, email verification, password reset, TOTP two-step for the owner console. Hooks keep `auth.users` in step, so the sign-up triggers still create profiles. |
| Files | `storage.ts` | Bytes in a **private** Vercel Blob store; each file's `storage.objects` row is written as the requesting user, so the storage RLS policies decide access. Reads use 1-hour signed links to `/api/storage/object`. Large browser uploads go straight to Blob with a token issued only after that RLS check. |
| Email | `mail.ts` | SMTP. Today Gmail (`SMTP_USER` / `SMTP_PASS`); for a custom domain set `SMTP_HOST=smtp.resend.com` and `MAIL_FROM`. |

---

## 3. Database

`npm run build` runs `scripts/migrate.mjs` first: the platform layer, then the
baseline and every migration not yet recorded in `platform.schema_migrations`,
each in its own transaction. A migration that was applied and then edited fails
the build — add a new file instead. Preview and production share one database,
so migrations must stay additive and idempotent.

Test locally (needs Postgres 16 binaries): `bash scripts/db-test.sh`. It loads
everything as a non-superuser owner, like Neon, applies every migration twice,
and runs the RLS, ledger, preferences, admin, LoungeBoard, connections, payout
and sign-up suites.

### Storage buckets

| Bucket | Contents |
| --- | --- |
| `soundboard-audio` | creator sound clips |
| `soundboard-images` | sound artwork |
| `interaction-audio` | viewer voice notes |
| `sticker-images` | generated stickers |

All are private. Size and type limits live in `storage.buckets` and are enforced
before any bytes are accepted.

---

## 4. OBS setup

1. In StreamLounge, open **Dashboard → OBS Setup** and copy the browser source URL.
2. In OBS, add a **Browser** source and paste it.
3. Size: **720 × 304** (or 1920 × 1080). The background is transparent already.
4. Enable *Shutdown source when not visible* and *Refresh browser when scene
   becomes active*.

The URL looks like `https://your-domain.com/obs?key=…&theme=gold`.

**That key is a credential.** Anyone holding it receives your alerts instead of
your stream, because polling the event endpoint claims the next queued alert.
Do not show the URL on stream or paste it in chat. If it leaks, use **Rotate
overlay key** in the dashboard and paste the new URL into OBS; the old one stops
working immediately.

Themes: `gold` (default), `cyber-blue`, `crimson`, `violet`, `emerald`, `rose`.

---

## 5. Payments

```
POST /api/payments/create-order   username + interaction type + amount
                                  → server resolves price, creates a Razorpay
                                    order with creator and interaction bound
                                    into its notes

   Razorpay Checkout in the browser

POST /api/payments/verify         order id + payment id + checkout signature
                                  → HMAC check, then an independent query to
                                    Razorpay, then the order's notes decide
                                    which creator and interaction this is for
                                  → returns a signed 15-minute payment token

POST /api/interactions            payment token + content
                                  → token is the authority for creator,
                                    interaction and amount; one submission per
                                    payment, enforced by a unique index
```

The payment token is the only accepted proof of payment. Endpoints never accept
a creator id, an interaction type or an amount from the request body.

Webhook: `POST /api/payments/webhook`, events `payment.captured` and
`order.paid`. It recovers a payment into a submission when the viewer closed the
tab before submitting. It is idempotent through the same unique index, returns
2xx for anything a retry will not fix, and 5xx only for transient failures.

---

## 6. Rate limiting — read this before scaling out

`lib/security/rate-limit.ts` is an **in-process** fixed-window counter. On a
single long-lived server it is a correct limiter. On a horizontally scaled or
serverless deployment each instance keeps its own counter, so the effective
limit is the configured limit multiplied by the number of live instances.

It is a real mitigation against casual abuse and runaway client loops. It is not
a substitute for a shared store. Before running more than one instance, back
`consume()` with Upstash Redis or a Postgres table; the call sites do not change.

The two endpoints that cost money per call — `/api/tts` and
`/api/stickers/generate` — do not rely on rate limiting alone. Each requires a
verified payment token and consumes a single-use row in `ai_generation_claims`,
which is enforced by a primary key and therefore holds across instances.

---

## 7. Deployment checklist

- [ ] `NEXT_PUBLIC_APP_URL` set to the production HTTPS origin, no trailing slash
- [ ] Neon connected (`DATABASE_URL`, `DATABASE_URL_UNPOOLED`) and Blob connected, private (`BLOB_READ_WRITE_TOKEN`)
- [ ] `BETTER_AUTH_SECRET` and `STORAGE_SIGNING_SECRET` set (32+ random characters each)
- [ ] `SMTP_USER` / `SMTP_PASS` set, and a test sign-up email arrives
- [ ] `OVERLAY_SIGNING_SECRET` and `PAYMENT_SIGNING_SECRET` set to two different 32+ character random values
- [ ] Live Razorpay keys, and `RAZORPAY_WEBHOOK_SECRET` matching the dashboard
- [ ] Webhook URL registered with `payment.captured`, `order.paid`, `refund.processed` and the `payment.dispute.*` events
- [ ] `curl https://your-domain.com/api/payments/webhook` reports `healthy`
- [ ] Build log shows `[migrate] database is up to date` (or the files it applied)
- [ ] Google OAuth redirect URI registered, if YouTube features are in use
- [ ] `npm run check && npm run build` pass

See `docs/KNOWN_ISSUES.md` for what is not finished.

## Powered by Lumvik Solutions

StreamLounge is designed and engineered by [Lumvik Solutions](https://lumvik-solutions.vercel.app).
The credit is one component, `app/component/PoweredByLumvik.tsx` (+ `.module.css`, logo `public/lumvik-logo.svg`):
a signature band with portfolio and contact links in the landing footer, a one-line credit on public, auth and
viewer pages, and a signature card in the dashboard sidebar. Nothing is added to creators' OBS overlays.
