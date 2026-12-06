import type { Metadata } from "next";

import LegalPage, { OPERATOR, SUPPORT_EMAIL, Section } from "@/app/component/legal/LegalPage";

export const metadata: Metadata = { title: "Privacy Policy · StreamLounge" };

export default function PrivacyPage() {
  return (
    <LegalPage
      title="Privacy Policy"
      intro={
        <p>
          This policy explains what StreamLounge, operated by {OPERATOR}, collects and how it is used.
        </p>
      }
    >
      <Section title="What we collect">
        <p>
          <strong className="text-white">Creators:</strong> name, email, password (stored only as a secure hash), username,
          profile photo, banner, bio, social links, interaction settings and payout details needed to pay you.
        </p>
        <p>
          <strong className="text-white">Viewers:</strong> the name you enter, the message, voice note, sticker prompt or
          other interaction you send, the amount, and payment references from Razorpay. We do not receive or store card,
          UPI or bank login details.
        </p>
        <p>Basic technical data such as IP address and browser type is used for security and to prevent abuse.</p>
      </Section>

      <Section title="How it is used">
        <p>
          To run the service: show interactions to the creator and on their stream, process payments and payouts, send
          account emails (verification, password reset, receipts), keep the service secure and meet legal and tax
          obligations. We do not sell personal data or use it for advertising.
        </p>
      </Section>

      <Section title="Who we share it with">
        <p>
          The creator you pay sees your name, interaction and amount, and it may be shown on their public live stream.
          Service providers process data for us: Razorpay (payments), Vercel (hosting), Neon (database), our email
          provider, and an AI image service that receives sticker prompts only. Data may be disclosed where the law
          requires.
        </p>
      </Section>

      <Section title="Cookies">
        <p>We use essential cookies to keep you signed in. We do not use advertising cookies.</p>
      </Section>

      <Section title="Keeping and deleting data">
        <p>
          Account data is kept while the account is open. Payment records are kept as long as tax and accounting law
          requires. You can ask us to access, correct or delete your data by emailing{" "}
          <a className="text-[#5EEAD4] underline" href={`mailto:${SUPPORT_EMAIL}`}>{SUPPORT_EMAIL}</a>.
        </p>
      </Section>
    </LegalPage>
  );
}
