import { betterAuth } from "better-auth";
import { nextCookies } from "better-auth/next-js";
import { twoFactor } from "better-auth/plugins";

import { MissingConfigError } from "../env.ts";
import { getAuthPool, withService } from "./db.ts";
import { after } from "next/server";

import { sendPasswordResetEmail, sendVerificationEmail } from "./mail.ts";

/**
 * Logins (replaces Supabase Auth): email + password, email verification,
 * password reset, and TOTP two-step for the owner admin console.
 *
 * Better Auth keeps its own tables (auth_user, auth_session, …; migration
 * 0014). The rest of the schema expects one `auth.users` row per login — the
 * sign-up triggers create the creator profile and preferences from it — so the
 * hooks below write that row with the SAME uuid when a user signs up, and stamp
 * `email_confirmed_at` when they verify their email.
 */

export const AUTH_BASE_PATH = "/api/account";

export interface PlatformUser {
  id: string;
  email: string;
  email_confirmed_at: string | null;
  user_metadata: { creator_name?: string; full_name?: string };
}

function requiredSecret(): string {
  const value = process.env.BETTER_AUTH_SECRET?.trim();
  if (!value || value.length < 32) {
    throw new MissingConfigError(
      "BETTER_AUTH_SECRET",
      `At least 32 random characters. Generate: node -e "console.log(require('crypto').randomBytes(32).toString('hex'))"`,
    );
  }
  return value;
}

function https(host: string | undefined): string | null {
  return host ? `https://${host}` : null;
}

/** The URL emails link back to. Previews use their own branch URL. */
export function authBaseUrl(): string {
  if (process.env.BETTER_AUTH_URL?.trim()) return process.env.BETTER_AUTH_URL.trim();
  if (process.env.VERCEL_ENV === "preview") {
    const preview = https(process.env.VERCEL_BRANCH_URL) ?? https(process.env.VERCEL_URL);
    if (preview) return preview;
  }
  return process.env.NEXT_PUBLIC_APP_URL?.trim() || "http://localhost:3000";
}

function trustedOrigins(): string[] {
  return [
    authBaseUrl(),
    process.env.NEXT_PUBLIC_APP_URL?.trim(),
    https(process.env.VERCEL_URL),
    https(process.env.VERCEL_BRANCH_URL),
    https(process.env.VERCEL_PROJECT_PRODUCTION_URL),
  ].filter((v): v is string => Boolean(v));
}

function createAuth() {
  return betterAuth({
    appName: "StreamLounge",
    baseURL: authBaseUrl(),
    // /api/auth/* already hosts the Twitch/Kick connect routes.
    basePath: AUTH_BASE_PATH,
    secret: requiredSecret(),
    trustedOrigins: trustedOrigins(),
    database: getAuthPool(),
    user: { modelName: "auth_user" },
    session: {
      modelName: "auth_session",
      expiresIn: 60 * 60 * 24 * 30, // 30 days
      updateAge: 60 * 60 * 24, // refresh daily
    },
    account: { modelName: "auth_account" },
    verification: { modelName: "auth_verification" },
    advanced: {
      database: { generateId: "uuid" },
      cookiePrefix: "streamlounge",
      // Better Auth answers before slow work (sending email) finishes. On
      // Vercel that work must be handed to after(); otherwise the function is
      // frozen when the response goes out and the email only leaves on a later
      // request — the "confirmation mail arrives late" bug.
      backgroundTasks: { handler: after },
    },
    emailAndPassword: {
      enabled: true,
      requireEmailVerification: true,
      minPasswordLength: 8,
      maxPasswordLength: 128,
      resetPasswordTokenExpiresIn: 60 * 60,
      revokeSessionsOnPasswordReset: true,
      sendResetPassword: async ({ user, url }) => {
        await sendPasswordResetEmail(user.email, user.name, url);
      },
    },
    emailVerification: {
      sendOnSignUp: true,
      sendOnSignIn: true,
      autoSignInAfterVerification: true,
      expiresIn: 60 * 60,
      sendVerificationEmail: async ({ user, url }) => {
        await sendVerificationEmail(user.email, user.name, url);
      },
    },
    databaseHooks: {
      user: {
        create: {
          after: async (user) => {
            await withService((db) =>
              db.query(
                `INSERT INTO auth.users (id, email, raw_user_meta_data, email_confirmed_at)
                 VALUES ($1, $2, jsonb_build_object('creator_name', $3::text), CASE WHEN $4 THEN now() END)
                 ON CONFLICT (id) DO NOTHING`,
                [user.id, user.email, user.name, Boolean(user.emailVerified)],
              ),
            );
          },
        },
        update: {
          after: async (user) => {
            await withService((db) =>
              db.query(
                `UPDATE auth.users
                    SET email = $2,
                        email_confirmed_at = CASE WHEN $3 THEN coalesce(email_confirmed_at, now()) ELSE email_confirmed_at END
                  WHERE id = $1`,
                [user.id, user.email, Boolean(user.emailVerified)],
              ),
            );
          },
        },
      },
    },
    plugins: [
      twoFactor({
        issuer: "StreamLounge",
        schema: { twoFactor: { modelName: "auth_two_factor" } },
      }),
      nextCookies(),
    ],
  });
}

let instance: ReturnType<typeof createAuth> | null = null;

/** Created on first use, so a missing secret never breaks the build. */
export function getAuth() {
  if (!instance) instance = createAuth();
  return instance;
}

/** The signed-in user for this request, or null. */
export async function getSessionUser(headers: Headers): Promise<PlatformUser | null> {
  try {
    const session = await getAuth().api.getSession({ headers });
    if (!session?.user) return null;
    const { user } = session;
    return {
      id: user.id,
      email: user.email,
      email_confirmed_at: user.emailVerified ? new Date(user.updatedAt).toISOString() : null,
      user_metadata: { creator_name: user.name, full_name: user.name },
    };
  } catch (error) {
    console.error("[auth] session lookup failed:", error instanceof Error ? error.message : error);
    return null;
  }
}
