"use client";

import { useState } from "react";
import Link from "next/link";
import { useRouter } from "next/navigation";

import { authClient } from "@/lib/platform/browser";
import PoweredByLumvik from "@/app/component/PoweredByLumvik";

/**
 * Reached from the password-reset email. Better Auth checks the emailed link
 * and redirects here with ?token=… (or ?error=INVALID_TOKEN when it has expired
 * or was already used). The token is single-use and valid for one hour.
 */
export default function ResetPasswordClient() {
  const router = useRouter();
  const [password, setPassword] = useState("");
  const [confirm, setConfirm] = useState("");
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const [done, setDone] = useState(false);

  async function handleSubmit(event: React.FormEvent) {
    event.preventDefault();
    setError("");

    if (password.length < 8) {
      setError("Use at least 8 characters.");
      return;
    }
    if (password !== confirm) {
      setError("The two passwords do not match.");
      return;
    }

    const params = new URLSearchParams(window.location.search);
    const token = params.get("token");
    if (!token || params.get("error")) {
      setError("This reset link has expired or was already used. Request a new one from the sign-in page.");
      return;
    }

    setLoading(true);
    try {
      const { error: resetError } = await authClient.resetPassword({ newPassword: password, token });
      if (resetError) {
        setError(
          resetError.code === "INVALID_TOKEN" || resetError.status === 400
            ? "This reset link has expired or was already used. Request a new one from the sign-in page."
            : resetError.message || "Could not update your password.",
        );
        return;
      }
      setDone(true);
      setTimeout(() => router.push("/login"), 1500);
    } catch {
      setError("Something went wrong. Please try again.");
    } finally {
      setLoading(false);
    }
  }

  return (
    <main className="flex min-h-screen flex-col items-center justify-center bg-[#0A2137] px-4 text-white">
      <form
        onSubmit={handleSubmit}
        className="w-full max-w-sm space-y-4 rounded-2xl border border-white/10 bg-white/5 p-6"
      >
        <Link href="/" className="flex items-center gap-3">
          <span className="flex h-10 w-10 items-center justify-center rounded-xl border border-white/20 bg-white/10 text-xl text-[#6CCEB0]">ϟ</span>
          <span className="text-xl font-medium tracking-tight">
            Stream<span className="text-[#6CCEB0]">Lounge</span>
          </span>
        </Link>
        <h1 className="text-xl font-semibold">Choose a new password</h1>

        {done ? (
          <p className="text-sm text-emerald-300">Password updated. Taking you to sign in…</p>
        ) : (
          <>
            <label className="block text-sm">
              New password
              <input
                type="password"
                autoComplete="new-password"
                value={password}
                onChange={(event) => setPassword(event.target.value)}
                className="mt-1 w-full rounded-lg border border-white/15 bg-black/30 px-3 py-2"
              />
            </label>
            <label className="block text-sm">
              Confirm password
              <input
                type="password"
                autoComplete="new-password"
                value={confirm}
                onChange={(event) => setConfirm(event.target.value)}
                className="mt-1 w-full rounded-lg border border-white/15 bg-black/30 px-3 py-2"
              />
            </label>
            {error ? <p className="text-sm text-red-300">{error}</p> : null}
            <button
              type="submit"
              disabled={loading}
              className="w-full rounded-lg bg-[#4D8AFF] px-4 py-2 font-medium disabled:opacity-60"
            >
              {loading ? "Saving…" : "Save password"}
            </button>
          </>
        )}

        <p className="text-center text-sm text-white/60">
          <Link href="/login" className="underline">Back to sign in</Link>
        </p>
      </form>
      <div className="mt-8 flex justify-center">
        <PoweredByLumvik />
      </div>
    </main>
  );
}
