import { NextResponse, type NextRequest } from "next/server";

import { safeNextPath } from "@/lib/http/safe-redirect";
import { getAuth } from "@/lib/platform/auth";
import type { ClientAuth } from "@/lib/platform/auth-state";

/**
 * Session refresh and route protection.
 *
 * Named `proxy` rather than `middleware`: Next.js 16 renamed the convention,
 * and the named export must match. The runtime is Node, not Edge, and is not
 * configurable.
 *
 * Two jobs:
 *   1. Validate the session cookie against the database (Better Auth), so a
 *      revoked or expired session is not treated as signed in.
 *   2. Keep unauthenticated visitors out of the dashboard. This is a redirect
 *      for the sake of the user experience and is NOT the authorisation
 *      boundary — every API route re-checks the session, and RLS is the real
 *      control. A cookie check at the edge of the app is not something to rely
 *      on for access control.
 */

const PROTECTED_PREFIXES = ["/dashboard", "/creator", "/admin", "/me"] as const;
const AUTH_PAGES = ["/login", "/signup"] as const;

/** Old links that should keep working. */
const LEGACY_REDIRECTS: Record<string, string> = {
  "/dashboard/settings": "/dashboard/interactions",
};

/**
 * Segment-aware prefix match. A plain `startsWith("/creator")` also matched
 * public creator pages such as `/creator_a` or `/meera`, sending their viewers
 * to the login screen.
 */
export function isProtectedPath(pathname: string): boolean {
  return PROTECTED_PREFIXES.some((prefix) => pathname === prefix || pathname.startsWith(`${prefix}/`));
}

const PROXY_AUTH_TIMEOUT_MS = 5_000;

async function resolveSession(request: NextRequest): Promise<ClientAuth> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const session = await Promise.race([
      getAuth().api.getSession({ headers: request.headers }),
      new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new Error("auth timeout")), PROXY_AUTH_TIMEOUT_MS);
      }),
    ]);
    if (!session?.user) return { status: "signed_out" };
    const u = session.user;
    return {
      status: "signed_in",
      user: {
        id: u.id,
        email: u.email,
        email_confirmed_at: u.emailVerified ? new Date(u.updatedAt).toISOString() : null,
        user_metadata: { creator_name: u.name },
      },
    };
  } catch {
    // Database or network trouble is NOT "signed out": redirecting on it is
    // what created the dashboard <-> login loop. The page re-checks.
    return { status: "error", message: "auth unavailable" };
  } finally {
    if (timer) clearTimeout(timer);
  }
}

export async function proxy(request: NextRequest) {
  const { pathname } = request.nextUrl;

  const legacy = LEGACY_REDIRECTS[pathname];
  if (legacy) {
    const target = request.nextUrl.clone();
    target.pathname = legacy;
    return NextResponse.redirect(target, 308);
  }

  const isAuthPage = AUTH_PAGES.includes(pathname as (typeof AUTH_PAGES)[number]);
  const isProtected = isProtectedPath(pathname);

  const response = NextResponse.next({ request });

  // Public pages (home, creator pages, LoungeBoard) never need the auth
  // round trip.
  if (!isAuthPage && !isProtected) {
    return response;
  }

  // A visitor with no session cookie at all is signed out; skip the lookup.
  const hasCookie = request.cookies.getAll().some((c) => c.name.startsWith("streamlounge.session_token") || c.name.startsWith("__Secure-streamlounge.session_token"));
  const auth: ClientAuth = hasCookie ? await resolveSession(request) : { status: "signed_out" };

  if (auth.status === "signed_out" && isProtected) {
    const target = request.nextUrl.clone();
    target.pathname = "/login";
    target.search = "";
    target.searchParams.set("next", pathname + request.nextUrl.search);
    return NextResponse.redirect(target);
  }

  if (auth.status === "signed_in" && isAuthPage) {
    let next = safeNextPath(request.nextUrl.searchParams.get("next"));
    // Never bounce back onto an auth page (that would loop).
    if (AUTH_PAGES.some((page) => next === page || next.startsWith(`${page}?`))) next = "/dashboard";
    return NextResponse.redirect(new URL(next, request.url));
  }

  return response;
}

export const config = {
  /**
   * Only pages that need a session decision run the proxy. The OBS overlay,
   * webhooks, static assets and public creator pages are skipped entirely.
   * API routes validate the session themselves.
   */
  matcher: [
    "/dashboard/:path*",
    "/creator/:path*",
    "/admin/:path*",
    "/me/:path*",
    "/login",
    "/signup",
  ],
};
