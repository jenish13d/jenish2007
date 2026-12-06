import type { Metadata } from "next";

import LegalPage, { OPERATOR, SUPPORT_EMAIL, Section } from "@/app/component/legal/LegalPage";

export const metadata: Metadata = { title: "Contact Us · StreamLounge" };

export default function ContactPage() {
  return (
    <LegalPage title="Contact Us" intro={<p>We&rsquo;re happy to help with payments, refunds, accounts or anything else.</p>}>
      <Section title="Email">
        <p>
          <a className="text-lg font-semibold text-[#5EEAD4] underline" href={`mailto:${SUPPORT_EMAIL}`}>{SUPPORT_EMAIL}</a>
        </p>
        <p>We reply within 2 working days (Monday to Saturday).</p>
      </Section>

      <Section title="Business">
        <p>StreamLounge is operated by {OPERATOR}, India.</p>
        <p>
          For a payment, include the creator&rsquo;s username, amount, date and the Razorpay payment ID from your receipt.
        </p>
      </Section>
    </LegalPage>
  );
}
