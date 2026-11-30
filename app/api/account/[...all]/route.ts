import { getAuth } from "@/lib/platform/auth";

/**
 * Better Auth endpoints: sign-up, sign-in, sign-out, session, email
 * verification, password reset and two-step (TOTP). See lib/platform/auth.ts.
 */
export const dynamic = "force-dynamic";

export function GET(request: Request) {
  return getAuth().handler(request);
}

export function POST(request: Request) {
  return getAuth().handler(request);
}
