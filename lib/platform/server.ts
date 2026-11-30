import { headers as nextHeaders } from "next/headers";

import { getAuth, getSessionUser, type PlatformUser } from "./auth.ts";
import { withRequestRole, withService, type RequestClaims } from "./db.ts";
import { DataClient, type QueryAst } from "./query.ts";
import { executeAst } from "./sql.ts";
import { StorageClient } from "./storage.ts";

/**
 * Server-side data clients (replace lib/supabase/server.ts and service.ts).
 *
 *  getServerClient()   acts as the signed-in creator, or as an anonymous
 *                      visitor. RLS applies. Use in route handlers.
 *  getServiceClient()  acts as the database owner. Bypasses RLS. Only for
 *                      trusted server work: webhooks, overlay, admin.
 *
 * Both keep the chaining API the app was written against
 * (`.from().select().eq()`, `.rpc()`, `.storage.from()`, `.auth.getUser()`).
 */

export function claimsFor(user: PlatformUser | null): RequestClaims {
  return user ? { role: "authenticated", sub: user.id, email: user.email } : { role: "anon" };
}

type AuthResult =
  | { data: { user: PlatformUser }; error: null }
  | { data: { user: null }; error: { name: string; message: string; status: number } };

class ServerAuth {
  private user: () => Promise<PlatformUser | null>;

  constructor(user: () => Promise<PlatformUser | null>) {
    this.user = user;
  }

  async getUser(): Promise<AuthResult> {
    const user = await this.user();
    return user
      ? { data: { user }, error: null }
      : { data: { user: null }, error: { name: "AuthSessionMissingError", message: "Auth session missing!", status: 401 } };
  }

  async signOut(): Promise<{ error: null | { message: string } }> {
    try {
      await getAuth().api.signOut({ headers: await nextHeaders() });
      return { error: null };
    } catch (error) {
      return { error: { message: error instanceof Error ? error.message : "Sign out failed" } };
    }
  }
}

export class ServerDataClient extends DataClient {
  readonly auth: ServerAuth;
  readonly storage: StorageClient;

  constructor(claims: RequestClaims | "service", user: () => Promise<PlatformUser | null>) {
    const executor = (ast: QueryAst) =>
      claims === "service"
        ? withService((db) => executeAst(db, ast))
        : withRequestRole(claims, (db) => executeAst(db, ast));
    super(executor);
    this.auth = new ServerAuth(user);
    this.storage = new StorageClient(claims === "service" ? { kind: "service" } : { kind: "user", claims });
  }
}

/** The client for this request, acting as the signed-in user (or anon). */
export async function getServerClient(requestHeaders?: Headers): Promise<ServerDataClient> {
  const h = requestHeaders ?? (await nextHeaders());
  const user = await getSessionUser(h);
  return new ServerDataClient(claimsFor(user), async () => user);
}

/** Owner-level client. Server-only; never import into client components. */
export function getServiceClient(): ServerDataClient {
  if (typeof window !== "undefined") {
    throw new Error("getServiceClient() is server-only.");
  }
  return new ServerDataClient("service", async () => null);
}

/** The signed-in user for this request, or null. */
export async function getAuthenticatedUser(requestHeaders?: Headers): Promise<PlatformUser | null> {
  return getSessionUser(requestHeaders ?? (await nextHeaders()));
}

export type { PlatformUser };

/** Type for library functions that accept either client. */
export type PlatformClient = ServerDataClient;
