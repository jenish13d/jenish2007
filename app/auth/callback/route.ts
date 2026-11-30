import { NextResponse } from "next/server";

/**
 * GET /auth/callback
 *
 * Former landing point for Supabase email links. Email confirmation and
 * password reset links now go through Better Auth (/api/account/*), so any old
 * link still in an inbox lands on sign-in with a clear message.
 */
export const dynamic = "force-dynamic";

export function GET(request: Request) {
  const url = new URL(request.url);
  const failure = new URL("/login", url.origin);
  failure.searchParams.set("error", "link_expired");
  return NextResponse.redirect(failure);
}
