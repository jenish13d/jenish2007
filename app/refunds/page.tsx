import type { Metadata } from "next";

import LegalPage, { SUPPORT_EMAIL, Section } from "@/app/component/legal/LegalPage";

export const metadata: Metadata = { title: "Cancellation and Refund Policy · StreamLounge" };

export default function RefundsPage() {
  return (
    <LegalPage
      title="Cancellation and Refund Policy"
      intro={
        <p>
          Interactions are delivered to the creator&rsquo;s live stream the moment payment succeeds, so they cannot be
          cancelled after payment.
        </p>
      }
    >
      <Section title="When we refund">
        <p>We refund the full amount when:</p>
        <ul className="list-disc space-y-1 pl-5">
          <li>you were charged but the interaction was not delivered (for example, an AI sticker failed to generate);</li>
          <li>you were charged more than once for the same interaction;</li>
          <li>the payment was made without your permission (please also contact your bank).</li>
        </ul>
        <p>Payments for interactions that were delivered are not refundable because a creator did not read or react to them.</p>
      </Section>

      <Section title="How to ask">
        <p>
          Email <a className="text-[#5EEAD4] underline" href={`mailto:${SUPPORT_EMAIL}`}>{SUPPORT_EMAIL}</a> within 7 days
          of the payment with the creator&rsquo;s username, the amount, the date and the Razorpay payment ID from your
          receipt. We reply within 2 working days.
        </p>
      </Section>

      <Section title="Timeline">
        <p>
          Approved refunds are sent to the original payment method within 5–7 working days. Your bank or UPI app may take
          a little longer to show it.
        </p>
      </Section>
    </LegalPage>
  );
}
