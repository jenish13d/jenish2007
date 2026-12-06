import type { Metadata } from "next";

import LegalPage, { SUPPORT_EMAIL, Section } from "@/app/component/legal/LegalPage";

export const metadata: Metadata = { title: "Shipping and Delivery Policy · StreamLounge" };

export default function ShippingPage() {
  return (
    <LegalPage
      title="Shipping and Delivery Policy"
      intro={<p>StreamLounge sells digital interactions only. Nothing is shipped.</p>}
    >
      <Section title="Delivery">
        <p>
          Each paid interaction is delivered online, instantly, to the creator&rsquo;s StreamLounge dashboard and stream
          overlay once Razorpay confirms the payment. You receive a payment confirmation on screen, and a receipt from
          Razorpay to the email or phone you gave at checkout.
        </p>
        <p>
          If an interaction does not arrive, email{" "}
          <a className="text-[#5EEAD4] underline" href={`mailto:${SUPPORT_EMAIL}`}>{SUPPORT_EMAIL}</a> and see our{" "}
          <a className="text-[#5EEAD4] underline" href="/refunds">refund policy</a>.
        </p>
      </Section>
    </LegalPage>
  );
}
