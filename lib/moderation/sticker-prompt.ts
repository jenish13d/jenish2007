/**
 * First-line filter for viewer sticker prompts.
 *
 * Stickers go straight onto a live stream, and the free image models apply
 * lighter content filtering than a paid API would. This blocks the obvious
 * cases before any provider is called; Pollinations also runs with safe=true.
 * It is a coarse word list, not a classifier: it errs on refusing.
 */

const BLOCKED = [
  // sexual content
  "nude", "nudes", "naked", "nsfw", "porn", "porno", "pornographic", "sex", "sexy", "sexual",
  "boobs", "boob", "breasts", "tits", "nipple", "nipples", "genital", "genitals", "penis", "vagina",
  "erotic", "lingerie", "topless", "bikini", "hentai", "fetish", "onlyfans", "stripper",
  // gore and violence
  "gore", "gory", "blood", "bloody", "decapitated", "beheaded", "dismembered", "corpse", "mutilated",
  "suicide", "self harm", "self-harm", "kill yourself", "kys", "murder", "massacre",
  // hate
  "nazi", "swastika", "kkk", "hitler", "isis", "terrorist",
  // drugs
  "cocaine", "heroin", "meth",
];

function normalise(text: string): string {
  return text
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .replace(/[0@]/g, "o")
    .replace(/[1!|]/g, "i")
    .replace(/3/g, "e")
    .replace(/4/g, "a")
    .replace(/[5$]/g, "s")
    .replace(/[^a-z\s-]/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

/** Returns a reason when the prompt should be refused, otherwise null. */
export function stickerPromptProblem(prompt: string): string | null {
  const text = ` ${normalise(prompt)} `;
  for (const term of BLOCKED) {
    if (text.includes(` ${term} `) || text.includes(` ${term}s `)) {
      return "That idea can't be made into a sticker. Try something else.";
    }
  }
  return null;
}
