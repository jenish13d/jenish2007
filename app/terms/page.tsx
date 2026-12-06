import type { Metadata } from "next";

import LegalPage, { OPERATOR, SUPPORT_EMAIL, Section } from "@/app/component/legal/LegalPage";

export const metadata: Metadata = { title: "Terms and Conditions · StreamLounge" };

export default function TermsPage() {
  return (
    <LegalPage
      title="Terms and Conditions"
      intro={
        <p>
          StreamLounge (streamlounge.in) is operated by {OPERATOR} (&ldquo;we&rdquo;, &ldquo;us&rdquo;). By creating an
          account or making a payment on StreamLounge you agree to these terms.
        </p>
      }
    >
      <Section title="What StreamLounge is">
        <p>
          StreamLounge lets live streamers (&ldquo;creators&rdquo;) publish a page where their viewers can pay to interact
          with a live stream: a text message, a voice note, a soundboard sound, an AI-generated sticker, a wheel spin or a
          task. Paid interactions appear on the creator&rsquo;s stream through an overlay.
        </p>
      </Section>

      <Section title="Accounts">
        <p>
          Creators must give accurate details, keep their password safe and be at least 18 years old, or have a parent or
          guardian&rsquo;s permission. You are responsible for activity on your account. Viewers can pay without an account.
        </p>
      </Section>

      <Section title="Payments and fees">
        <p>
          Payments are processed by Razorpay in Indian Rupees by UPI, card, net banking or wallet. We never see or store
          your card or UPI details. Prices are set by each creator and shown before you pay. StreamLounge keeps a platform
          fee of 10% of each payment; the rest is paid out to the creator. Payments are support for the creator and do not
          buy any goods, ownership or guaranteed outcome.
        </p>
      </Section>

      <Section title="Acceptable use">
        <p>
          Do not send anything illegal, hateful, sexual, threatening, harassing, misleading or that infringes someone
          else&rsquo;s rights, and do not impersonate anyone. AI sticker prompts are filtered and may be refused. We may
          block messages, remove content, and suspend or close accounts that break these rules. Creators can hide or skip
          any interaction on their stream.
        </p>
      </Section>

      <Section title="Creators">
        <p>
          Creators are responsible for their page, their stream and complying with the rules of the platforms they stream
          on and with applicable tax law. Payouts are made to the bank account the creator verifies, after the platform fee
          and any refunds or chargebacks.
        </p>
      </Section>

      <Section title="Refunds">
        <p>
          See our <a className="text-[#5EEAD4] underline" href="/refunds">Cancellation and Refund Policy</a>.
        </p>
      </Section>

      <Section title="Liability">
        <p>
          StreamLounge is provided as is. We are not responsible for a creator&rsquo;s stream, what they say or do, or
          whether they read out or react to an interaction. To the extent the law allows, our liability for any claim is
          limited to the amount you paid for the interaction concerned.
        </p>
      </Section>

      <Section title="Changes and governing law">
        <p>
          We may update these terms; the date above shows the latest version. These terms are governed by the laws of
          India, and the courts of Gujarat, India have jurisdiction.
        </p>
        <p>
          Questions: <a className="text-[#5EEAD4] underline" href={`mailto:${SUPPORT_EMAIL}`}>{SUPPORT_EMAIL}</a>
        </p>
      </Section>
    </LegalPage>
  );
}
