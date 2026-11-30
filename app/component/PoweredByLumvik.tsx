/* eslint-disable @next/next/no-img-element */
import type { CSSProperties } from "react";

/**
 * "Powered by Lumvik Solutions" credit.
 *
 * Lumvik brand: warm off-white #EEE8DE, ink #111214/#1B1C19, serif wordmark.
 * The chip keeps Lumvik's own colours so it reads as Lumvik on every
 * StreamLounge surface without changing StreamLounge's theme.
 *
 * Variants
 *  - "pill":      logo + two-line label. Footers, sidebars.
 *  - "compact":   logo + single line. Under forms, tight spaces.
 *  - "watermark": small, semi-transparent, fixed bottom-right. OBS overlay.
 *                 Not clickable (OBS browser sources are not interactive).
 */

export const LUMVIK_URL = "https://lumvik-solutions.vercel.app";
export const LUMVIK_NAME = "Lumvik Solutions";

type Variant = "pill" | "compact" | "watermark";

const INK = "#1B1C19";
const PAPER = "#EEE8DE";
const SERIF = 'Zodiak, "Iowan Old Style", "Palatino Linotype", Georgia, serif';
const SANS =
  'Switzer, ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, Arial, sans-serif';

const base: CSSProperties = {
  display: "inline-flex",
  alignItems: "center",
  background: PAPER,
  color: INK,
  borderRadius: 999,
  border: "1px solid rgba(17,18,20,0.12)",
  boxShadow: "0 6px 20px rgba(0,0,0,0.25)",
  textDecoration: "none",
  lineHeight: 1,
  whiteSpace: "nowrap",
  fontFamily: SANS,
};

export default function PoweredByLumvik({
  variant = "pill",
  className,
  style,
}: {
  variant?: Variant;
  className?: string;
  style?: CSSProperties;
}) {
  if (variant === "watermark") {
    return (
      <div
        aria-label={`Powered by ${LUMVIK_NAME}`}
        className={className}
        style={{
          ...base,
          position: "fixed",
          right: 14,
          bottom: 12,
          zIndex: 50,
          gap: 6,
          padding: "4px 10px 4px 5px",
          opacity: 0.82,
          pointerEvents: "none",
          ...style,
        }}
      >
        <img src="/lumvik-logo.svg" alt="" width={16} height={16} />
        <span style={{ fontSize: 10, letterSpacing: "0.02em" }}>
          Powered by{" "}
          <strong style={{ fontFamily: SERIF, fontWeight: 600 }}>
            {LUMVIK_NAME}
          </strong>
        </span>
      </div>
    );
  }

  if (variant === "compact") {
    return (
      <a
        href={LUMVIK_URL}
        target="_blank"
        rel="noopener noreferrer"
        aria-label={`Powered by ${LUMVIK_NAME}`}
        className={className}
        style={{ ...base, gap: 7, padding: "5px 12px 5px 6px", ...style }}
      >
        <img src="/lumvik-logo.svg" alt="" width={18} height={18} />
        <span style={{ fontSize: 11 }}>
          Powered by{" "}
          <strong style={{ fontFamily: SERIF, fontWeight: 600 }}>
            {LUMVIK_NAME}
          </strong>
        </span>
      </a>
    );
  }

  return (
    <a
      href={LUMVIK_URL}
      target="_blank"
      rel="noopener noreferrer"
      aria-label={`Powered by ${LUMVIK_NAME}`}
      className={className}
      style={{ ...base, gap: 9, padding: "6px 16px 6px 7px", ...style }}
    >
      <img src="/lumvik-logo.svg" alt="" width={26} height={26} />
      <span style={{ display: "flex", flexDirection: "column", gap: 3 }}>
        <span
          style={{
            fontSize: 9,
            letterSpacing: "0.16em",
            textTransform: "uppercase",
            opacity: 0.6,
          }}
        >
          Powered by
        </span>
        <span style={{ fontFamily: SERIF, fontSize: 14, fontWeight: 600 }}>
          {LUMVIK_NAME}
        </span>
      </span>
    </a>
  );
}
