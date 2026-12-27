// @ts-nocheck -- loaded by pi/jiti; this project intentionally has no Node TS workspace.
// Shepherd's ask-the-user tool: one model-facing tool, `ask_user`, that opens pi's native
// question dialog (`ctx.ui.input`), which Shepherd draws as the thread's question dock and lists
// under Needs you on the Mac, iPhone and iPad. With options the dialog offers them as buttons
// and still takes the person's own words (the same shape project_question uses). The tool waits
// for the answer; a cancel is reported, never invented. Inert unless `SHEPHERD_EXT_ASK=1`.
// Options can carry pictures (AskPics): a design's board, cropped, or an image file, drawn by Shepherd
// beside each option. Shepherd reads them from a "Pictures:" trailer after the options; with pictures an
// option is "Name: description" and the agent hears the name back.
import * as fs from "node:fs";
import * as os from "node:os";
import * as nodePath from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";

// The dock draws the question as a headline and folds `details` under it. A short question cap is
// what keeps agents from pasting their reasoning into the headline; the two fit Shepherd's 2000-byte title.
const MAX_QUESTION_BYTES = 300;
const MAX_DETAILS_BYTES = 1600;
const MAX_OPTION_BYTES = 256;
const MAX_OPTIONS = 6;
const MAX_SHORT = 120;
const MAX_PICTURE_TEXT = 512;

export default function shepherdAsk(pi: ExtensionAPI) {
  if (process.env.SHEPHERD_EXT_ASK !== "1") return;

  pi.registerTool({
    name: "ask_user",
    label: "Ask the user",
    description:
      "Ask the person using this thread a question and wait for their answer. Use it whenever your next step " +
      "depends on a decision that is theirs, even at the end of your work, rather than ending your reply with the " +
      "question; do not guess. Give options when the question has a few possible answers (they can still answer " +
      "in their own words), with their tradeoffs in details; omit them for free text. One question per call.",
    promptSnippet: "Ask the person a question and wait for the answer",
    parameters: Type.Object({
      question: Type.String({ minLength: 1, maxLength: MAX_QUESTION_BYTES, description: "One short sentence: the decision you need." }),
      details: Type.Optional(Type.String({ maxLength: MAX_DETAILS_BYTES, description: "Background needed to decide, including each option's tradeoff, a few sentences, shown folded under the question." })),
      options: Type.Optional(Type.Array(Type.String({ minLength: 1, maxLength: MAX_OPTION_BYTES }), {
        minItems: 1, maxItems: MAX_OPTIONS, description: "A few possible answers, when it has them.",
      })),
      pictures: Type.Optional(Type.Array(Type.String(), {
        description: "Per option (\"\" if none): \"<design>/<board>.dc.html@x,y,w,h\" (crop optional, CSS px) or image path; options then \"Name: description\"",
      })),
      recommended: Type.Optional(Type.String({ description: "The option you recommend." })),
      short: Type.Optional(Type.String({ maxLength: MAX_SHORT, description: "What you need in 1-3 words, shown beside the thread while you wait." })),
    }, { additionalProperties: false }),
    async execute(_id, params, signal, _update, ctx) {
      const question = typeof params?.question === "string" ? params.question.trim() : "";
      const details = typeof params?.details === "string" ? params.details.trim() : "";
      const options = Array.isArray(params?.options) ? [...new Set(params.options.filter((o) => typeof o === "string" && o.trim()).map((o) => o.trim()))] : [];
      if (!question || Buffer.byteLength(question) > MAX_QUESTION_BYTES || Buffer.byteLength(details) > MAX_DETAILS_BYTES
          || options.length > MAX_OPTIONS || options.some((o) => Buffer.byteLength(o) > MAX_OPTION_BYTES)) {
        return { content: [{ type: "text", text: "ask_user needs a one-sentence question of at most 300 bytes (put background in details, at most 1600) and at most 6 options of 256 bytes each." }], details: {}, isError: true };
      }
      if (!ctx.hasUI) {
        return { content: [{ type: "text", text: "No one can answer here (no question UI); decide what you can and say what you assumed." }], details: {}, isError: true };
      }
      // Shepherd normalizes this shape into buttons plus an input (RPCThreadState.handleUIRequest);
      // the dock takes the first paragraph as the question and the rest as its details.
      const choices = options.filter((o) => o !== "Say anything");
      const specs = pictureSpecs(params?.pictures, choices.length, ctx?.cwd);
      const shown = offered(choices, specs, params?.recommended);
      // Shepherd shows an image path only from the places it allows; say so where one isn't (it may be in
      // Shepherd's captures or a design's exports, which only Shepherd knows).
      const note = specs?.some((spec) => spec?.path && !nearby(spec.path, ctx?.cwd))
        ? " (A picture from an image path shows only from this thread's folder, Shepherd's captures, a design's exports or the temp folder.)"
        : "";
      const text = details ? `${question.replace(/\s*\n\s*/g, " ")}\n\n${details}` : question;
      let title = choices.length ? `${text}\n\nOptions:\n${JSON.stringify(shown.options)}` : text;
      if (choices.length && shown.pictures) title += `\n\nPictures:\n${JSON.stringify(shown.pictures)}`;
      const raw = await ctx.ui.input(title, choices.length ? "Say anything" : undefined, { signal });
      const cancelled = signal?.aborted || raw === undefined;
      if (cancelled) {
        return { content: [{ type: "text", text: "The person did not answer (the question was dismissed). Do not treat this as an answer." + note }], details: { cancelled: true } };
      }
      // A picked option comes back as it was shown; the agent hears the option's name.
      const index = shown.options.indexOf(raw);
      const answer = index >= 0 ? shown.names[index] : raw;
      return { content: [{ type: "text", text: `The person answered: ${answer}${note}` }], details: { answer } };
    },
  });
}

// Each option's picture as Shepherd reads it: a board ({design, board, crop?}) from "<design>/<board>.dc.html@x,y,w,h",
// or an absolute image path, else null. Nil when no option has one.
function pictureSpecs(raw, count, cwd) {
  if (!Array.isArray(raw)) return undefined;
  const specs = Array.from({ length: count }, (_, i) => {
    let text = typeof raw[i] === "string" && raw[i].length <= MAX_PICTURE_TEXT ? raw[i].trim() : "";
    if (!text) return null;
    let crop;
    const at = text.lastIndexOf("@");
    if (at >= 0 && (text.slice(at).includes(",") || !/\.[A-Za-z][A-Za-z0-9]*$/.test(text.slice(at)))) {
      if (text.slice(0, at).includes(",")) return null;
      const suffix = text.slice(at);
      if (!/^@[0-9]{1,6}(?:\.[0-9]+)?(?:,[0-9]{1,6}(?:\.[0-9]+)?){3}$/.test(suffix)) return null;
      const box = suffix.slice(1).split(",").map(Number);
      if (!box.every(n => Number.isFinite(n) && n < 1_000_000) || box[2] <= 0 || box[3] <= 0) return null;
      text = text.slice(0, at);
      crop = box;
    }
    const slash = text.indexOf("/");
    if (slash > 0 && !text.startsWith(".") && /\.dc\.html$/.test(text)) {
      const board = { design: text.slice(0, slash), board: text.slice(slash + 1) };
      return crop ? { ...board, crop } : board;
    }
    const file = { path: nodePath.resolve(typeof cwd === "string" ? cwd : process.cwd(), text) };
    return crop ? { ...file, crop } : file;
  });
  return specs.some((s) => s) ? specs : undefined;
}

const RECOMMENDED = /\s*\(recommended\)\s*$/i;

// Whether `file` is (after symlinks) inside the thread's folder or the temporary folder.
function nearby(file, cwd) {
  const real = (p) => { try { return fs.realpathSync(p); } catch { return undefined; } };
  const target = real(file);
  if (!target) return false;
  return [cwd, os.tmpdir(), "/tmp"].map((root) => typeof root === "string" ? real(root) : undefined)
    .some((root) => root && target.startsWith(root.endsWith("/") ? root : root + "/"));
}

// The options as the dock shows them: with pictures, "Name: description" becomes the name over its
// description; the recommended one ends its first line with "(Recommended)", which the dock draws as a tag.
// `names` is what the agent hears for each.
function offered(choices, pictures, recommended) {
  const pick = typeof recommended === "string" ? recommended.trim() : "";
  const names = [];
  const options = choices.map((choice) => {
    let [name, ...rest] = choice.split("\n");
    let description = rest.join("\n").trim();
    const colon = name.indexOf(": ");
    if (pictures && !description && colon > 0) {
      description = name.slice(colon + 2).trim();
      name = name.slice(0, colon).trim();
    }
    // The agent hears the option's name without a "(Recommended)" it wrote itself.
    names.push(pictures ? name.replace(RECOMMENDED, "") : choice.replace(/^[^\n]*/, (line) => line.replace(RECOMMENDED, "")));
    const marked = pick && (pick === choice || pick === name || pick === name.replace(RECOMMENDED, "")) && !/\(recommended\)\s*$/i.test(name) ? `${name} (Recommended)` : name;
    const option = description ? `${marked}\n${description}` : marked;
    // Shepherd takes options of at most MAX_OPTION_BYTES: one the tag would push past keeps its own words.
    return Buffer.byteLength(option) <= MAX_OPTION_BYTES ? option : choice;
  });
  return { options, names, pictures };
}
