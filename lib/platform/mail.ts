import nodemailer, { type Transporter } from "nodemailer";

import { MissingConfigError } from "../env.ts";

/**
 * Transactional email (verification, password reset).
 *
 * Sent over SMTP. Today: Gmail with an app password
 * (SMTP_USER = streamlounge.lumvik@gmail.com). When the product has its own
 * domain, switch to Resend's SMTP by setting SMTP_HOST=smtp.resend.com,
 * SMTP_USER=resend, SMTP_PASS=<api key>, MAIL_FROM="StreamLounge <hello@domain>"
 * — no code change.
 */

let transporter: Transporter | null = null;

function required(name: string): string {
  const value = process.env[name]?.trim();
  if (!value) throw new MissingConfigError(name);
  return value;
}

function getTransporter(): Transporter {
  if (!transporter) {
    const host = process.env.SMTP_HOST?.trim() || "smtp.gmail.com";
    const port = Number(process.env.SMTP_PORT?.trim() || 465);
    transporter = nodemailer.createTransport({
      host,
      port,
      secure: port === 465,
      auth: { user: required("SMTP_USER"), pass: required("SMTP_PASS").replace(/\s+/g, "") },
    });
  }
  return transporter;
}

function fromAddress(): string {
  return process.env.MAIL_FROM?.trim() || `StreamLounge <${required("SMTP_USER")}>`;
}

function escapeHtml(value: string): string {
  return value.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);
}

// Deliberately plain: light background, one link, no images or symbols.
// Heavily styled dark HTML scores worse with spam filters than a simple note.
function layout(heading: string, body: string, actionLabel: string, actionUrl: string): string {
  const url = escapeHtml(actionUrl);
  return `<!doctype html><html><body style="margin:0;padding:24px 12px;background:#f6f7f9;font-family:Arial,Helvetica,sans-serif;color:#1f2937">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:520px;background:#ffffff;border:1px solid #e5e7eb;border-radius:12px;padding:28px">
<tr><td style="font-size:18px;font-weight:bold;color:#111827;padding-bottom:12px">StreamLounge</td></tr>
<tr><td style="font-size:16px;font-weight:bold;color:#111827;padding-bottom:8px">${escapeHtml(heading)}</td></tr>
<tr><td style="font-size:14px;line-height:1.6;color:#374151">${body}</td></tr>
<tr><td style="padding:22px 0"><a href="${url}" style="display:inline-block;background:#0f766e;color:#ffffff;text-decoration:none;font-weight:bold;padding:11px 20px;border-radius:8px">${escapeHtml(actionLabel)}</a></td></tr>
<tr><td style="font-size:12px;line-height:1.6;color:#6b7280">Or copy this link into your browser:<br><span style="word-break:break-all">${url}</span></td></tr>
<tr><td style="font-size:12px;color:#6b7280;padding-top:18px">You received this because this address was used on StreamLounge. If that wasn't you, ignore this email.</td></tr>
</table></td></tr></table></body></html>`;
}

async function send(to: string, subject: string, html: string, text: string): Promise<void> {
  await getTransporter().sendMail({
    from: fromAddress(),
    to,
    subject,
    html,
    text,
    headers: {
      // Marks the mail as an automatic, one-to-one transactional message.
      "Auto-Submitted": "auto-generated",
      "X-Auto-Response-Suppress": "All",
    },
  });
}

export async function sendVerificationEmail(to: string, name: string, url: string): Promise<void> {
  await send(
    to,
    "Confirm your StreamLounge email",
    layout(
      "Confirm your email",
      `Hi ${escapeHtml(name || "there")}, confirm this address to finish setting up your StreamLounge creator account. The link expires in 1 hour.`,
      "Confirm email",
      url,
    ),
    `Confirm your StreamLounge email: ${url}\n\nThe link expires in 1 hour. If you didn't sign up, ignore this email.`,
  );
}

export async function sendPasswordResetEmail(to: string, name: string, url: string): Promise<void> {
  await send(
    to,
    "Reset your StreamLounge password",
    layout(
      "Reset your password",
      `Hi ${escapeHtml(name || "there")}, use the button below to choose a new password. The link expires in 1 hour and works once.`,
      "Choose a new password",
      url,
    ),
    `Reset your StreamLounge password: ${url}\n\nThe link expires in 1 hour. If you didn't ask for this, ignore this email.`,
  );
}
