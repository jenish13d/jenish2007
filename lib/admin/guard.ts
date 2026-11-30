import type { NextResponse } from "next/server";

import { apiError } from "@/lib/http/responses";
import { RATE_LIMITS, clientIdentifier, consume } from "@/lib/security/rate-limit";
import { getServerClient, getServiceClient } from "@/lib/platform/server";

export type AdminContext = { userId: string; role: "owner" | "admin" };

/**
 * Server-side gate for every admin endpoint:
 *   1. a signed-in session (cookie, validated by Better Auth against the database),
 *   2. an active row in admin_users (provisioned explicitly; never by email),
 *   3. two-step: the account must have TOTP enabled. Better Auth only issues a
 *      session for such an account after the code is verified, so a session for
 *      it is a two-step session (Supabase called this aal2),
 *   4. optionally, the owner role.
 * Non-admins get a 404 so the panel's existence is not confirmed to them.
 */
export async function requireAdmin(
  request: Request,
  options: { ownerOnly?: boolean } = {},
): Promise<{ ok: true; ctx: AdminContext } | { ok: false; response: NextResponse }> {
  const limit = consume(`admin:${clientIdentifier(request)}`, RATE_LIMITS.admin);
  if (!limit.allowed) {
    return { ok: false, response: apiError("rate_limited", "Slow down.", { retryAfterSeconds: limit.retryAfterSeconds }) };
  }

  const supabase = await getServerClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return { ok: false, response: apiError("unauthorized", "Sign in first.") };

  const { data: role, error } = await getServiceClient().rpc("sl_is_admin", { p_user: user.id });
  if (error) {
    console.error("[admin] role lookup failed:", error.message);
    return { ok: false, response: apiError("internal_error", "Could not verify access.") };
  }
  if (role !== "owner" && role !== "admin") {
    return { ok: false, response: apiError("not_found", "Not found.") };
  }

  const { data: twoStep, error: twoStepError } = await getServiceClient().rpc("sl_two_factor_enabled", { p_user: user.id });
  if (twoStepError) {
    console.error("[admin] two-step lookup failed:", twoStepError.message);
    return { ok: false, response: apiError("internal_error", "Could not verify access.") };
  }
  if (twoStep !== true) {
    return {
      ok: false,
      response: apiError("forbidden", "Two-factor verification is required for the admin panel.", {
        meta: { mfa_required: true, mfa_enrolled: false },
      }),
    };
  }

  if (options.ownerOnly && role !== "owner") {
    return { ok: false, response: apiError("forbidden", "Only the owner can do that.") };
  }
  return { ok: true, ctx: { userId: user.id, role } };
}

export { csvCell } from "./csv.ts";
