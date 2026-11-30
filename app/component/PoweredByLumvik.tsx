/* eslint-disable @next/next/no-img-element */
import styles from "./PoweredByLumvik.module.css";

/**
 * Lumvik Solutions studio credit.
 *
 *  - "footer":  full signature band for the landing page footer — mark,
 *               wordmark, one-line studio statement, portfolio + contact links.
 *  - "credit":  a single refined line ("Designed & engineered by Lumvik
 *               Solutions · Our work") for public pages, auth and analytics.
 *  - "sidebar": compact signature card for the dashboard sidebar.
 *
 * Every link opens in a new tab and carries UTM tags so Lumvik can see which
 * enquiries came from StreamLounge.
 */

export const LUMVIK_NAME = "Lumvik Solutions";
const SITE = "https://lumvik-solutions.vercel.app";
const utm = (content: string) =>
  `utm_source=streamlounge&utm_medium=referral&utm_campaign=studio_credit&utm_content=${content}`;
export const LUMVIK_URL = `${SITE}/?${utm("wordmark")}`;
export const LUMVIK_WORK_URL = `https://lumvik-portfolio.vercel.app/?${utm("portfolio")}`;
export const LUMVIK_CONTACT_URL = `${SITE}/contact.html?${utm("start_project")}`;

type Variant = "footer" | "credit" | "sidebar";

const ext = { target: "_blank", rel: "noopener" } as const;

function Mark({ size }: { size: number }) {
  return (
    <span className={styles.mark} style={{ width: size, height: size }} aria-hidden="true">
      <img src="/lumvik-logo.svg" alt="" width={size} height={size} />
    </span>
  );
}

export default function PoweredByLumvik({
  variant = "credit",
  className,
}: {
  variant?: Variant;
  className?: string;
}) {
  if (variant === "footer") {
    return (
      <div className={[styles.band, className].filter(Boolean).join(" ")}>
        <a href={LUMVIK_URL} {...ext} className={styles.signature} aria-label={`Designed and engineered by ${LUMVIK_NAME}`}>
          <Mark size={44} />
          <span>
            <span className={styles.eyebrow}>Designed &amp; engineered by</span>
            <span className={`${styles.wordmark} ${styles.serif}`}>{LUMVIK_NAME}</span>
          </span>
        </a>

        <p className={styles.tagline}>
          An independent studio designing and engineering digital products, software and{" "}
          <em>experiences</em> for ambitious businesses.
        </p>

        <div className={styles.actions}>
          <a href={LUMVIK_WORK_URL} {...ext} className={styles.primary}>
            View our portfolio <span className={styles.arrow} aria-hidden="true">↗</span>
          </a>
          <a href={LUMVIK_CONTACT_URL} {...ext} className={styles.ghost}>
            Start a project <span className={styles.arrow} aria-hidden="true">↗</span>
          </a>
        </div>
      </div>
    );
  }

  if (variant === "sidebar") {
    return (
      <a href={LUMVIK_WORK_URL} {...ext} className={[styles.sidebar, className].filter(Boolean).join(" ")} aria-label={`Crafted by ${LUMVIK_NAME} — view portfolio`}>
        <Mark size={30} />
        <span>
          <span className={styles.eyebrow}>Crafted by</span>
          <span className={`${styles.wordmark} ${styles.serif}`}>{LUMVIK_NAME}</span>
        </span>
        <span className={styles.sidebarArrow} aria-hidden="true">↗</span>
      </a>
    );
  }

  return (
    <span className={[styles.credit, className].filter(Boolean).join(" ")}>
      <span>Designed &amp; engineered by</span>
      <a href={LUMVIK_URL} {...ext} className={styles.creditLink}>
        <Mark size={20} />
        <span className={styles.serif}>{LUMVIK_NAME}</span>
      </a>
      <span className={styles.dot} aria-hidden="true">·</span>
      <a href={LUMVIK_WORK_URL} {...ext} className={styles.workLink}>
        Our work
      </a>
    </span>
  );
}
