import type { Viewport } from "next";
import type { ReactNode } from "react";

/**
 * OBS browser-source routes only (/obs, /obs?view=qr, /obs?view=ticker).
 *
 * The site-wide stylesheet paints <html> and <body> navy (globals.css:
 * `html, body { background: #0A2137 }` and `body { background: var(--background) }`)
 * and the root viewport declares `color-scheme: dark`. In an OBS Browser Source
 * that shows up as a solid rectangle behind (and without) any alert. This
 * layout makes the page canvas fully transparent for these routes only, so
 * nothing is drawn except the alert card itself.
 */
export const viewport: Viewport = {
  colorScheme: "normal",
};

const TRANSPARENT_CANVAS = `
html, body {
  background: transparent !important;
  background-color: transparent !important;
  background-image: none !important;
  color-scheme: normal;
  overflow: hidden;
}
`;

export default function ObsLayout({ children }: { children: ReactNode }) {
  return (
    <>
      <style href="sl-obs-transparent-canvas" precedence="high">
        {TRANSPARENT_CANVAS}
      </style>
      {children}
    </>
  );
}
