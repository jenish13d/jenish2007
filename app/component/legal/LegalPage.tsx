import Link from "next/link";
import type { ReactNode } from "react";

import PoweredByLumvik from "@/app/component/PoweredByLumvik";

export const OPERATOR = "Aryan Mukeshbhai Goswami";
export const SUPPORT_EMAIL = "streamlounge.lumvik@gmail.com";
export const UPDATED = "6 December 2026";

export const LEGAL_LINKS = [
  { href: "/terms", label: "Terms" },
  { href: "/privacy", label: "Privacy" },
  { href: "/refunds", label: "Refunds" },
  { href: "/shipping", label: "Delivery" },
  { href: "/contact", label: "Contact" },
] as const;

/** Row of policy links for footers. */
export function LegalLinks({ className = "" }: { className?: string }) {
  return (
    <nav aria-label="Policies" className={`flex flex-wrap items-center justify-center gap-x-4 gap-y-1 text-xs ${className}`}>
      {LEGAL_LINKS.map((l) => (
        <Link key={l.href} href={l.href} className="text-white/45 transition hover:text-white">
          {l.label}
        </Link>
      ))}
    </nav>
  );
}

export function Section({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section className="mt-9">
      <h2 className="text-lg font-semibold tracking-[-0.01em] text-white">{title}</h2>
      <div className="mt-3 space-y-3 text-[15px] leading-7 text-[#B8C4D9]">{children}</div>
    </section>
  );
}

export default function LegalPage({ title, intro, children }: { title: string; intro: ReactNode; children: ReactNode }) {
  return (
    <main className="min-h-screen bg-[#070B1F] text-[#F8FAFC]">
      <header className="border-b border-white/10">
        <div className="mx-auto flex max-w-3xl items-center justify-between px-5 py-5">
          <Link href="/" className="text-lg font-semibold">
            <span className="text-[#5EEAD4]">ϟ</span> Stream<span className="text-[#A78BFA]">Lounge</span>
          </Link>
          <Link href="/contact" className="text-sm text-white/60 transition hover:text-white">
            Contact
          </Link>
        </div>
      </header>

      <article className="mx-auto max-w-3xl px-5 pb-16 pt-10">
        <p className="text-[11px] font-semibold uppercase tracking-[0.22em] text-[#5EEAD4]">Policies</p>
        <h1 className="mt-3 text-3xl font-semibold tracking-[-0.03em] sm:text-4xl">{title}</h1>
        <p className="mt-2 text-xs text-white/40">Last updated {UPDATED}</p>
        <div className="mt-6 text-[15px] leading-7 text-[#B8C4D9]">{intro}</div>
        {children}
      </article>

      <footer className="flex flex-col items-center gap-4 border-t border-white/10 px-5 py-8 text-center">
        <LegalLinks />
        <PoweredByLumvik />
        <p className="text-[11px] text-white/30">
          © {new Date().getFullYear()} StreamLounge, operated by {OPERATOR}.
        </p>
      </footer>
    </main>
  );
}
