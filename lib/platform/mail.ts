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

function layout(heading: string, body: string, actionLabel: string, actionUrl: string): string {
  const url = escapeHtml(actionUrl);
  return `<!doctype html><html><body style="margin:0;background:#070B1F;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;color:#E5E7EB">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="padding:32px 16px"><tr><td align="center">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:520px;background:#0B1130;border:1px solid rgba(255,255,255,.08);border-radius:16px;padding:32px">
<tr><td style="font-size:20px;font-weight:600;color:#fff;padding-bottom:4px">ϟ Stream<span style="color:#A78BFA">Lounge</span></td></tr>
<tr><td style="font-size:18px;font-weight:600;color:#fff;padding:20px 0 8px">${escapeHtml(heading)}</td></tr>
<tr><td style="font-size:14px;line-height:1.6;color:#CBD5E1">${body}</td></tr>
<tr><td style="padding:24px 0"><a href="${url}" style="display:inline-block;background:#5EEAD4;color:#04201C;text-decoration:none;font-weight:600;padding:12px 22px;border-radius:999px">${escapeHtml(actionLabel)}</a></td></tr>
<tr><td style="font-size:12px;line-height:1.6;color:#64748B">If the button doesn't work, paste this link into your browser:<br><span style="word-break:break-all">${url}</span></td></tr>
<tr><td style="font-size:12px;color:#64748B;padding-top:20px;border-top:1px solid rgba(255,255,255,.08)">If you didn't ask for this, you can ignore this email.</td></tr>
</table>
<p style="font-size:11px;color:#475569;margin-top:16px">Designed &amp; engineered by Lumvik Solutions</p>
</td></tr></table></body></html>`;
}

async function send(to: string, subject: string, html: string, text: string): Promise<void> {
  await getTransporter().sendMail({ from: fromAddress(), to, subject, html, text });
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
