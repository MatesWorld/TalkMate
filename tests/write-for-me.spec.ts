import { test, expect, type Page } from "@playwright/test";
import { mockNative, type Card, type Native } from "./writeForMe";

// Write for me, as its two windows draw it: the capsule and the cards in
// the overlay (src/overlay/RecordingOverlay.tsx, WriteForMeCard.tsx) and the
// editor to type a request in (src/overlay/write.tsx). The backend is a
// stand-in that holds one card or one editor, as write.rs does, and records
// what the page asks of it (tests/writeForMe.ts).

const calls = (page: Page, command: string) =>
  page.evaluate(
    (command) =>
      ((window as any).native as Native).calls.filter(
        (call) => call.command === command,
      ),
    command,
  );

const show = (page: Page, card: Card) =>
  page.evaluate((card) => ((window as any).native as Native).show(card), card);

const emit = (page: Page, event: string, payload: unknown) =>
  page.evaluate(
    ([event, payload]) =>
      ((window as any).native as Native).emit(event as string, payload),
    [event, payload] as const,
  );

const copies = async (page: Page) =>
  (await calls(page, "plugin:clipboard-manager|write_text")).map(
    (call) => call.args.text,
  );

const result = (extra: Record<string, unknown> = {}): Card => ({
  kind: "result",
  request: "reply that Friday works",
  text: "Friday works for me. See you then!",
  action: "copy",
  answer: false,
  ...extra,
});

/** `addsTo` is the request typed in the editor, with `|` where its caret
    is, or one either side of its selection. */
const listening = (
  selection = false,
  speaking = false,
  addsTo: string | null = null,
): Card => {
  const [before, middle, last] = addsTo?.split("|") ?? [];
  return {
    kind: "listening",
    selection,
    speaking,
    adds_to:
      addsTo === null
        ? null
        : {
            before,
            selected: last === undefined ? "" : middle,
            after: last ?? middle ?? "",
          },
  };
};

async function openCapsule(
  page: Page,
  card: Card,
  options: { indicator?: "orb" | "capsule"; live?: boolean } = {},
) {
  await mockNative(page, { window: "recording_overlay", card, ...options });
  await page.setViewportSize({ width: 400, height: 200 });
  await page.goto("/src/overlay/index.html");
  await expect(page.locator(".cap")).toBeVisible();
}

async function openCard(page: Page, card: Card, options = {}) {
  await mockNative(page, { window: "recording_overlay", card, ...options });
  await page.setViewportSize({ width: 520, height: 420 });
  await page.goto("/src/overlay/index.html");
  const shown = page.locator(".wr-card");
  await expect(shown).toBeVisible();
  // Its entrance scales it; measure and click it once it has settled.
  await shown.evaluate((node) =>
    Promise.all(node.getAnimations().map((animation) => animation.finished)),
  );
  return shown;
}

// --- Listening and working ----------------------------------------------------

test("a request listens in the Dictation Capsule, with its controls", async ({
  page,
}) => {
  await openCapsule(page, listening());
  const capsule = page.locator(".cap");
  // The Voice Ring, as the Dictation Indicator setting says, with cancel
  // and ✓ either side. No title, scope or keys.
  await expect(capsule).toHaveClass(/\borb\b/);
  await expect(capsule.locator("[data-dictation-orb]")).toBeVisible();
  await expect(capsule.locator(".cap-btn.cancel")).toBeVisible();
  await expect(capsule.locator(".cap-btn.accept")).toBeVisible();
  await expect(page.locator(".wr-card, .fallback-card, kbd")).toHaveCount(0);
  await expect(page.getByText("Write for me")).toHaveCount(0);
  // The request's card shows beneath it every time, also with live
  // transcription off.
  await expect(page.locator(".live-card")).toHaveText("Say what to write");

  // ✓ finishes the request; cancel drops it.
  await capsule.locator(".cap-btn.accept").click();
  expect(await calls(page, "finish_operation")).toHaveLength(1);
  await capsule.locator(".cap-btn.cancel").click();
  expect(await calls(page, "cancel_operation")).toHaveLength(1);
});

test("the waveform pill listens when it is the Dictation Indicator", async ({
  page,
}) => {
  await openCapsule(page, listening(), { indicator: "capsule" });
  const capsule = page.locator(".cap");
  await expect(capsule).toHaveClass(/\bcapsule\b/);
  await expect(capsule.locator("[data-audio-waveform]")).toBeVisible();
  await expect(capsule.locator("[data-dictation-orb]")).toHaveCount(0);
  await expect(capsule.locator(".cap-btn")).toHaveCount(2);
});

test("with live transcription, the card says what to say, then that it listens, then what was heard", async ({
  page,
}) => {
  await openCapsule(page, listening(), { live: true });
  const card = page.locator(".live-card");
  await expect(card).toHaveText("Say what to write");
  await expect(card.locator(".live-placeholder")).toBeVisible();
  // The live transcript card's own shape and its text's place.
  const box = await card.boundingBox();
  expect(Math.round(box?.width ?? 0)).toBe(320);
  expect(Math.round(box?.height ?? 0)).toBe(56);
  await expect(card).toHaveCSS("text-align", "start");
  await expect(card).toHaveCSS("font-size", "13px");
  await expect(card).toHaveCSS("border-radius", "12px");

  // Text to change or ask about, read while the microphone opens: the card
  // says the same.
  await show(page, listening(true));
  await expect(card).toHaveText("Say what to write");
  await expect(card.locator(".live-text")).toHaveCSS("text-align", "center");
  const prompt = await card.locator(".live-placeholder").boundingBox();
  expect((await card.boundingBox())?.height).toBe(box?.height);

  // Speech is heard: it says it listens, in the same place, centred.
  await show(page, listening(true, true));
  await expect(card).toHaveText("Listening…");
  await expect(card.locator(".live-text")).toHaveCSS("text-align", "center");
  const line = await card.locator(".live-placeholder").boundingBox();
  expect(line).toEqual(prompt);
  const middle = (b: { y: number; height: number } | null) =>
    (b?.y ?? 0) + (b?.height ?? 0) / 2;
  expect(Math.abs(middle(line) - middle(box))).toBeLessThan(1);
  expect((await card.boundingBox())?.height).toBe(box?.height);

  // Then the words, where live transcription puts them.
  await emit(page, "live-transcript", {
    settled: "make it",
    tentative: " shorter",
  });
  await expect(card).toHaveText("make it shorter");
  await expect(card.locator(".live-tentative")).toHaveText(" shorter");
  await expect(card.locator(".live-text")).toHaveCSS("text-align", "start");
});

test("words from before the request speaks never show", async ({ page }) => {
  await openCapsule(page, listening(), { live: true });
  const card = page.locator(".live-card");
  // A late update from an earlier recording.
  await emit(page, "live-transcript", { settled: "old words", tentative: "" });
  await expect(card).toHaveText("Say what to write");
  await show(page, listening(false, true));
  await expect(card).toHaveText("Listening…");
  await emit(page, "live-transcript", { settled: "reply", tentative: "" });
  await expect(card).toHaveText("reply");
  // A new request starts over.
  await show(page, { kind: "working", request: null, selection: false });
  await show(page, listening());
  await expect(card).toHaveText("Say what to write");
});

test("a dictation that becomes a request keeps the words already said", async ({
  page,
}) => {
  await mockNative(page, { window: "recording_overlay", live: true });
  await page.setViewportSize({ width: 400, height: 200 });
  await page.goto("/src/overlay/index.html");
  // Push to talk records, and shows its words.
  await expect
    .poll(async () => {
      await emit(page, "show-overlay", "recording");
      return page.locator(".cap").isVisible();
    })
    .toBe(true);
  const card = page.locator(".live-card");
  await emit(page, "live-transcript", { settled: "make it", tentative: "" });
  await expect(card).toHaveText("make it");
  // W goes down: the recording goes on as the request's, already speaking.
  await show(page, listening(false, true));
  await expect(card).toHaveText("make it");
  await emit(page, "live-transcript", {
    settled: "make it",
    tentative: " shorter",
  });
  await expect(card).toHaveText("make it shorter");
  await expect(
    page.getByRole("button", { name: "Type it instead" }),
  ).toBeVisible();
});

test("without live transcription, the card says it listens the whole time", async ({
  page,
}) => {
  await openCapsule(page, listening());
  const card = page.locator(".live-card");
  await expect(card).toHaveText("Say what to write");
  await show(page, listening(false, true));
  await emit(page, "live-transcript", { settled: "make it", tentative: "" });
  await expect(card).toHaveText("Listening…");
  await card.click();
  // No words were shown, so none are kept.
  expect(
    (await calls(page, "write_type_instead")).map((call) => call.args),
  ).toEqual([{ heard: "" }]);
});

test("a click on the request's card types it instead, with the words so far", async ({
  page,
}) => {
  await openCapsule(page, listening(false, true), { live: true });
  const card = page.getByRole("button", { name: "Type it instead" });
  await expect(card).toHaveClass(/\blive-card\b/);
  await expect(card).toHaveCSS("cursor", "pointer");
  await emit(page, "live-transcript", {
    settled: "reply that",
    tentative: " Friday works",
  });
  await expect(card).toHaveText("reply that Friday works");
  await card.click();
  // One press acts once, though the card hears pointerdown and click.
  expect(
    (await calls(page, "write_type_instead")).map((call) => call.args),
  ).toEqual([{ heard: "reply that Friday works" }]);
  // Nothing is finished or sent.
  expect(await calls(page, "finish_operation")).toHaveLength(0);
  expect(await calls(page, "write_submit")).toHaveLength(0);

  // Once the request is heard, the card is no longer a button.
  await show(page, { kind: "working", request: null, selection: false });
  await expect(
    page.getByRole("button", { name: "Type it instead" }),
  ).toHaveCount(0);
});

const working = (request: string | null = null): Card => ({
  kind: "working",
  request,
  selection: false,
});

// The indicator works as a dictation's does while it is processed: the
// waveform's bars roll a wave, and the ring runs a light round one side.
const processing = (page: Page, indicator: "orb" | "capsule") =>
  indicator === "capsule"
    ? page
        .locator(".cap [data-audio-waveform] > i")
        .evaluateAll((bars) =>
          Math.max(...bars.map((bar) => bar.getBoundingClientRect().height)),
        )
        .then((tallest) => tallest > 4)
    : page
        .locator(".cap [data-dictation-orb]")
        .evaluate((canvas: HTMLCanvasElement) => {
          const { width, height } = canvas;
          const { data } = canvas
            .getContext("2d")!
            .getImageData(0, 0, width, height);
          const halves = [0, 0, 0, 0];
          for (let y = 0; y < height; y++)
            for (let x = 0; x < width; x++) {
              const alpha = data[(y * width + x) * 4 + 3];
              halves[x < width / 2 ? 0 : 1] += alpha;
              halves[y < height / 2 ? 2 : 3] += alpha;
            }
          const [left, right, top, bottom] = halves.map((sum) => sum + 1);
          return (
            Math.max(left / right, right / left, top / bottom, bottom / top) > 2
          );
        });

for (const indicator of ["orb", "capsule"] as const) {
  for (const reducedMotion of ["no-preference", "reduce"] as const) {
    test(`a spoken request is transcribed as a dictation is, then written, with the ${indicator} and ${reducedMotion} motion`, async ({
      page,
    }) => {
      await page.emulateMedia({ reducedMotion });
      await openCapsule(page, listening(false, true), { indicator });
      const capsule = page.locator(".cap");
      const card = page.locator(".live-card");
      await show(page, working());
      // Transcribed: the dictation's processing animation, not the pulse.
      await expect.poll(() => processing(page, indicator)).toBe(true);
      await expect(capsule).not.toHaveClass(/\bwrite-working\b/);
      // The card still says it listened, centred, and never "Transcribing".
      await expect(card).toHaveText("Listening…");
      await expect(card).toHaveClass(/\bwaiting\b/);
      // Cancel stays; ✓ keeps its place, hidden.
      await expect(capsule.locator(".cap-btn.accept")).toBeHidden();
      await expect(capsule.locator(".cap-btn.cancel")).toBeVisible();

      // Then the model writes from the request: a slow pulse, unless
      // motion is reduced.
      await show(page, working("make it friendlier"));
      await expect(card).toHaveText("make it friendlier");
      await expect(capsule).toHaveClass(/\bwrite-working\b/);
      const pulse = await capsule
        .locator(
          indicator === "orb"
            ? "[data-dictation-orb]"
            : "[data-audio-waveform]",
        )
        .evaluate((node) => getComputedStyle(node).animationName);
      expect(pulse).toBe(reducedMotion === "reduce" ? "none" : "write-working");
      await expect(capsule.locator(".cap-btn.accept")).toBeHidden();
      await capsule.locator(".cap-btn.cancel").click();
      expect(await calls(page, "cancel_operation")).toHaveLength(1);
    });
  }
}

test("the words heard stay while the request is transcribed", async ({
  page,
}) => {
  await openCapsule(page, listening(false, true), { live: true });
  const card = page.locator(".live-card");
  await emit(page, "live-transcript", {
    settled: "make it",
    tentative: " shorter",
  });
  await expect(card).toHaveText("make it shorter");
  await show(page, working());
  // No flash: the words stay, all of them settled now.
  await expect(card).toHaveText("make it shorter");
  await expect(card).not.toHaveClass(/\bwaiting\b/);
  await expect(card.locator(".live-tentative")).toHaveCount(0);
  // The cleaned request replaces them once the model writes.
  await show(page, working("Make it shorter."));
  await expect(card).toHaveText("Make it shorter.");
});

/** Where the card's words sit, against the card's text box: the gaps to
    each side, and whether the last line is in view. */
const placement = (page: Page) =>
  page.locator(".live-card .live-text").evaluate((box) => {
    const range = document.createRange();
    range.selectNodeContents(box.querySelector("p")!);
    const lines = [...range.getClientRects()];
    const outer = box.getBoundingClientRect();
    const top = Math.min(...lines.map((line) => line.top));
    const bottom = Math.max(...lines.map((line) => line.bottom));
    const left = Math.min(...lines.map((line) => line.left));
    const right = Math.max(...lines.map((line) => line.right));
    return {
      above: top - outer.top,
      below: outer.bottom - bottom,
      before: left - outer.left,
      after: outer.right - right,
      lastInView: bottom <= outer.bottom + 0.5,
    };
  });

test("while a request is processed, its words are centred both ways", async ({
  page,
}) => {
  await openCapsule(page, listening(false, true), { live: true });
  // Listening, words read from the start.
  await emit(page, "live-transcript", { settled: "make it", tentative: "" });
  await expect(page.locator(".live-card .live-text")).toHaveCSS(
    "text-align",
    "start",
  );
  const centred = async () => {
    const { above, below, before, after } = await placement(page);
    expect(Math.abs(above - below)).toBeLessThan(1);
    expect(Math.abs(before - after)).toBeLessThan(1);
  };
  // Transcribed: the words heard, centred.
  await show(page, working());
  await expect(page.locator(".live-card")).toHaveText("make it");
  await centred();
  // Written from: the request, on one line, then on two.
  await show(page, working("Make it shorter."));
  await expect(page.locator(".live-card")).toHaveText("Make it shorter.");
  await centred();
  await show(
    page,
    working("Make it shorter and friendlier, and keep the greeting as it is."),
  );
  await expect(page.locator(".live-card")).toContainText("greeting");
  await centred();
  // A long request keeps its last lines in view.
  const long = Array(8).fill("Make it shorter and friendlier.").join(" ");
  await show(page, working(`${long} Sign it Alex.`));
  expect((await placement(page)).lastInView).toBe(true);
  expect((await placement(page)).below).toBeGreaterThan(-0.5);
});

test("a request transcribed without words heard shows no earlier text", async ({
  page,
}) => {
  await openCapsule(page, listening(), { live: true });
  const card = page.locator(".live-card");
  // A late update from an earlier recording.
  await emit(page, "live-transcript", { settled: "old words", tentative: "" });
  await show(page, listening(false, true));
  await show(page, working());
  await expect(card).toHaveText("Listening…");
});

test("dictating while editing shows the typed request, then the words after it", async ({
  page,
}) => {
  await openCapsule(page, listening(false, false, "reply to Sam|"), {
    live: true,
  });
  const card = page.locator(".live-card");
  // The request typed so far, never "Say what to write".
  await expect(card).toHaveText("reply to Sam");
  await show(page, listening(false, true, "reply to Sam|"));
  await emit(page, "live-transcript", {
    settled: "and say",
    tentative: " Friday works",
  });
  await expect(card).toHaveText("reply to Sam and say Friday works");
  await expect(card.locator(".live-tentative")).toHaveText(" Friday works");
  // Still there, centred, while the words are transcribed.
  await show(page, working());
  await expect(card).toHaveText("reply to Sam and say Friday works");
  await expect(card).toHaveClass(/\bcentred\b/);
  // Then the whole request runs.
  await show(page, working("reply to Sam and say Friday works."));
  await expect(card).toHaveText("reply to Sam and say Friday works.");
  // A later request, said rather than typed, starts empty.
  await show(page, result());
  await show(page, listening());
  await expect(card).toHaveText("Say what to write");
});

test("words dictated at the caret show there, between both sides of the request", async ({
  page,
}) => {
  await openCapsule(page, listening(false, false, "reply to |Sam"), {
    live: true,
  });
  const card = page.locator(".live-card");
  await expect(card).toHaveText("reply to Sam");
  await show(page, listening(false, true, "reply to |Sam"));
  await emit(page, "live-transcript", { settled: "my", tentative: " friend" });
  await expect(card).toHaveText("reply to my friend Sam");
  await expect(card.locator(".live-tentative")).toHaveText(" friend");
  // A click types it instead: the words heard, for the backend to place.
  await card.click();
  expect(
    (await calls(page, "write_type_instead")).map((call) => call.args),
  ).toEqual([{ heard: "my friend" }]);
  // The caret moved before the microphone opened: the card follows it.
  await show(page, listening(false, true, "reply| to Sam"));
  await expect(card).toHaveText("reply my friend to Sam");
  // Still in place while the words are transcribed.
  await show(page, working());
  await expect(card).toHaveText("reply my friend to Sam");
});

test("words dictated over a selection take its place once they are heard", async ({
  page,
}) => {
  await openCapsule(page, listening(false, false, "reply to |Sam| warmly"), {
    live: true,
  });
  const card = page.locator(".live-card");
  // Nothing said yet: the request as typed, selection included.
  await expect(card).toHaveText("reply to Sam warmly");
  await show(page, listening(false, true, "reply to |Sam| warmly"));
  await expect(card).toHaveText("reply to Sam warmly");
  await emit(page, "live-transcript", { settled: "", tentative: "Alex" });
  await expect(card).toHaveText("reply to Alex warmly");
  // Unicode on both sides, and punctuation that stays against the words.
  await show(page, listening(false, true, "ciao 👋|, José"));
  await emit(page, "live-transcript", { settled: "amigo", tentative: "" });
  await expect(card).toHaveText("ciao 👋 amigo, José");
});

test("with live transcription off, the line being edited stays in view", async ({
  page,
}) => {
  const after = " later.\n" + "Thank everyone for their patience. ".repeat(8);
  await openCapsule(page, listening(false, true, `Reply to |Sam|${after}`), {
    live: false,
  });
  const text = page.locator(".live-text");
  const firstLineVisible = () =>
    text.evaluate((node) => {
      const range = document.createRange();
      range.selectNodeContents(node.querySelector("p")!);
      const line = range.getClientRects()[0];
      const card = node.getBoundingClientRect();
      return line.top >= card.top && line.bottom <= card.bottom;
    });
  await expect(text).toContainText("Reply to Sam later.");
  expect(await firstLineVisible()).toBe(true);
  await show(page, working());
  await expect(page.locator(".live-card")).toHaveClass(/\bcentred\b/);
  expect(await firstLineVisible()).toBe(true);
});

test("words dictated into a long request stay in view", async ({ page }) => {
  const after =
    " and then thank everyone on the team for their patience".repeat(4);
  await openCapsule(page, listening(false, true, `reply to Sam|${after}`), {
    live: true,
  });
  await emit(page, "live-transcript", { settled: "warmly", tentative: "" });
  const text = page.locator(".live-text");
  await expect(text).toContainText("reply to Sam warmly and then");
  // The first lines show, where the words went, not the last ones.
  expect(await text.evaluate((node) => node.scrollTop)).toBe(0);
  expect(
    await text.evaluate((node) => node.scrollHeight > node.clientHeight),
  ).toBe(true);
});

test("a typed request goes straight to writing", async ({ page }) => {
  await openCapsule(page, working("reply yes"));
  const capsule = page.locator(".cap");
  await expect(capsule).toHaveClass(/\bwrite-working\b/);
  await expect(page.locator(".live-card")).toHaveText("reply yes");
});

// --- Results -------------------------------------------------------------------

// Only runFor should advance a dismissal timer. An active clock also counts
// time spent waiting for the browser to answer between assertions.
async function pauseCardClock(page: Page) {
  await page.clock.install({ time: new Date("2026-01-01T11:59:00Z") });
  await page.clock.pauseAt(new Date("2026-01-01T12:00:00Z"));
}

test("a result quotes the request, with a pencil, and one Copy button", async ({
  page,
}) => {
  const card = await openCard(page, result());
  // Escape, Tab and Enter are armed by the backend once the card is drawn.
  await expect
    .poll(async () => (await calls(page, "arm_write_shortcuts")).length)
    .toBeGreaterThan(0);
  await expect(card.locator(".wr-request")).toHaveText(
    "“reply that Friday works”",
  );
  await expect(card.locator(".fb-body")).toHaveText(
    "Friday works for me. See you then!",
  );
  await expect(card.locator(".fb-body")).toHaveCSS("font-size", "15px");
  // X, the pencil and one button. No key caps.
  await expect(card.getByRole("button")).toHaveCount(3);
  await expect(card.locator("kbd")).toHaveCount(0);
  const copy = card.getByRole("button", { name: "Copy" });
  await expect(copy).toHaveCSS("height", "32px");
  await expect(copy).toHaveCSS("border-radius", "8px");
  await expect(copy).toHaveCSS("min-width", "72px");
  expect(Math.round((await card.boundingBox())?.width ?? 0)).toBe(440);

  await card.getByRole("button", { name: "Edit request" }).click();
  expect(await calls(page, "write_edit_request")).toHaveLength(1);

  await pauseCardClock(page);
  await copy.click();
  // One press acts once, though the button hears pointerdown and click.
  expect(await copies(page)).toEqual(["Friday works for me. See you then!"]);
  await expect(card.getByRole("button", { name: "Copied" })).toBeVisible();
  // Copied closes the card 600ms later, as the Copy Fallback Modal does.
  await page.clock.runFor(500);
  expect(await calls(page, "cancel_operation")).toHaveLength(0);
  await page.clock.runFor(200);
  expect(await calls(page, "cancel_operation")).toHaveLength(1);
  expect(await calls(page, "write_accept")).toHaveLength(0);
});

test("a rewritten selection offers Replace, and only Replace", async ({
  page,
}) => {
  const card = await openCard(
    page,
    result({ request: "make it friendlier", action: "replace" }),
  );
  await expect(card.getByRole("button", { name: "Copy" })).toHaveCount(0);
  await expect(card.getByRole("button", { name: "Insert" })).toHaveCount(0);
  await card.getByRole("button", { name: "Replace" }).click();
  expect((await calls(page, "write_accept")).map((call) => call.args)).toEqual([
    { action: "replace" },
  ]);
});

test("a copy that fails is tried again before the card says so", async ({
  page,
}) => {
  const card = await openCard(page, result(), { failedCopies: 2 });
  await card.getByRole("button", { name: "Copy" }).click();
  await expect(card.getByRole("button", { name: "Copied" })).toBeVisible();
  expect(await copies(page)).toHaveLength(3);
});

test("a copy that keeps failing says so and can be pressed again", async ({
  page,
}) => {
  const card = await openCard(page, result(), { failedCopies: 3 });
  await card.getByRole("button", { name: "Copy" }).click();
  const failed = card.getByRole("button", { name: "Couldn't copy" });
  await expect(failed).toBeVisible();
  await failed.click();
  await expect(card.getByRole("button", { name: "Copied" })).toBeVisible();
  expect(await copies(page)).toHaveLength(4);
});

test("Tab moves through close, the pencil and the button; Enter presses", async ({
  page,
}) => {
  const card = await openCard(
    page,
    result({ request: "make it friendlier", action: "replace" }),
  );
  const close = card.getByRole("button", { name: "Close" });
  const edit = card.getByRole("button", { name: "Edit request" });
  const replace = card.getByRole("button", { name: "Replace" });
  // The overlay never takes the keyboard: the backend sends the keys.
  await emit(page, "write-key", "next");
  await expect(close).toBeFocused();
  await expect(close).toHaveClass(/wr-focused/);
  await emit(page, "write-key", "next");
  await expect(edit).toBeFocused();
  await emit(page, "write-key", "next");
  await expect(replace).toBeFocused();
  await emit(page, "write-key", "previous");
  await expect(edit).toBeFocused();
  await emit(page, "write-key", "enter");
  expect(await calls(page, "write_edit_request")).toHaveLength(1);
  expect(await calls(page, "write_accept")).toHaveLength(0);
  await emit(page, "write-key", "previous");
  await expect(close).toBeFocused();
  await emit(page, "write-key", "enter");
  expect(await calls(page, "cancel_operation")).toHaveLength(1);
});

test("Enter presses the main button until Tab moves the focus", async ({
  page,
}) => {
  await openCard(page, result({ action: "replace" }));
  await emit(page, "write-key", "enter");
  expect((await calls(page, "write_accept")).map((call) => call.args)).toEqual([
    { action: "replace" },
  ]);
});

test("an answer is read and copied, with its request to edit", async ({
  page,
}) => {
  const card = await openCard(
    page,
    result({
      request: "what is this email asking for",
      text: "It asks you to confirm the delivery date.",
      answer: true,
    }),
  );
  await expect(card.locator(".fb-body")).toHaveText(
    "It asks you to confirm the delivery date.",
  );
  await expect(card.getByRole("button", { name: "Copy" })).toBeVisible();
  await expect(card.getByRole("button", { name: "Replace" })).toHaveCount(0);
  await expect(
    card.getByRole("button", { name: "Edit request" }),
  ).toBeVisible();
});

test("a result left alone goes by itself after two minutes", async ({
  page,
}) => {
  await mockNative(page, { window: "recording_overlay", card: result() });
  await pauseCardClock(page);
  await page.goto("/src/overlay/index.html");
  await expect(page.locator(".wr-card")).toBeVisible();
  await page.clock.runFor(119_000);
  expect(await calls(page, "cancel_operation")).toHaveLength(0);
  await page.clock.runFor(2_000);
  expect(await calls(page, "cancel_operation")).toHaveLength(1);
});

test("a long result scrolls inside the card and the buttons stay", async ({
  page,
}) => {
  const card = await openCard(
    page,
    result({
      text: Array.from(
        { length: 40 },
        (_, line) => `Line ${line + 1} of a long result that keeps going.`,
      ).join("\n"),
    }),
  );
  const body = card.locator(".fb-body");
  await expect(card.getByRole("button", { name: "Copy" })).toBeInViewport({
    ratio: 1,
  });
  await expect(card.getByRole("button", { name: "Close" })).toBeInViewport({
    ratio: 1,
  });
  expect(
    await body.evaluate((node) => node.scrollHeight > node.clientHeight),
  ).toBe(true);
  // A long unbroken word wraps: nothing runs out of the card.
  await show(page, result({ text: "x".repeat(400) }));
  expect(
    await body.evaluate((node) => node.scrollWidth <= node.clientWidth),
  ).toBe(true);
  // A long request stops after two lines, centred in the card.
  const request = card.locator(".wr-request");
  for (const [words, height] of [
    ["make it friendlier", 18],
    ["make it friendlier ".repeat(20), 36],
  ] as const) {
    await show(page, result({ request: words }));
    const [box, whole] = await Promise.all([
      request.boundingBox(),
      card.boundingBox(),
    ]);
    expect(box!.height).toBe(height);
    expect(
      Math.abs(box!.x + box!.width / 2 - (whole!.x + whole!.width / 2)),
    ).toBeLessThan(1);
  }
  await expect(request).toHaveCSS("text-align", "center");
});

// --- Notices -----------------------------------------------------------------

test("a setup problem offers Open Settings", async ({ page }) => {
  const card = await openCard(page, {
    kind: "notice",
    reason: "needs_model",
    detail: null,
    text: null,
    request: null,
  });
  await expect(card.getByRole("alert")).toHaveText(
    "Write for me needs an AI model that follows instructions. Choose one for Cleanup in Settings → AI Models.",
  );
  await expect(card.getByRole("button", { name: "Edit request" })).toHaveCount(
    0,
  );
  await card.getByRole("button", { name: "Open Settings" }).click();
  expect(await calls(page, "write_open_settings")).toHaveLength(1);
});

test("a notice with nothing to do has only the close button, and goes soon", async ({
  page,
}) => {
  await mockNative(page, {
    window: "recording_overlay",
    card: {
      kind: "notice",
      reason: "not_heard",
      detail: null,
      text: null,
      request: null,
    },
  });
  await pauseCardClock(page);
  await page.goto("/src/overlay/index.html");
  const card = page.locator(".wr-card");
  await expect(card.getByRole("button")).toHaveCount(1);
  await expect(card.getByRole("button", { name: "Close" })).toBeVisible();
  await page.clock.runFor(7_900);
  expect(await calls(page, "cancel_operation")).toHaveLength(0);
  await page.clock.runFor(200);
  expect(await calls(page, "cancel_operation")).toHaveLength(1);
});

test("a notice keeps text that can still be copied, beneath its message", async ({
  page,
}) => {
  const card = await openCard(page, {
    kind: "notice",
    reason: "not_pasted",
    detail: null,
    text: "Friday works for me. See you then!",
    request: null,
  });
  await expect(card.getByRole("alert")).toHaveText(
    "TalkMate couldn’t paste here. You can copy the result.",
  );
  // All of it shows: nothing is cut or scrolled.
  await expect(card.locator(".fb-body")).not.toHaveAttribute("data-more");
  await expect(card.locator(".wr-recover")).toHaveText(
    "Friday works for me. See you then!",
  );
  // The message is centred; the text to copy reads as written.
  await expect(card.getByRole("alert")).toHaveCSS("text-align", "center");
  await expect(card.locator(".wr-recover")).toHaveCSS("text-align", "start");
  await card.getByRole("button", { name: "Copy" }).click();
  expect(await copies(page)).toEqual(["Friday works for me. See you then!"]);
});

test("a password field is never read, but a result for it can be copied", async ({
  page,
}) => {
  const card = await openCard(page, {
    kind: "notice",
    reason: "secure_field",
    detail: null,
    text: "Friday works for me.",
    request: null,
  });
  await expect(card.getByRole("alert")).toHaveText(
    "TalkMate doesn’t read fields that hide what you type.",
  );
  await expect(card.getByRole("button", { name: "Replace" })).toHaveCount(0);
  await expect(card.getByRole("button", { name: "Copy" })).toBeVisible();
});

const declined = {
  kind: "notice",
  reason: "declined",
  detail: "I can only write text, so I can’t open Chrome.",
  text: "Okay. Can you open up Chrome?",
  request: "Okay. Can you open up Chrome?",
};

test("a refusal keeps the request to edit or copy", async ({ page }) => {
  const card = await openCard(page, declined);
  await expect(card.locator(".wr-request")).toHaveText(`“${declined.request}”`);
  await expect(card.getByRole("alert")).toHaveText(
    "TalkMate couldn’t do that.",
  );
  await expect(card.locator(".wr-detail")).toHaveText(declined.detail);
  // The request quoted at the top is not repeated beneath.
  await expect(card.locator(".wr-recover")).toHaveCount(0);
  await expect(card.getByRole("button", { name: "Replace" })).toHaveCount(0);
  await card.getByRole("button", { name: "Edit request" }).click();
  expect(await calls(page, "write_edit_request")).toHaveLength(1);
  // Copy takes only the user's words, never the model's explanation.
  await card.getByRole("button", { name: "Copy" }).click();
  expect(await copies(page)).toEqual([declined.text]);
  expect(await calls(page, "arm_copy_fallback_shortcuts")).toHaveLength(0);
});

test("an unclear reply is explained centred, without repeating a long request", async ({
  page,
}) => {
  const request =
    "Rewrite the whole paragraph above so it sounds friendlier, and keep it to two short sentences for the team";
  const card = await openCard(page, {
    kind: "notice",
    reason: "unclear",
    detail: null,
    text: request,
    request,
  });
  // The request shows at the top.
  await expect(card.locator(".wr-request")).toHaveText(`“${request}”`);
  const message = card.getByRole("alert");
  await expect(message).toHaveText(
    "The reply wasn’t clear, so nothing was changed. Try again.",
  );
  await expect(card.locator(".wr-recover")).toHaveCount(0);
  // Centred in the card, its lines balanced: no lone word on the last.
  await expect(message).toHaveCSS("text-align", "center");
  const [box, body] = await Promise.all([
    message.boundingBox(),
    card.locator(".fb-body").boundingBox(),
  ]);
  expect(
    Math.abs(box!.x + box!.width / 2 - (body!.x + body!.width / 2)),
  ).toBeLessThan(1);
  const lines = await message.evaluate((node) => {
    const range = document.createRange();
    range.selectNodeContents(node);
    return [...range.getClientRects()].map((rect) => rect.width);
  });
  if (lines.length > 1)
    expect(Math.min(...lines) / Math.max(...lines)).toBeGreaterThan(0.6);
  // The pencil still edits it, and Copy copies all of it.
  await expect(
    card.getByRole("button", { name: "Edit request" }),
  ).toBeVisible();
  await card.getByRole("button", { name: "Copy" }).click();
  expect(await copies(page)).toEqual([request]);
});

test("a request that could not be written from can still be copied", async ({
  page,
}) => {
  const card = await openCard(page, {
    kind: "notice",
    reason: "needs_model",
    detail: null,
    text: "make it shorter",
    request: null,
  });
  await expect(card.locator(".wr-recover")).toHaveText("make it shorter");
  await card.getByRole("button", { name: "Copy" }).click();
  expect(await copies(page)).toEqual(["make it shorter"]);
});

test("the cards share the Copy Fallback Modal's chrome in both themes", async ({
  context,
}) => {
  const colours: string[] = [];
  for (const theme of ["light", "dark"]) {
    const page = await context.newPage();
    const card = await openCard(page, result(), { theme });
    await expect(page.locator("html")).toHaveAttribute("data-theme", theme);
    await expect(card).toHaveClass(/fallback-card/);
    await expect(card).toHaveCSS("border-radius", "16px");
    await expect(card).toHaveCSS("padding", "16px");
    await expect(card).toHaveCSS("row-gap", "12px");
    colours.push(
      await card.evaluate((node) => getComputedStyle(node).backgroundColor),
    );
  }
  expect(colours[0]).not.toBe(colours[1]);
});

test("a short result is the Copy Fallback Modal's size, for the same text", async ({
  page,
}) => {
  const text = "Friday works for me. See you then!";
  const card = await openCard(page, result({ text }));
  const write = await card.boundingBox();
  const writeBody = await card.locator(".fb-body").boundingBox();
  // The regular Copy Fallback Modal, without screenshots, in its place.
  await emit(page, "show-overlay", "copy_fallback");
  await emit(page, "copy-fallback", { text, screenshots: [] });
  const modal = page.locator(".fallback-card.fb-modal:not(.wr-card)");
  await expect(modal).toBeVisible();
  await modal.evaluate((node) =>
    Promise.all(node.getAnimations().map((animation) => animation.finished)),
  );
  expect(await modal.boundingBox()).toEqual(write);
  expect(await modal.locator(".fb-body").boundingBox()).toEqual(writeBody);
});

// The window the backend gives a result it expects to take `lines` lines
// (`card_window` in overlay.rs, `lines_of` in write.rs).
const resultWindow = (lines: number) => ({
  width: 500,
  height: 232 + 22 * (Math.min(Math.max(lines, 3), 10) - 3),
});

/** A result shown in the window the backend makes for it. */
async function openResult(
  page: Page,
  text: string,
  lines: number,
  options = {},
) {
  const card = await openCard(page, result({ text }), options);
  await page.setViewportSize(resultWindow(lines));
  return card;
}

const email = [
  "Hi Sam,",
  "",
  "Thanks for the update. Friday works for me, and I will bring the notes from Tuesday.",
  "",
  "Could you send the latest numbers before then?",
  "",
  "Best,",
  "Alex",
].join("\n");

for (const theme of ["light", "dark"]) {
  test(`a result grows to show a whole email, in the ${theme} theme`, async ({
    page,
  }) => {
    const card = await openResult(page, email, 9, { theme });
    const body = card.locator(".fb-body");
    // Every line shows, at the standard body type, with its paragraphs.
    await expect(body).toHaveCSS("font-size", "15px");
    await expect(body).toHaveCSS("line-height", "22px");
    expect(
      await body.evaluate((node) => node.scrollHeight <= node.clientHeight),
    ).toBe(true);
    expect((await body.boundingBox())!.height).toBe(9 * 22);
    expect((await card.boundingBox())!.width).toBe(440);
    // The whole card is inside its window: the header and Copy too.
    for (const name of ["Close", "Edit request", "Copy"])
      await expect(card.getByRole("button", { name })).toBeInViewport({
        ratio: 1,
      });
    expect((await card.boundingBox())!.y).toBeGreaterThanOrEqual(0);
  });
}

test("a short result stays compact in its window", async ({ page }) => {
  const card = await openResult(page, "Sounds good, see you Friday!", 1);
  expect((await card.boundingBox())!.height).toBe(142);
  // The window holds little more than the card, as all of it takes clicks.
  const { height } = resultWindow(1);
  expect(height - (await card.boundingBox())!.height).toBeLessThan(100);
});

test("past ten lines a result scrolls, and its buttons stay", async ({
  page,
}) => {
  const text = Array.from(
    { length: 40 },
    (_, line) => `Line ${line + 1} of a long result that keeps going.`,
  ).join("\n");
  const card = await openResult(page, text, 40);
  const body = card.locator(".fb-body");
  expect((await body.boundingBox())!.height).toBe(220);
  expect(
    await body.evaluate((node) => node.scrollHeight > node.clientHeight),
  ).toBe(true);
  await body.hover();
  await page.mouse.wheel(0, 2000);
  await expect
    .poll(() =>
      body.evaluate(
        (node) => node.scrollTop + node.clientHeight + 1 >= node.scrollHeight,
      ),
    )
    .toBe(true);
  // Scrolled to its end, the header and Copy are where they were.
  for (const name of ["Close", "Edit request", "Copy"])
    await expect(card.getByRole("button", { name })).toBeInViewport({
      ratio: 1,
    });
});

test("notices keep the Copy Fallback Modal's size", async ({ page }) => {
  const text = Array(12).fill("Friday works for me. See you then!").join(" ");
  const card = await openCard(page, {
    kind: "notice",
    reason: "not_pasted",
    detail: null,
    text,
    request: null,
  });
  await expect(card.locator(".fb-body")).toHaveCSS("max-height", "132px");
});

test("long text scrolls without a scrollbar, here and in the Copy Fallback Modal", async ({
  page,
}) => {
  const words = Array(12).fill("Friday works for me. See you then!").join(" ");
  const card = await openCard(page, result({ text: words.repeat(3) }));
  const scrolls = async (body: ReturnType<Page["locator"]>) => {
    await expect(body).toHaveCSS("scrollbar-width", "none");
    // No room is taken for a scrollbar.
    expect(
      await body.evaluate(
        (node) =>
          node.scrollHeight > node.clientHeight &&
          node.offsetWidth === node.clientWidth,
      ),
    ).toBe(true);
    // The wheel still scrolls it.
    await body.hover();
    await page.mouse.wheel(0, 40);
    await expect
      .poll(() => body.evaluate((node) => node.scrollTop))
      .toBeGreaterThan(0);
  };
  await scrolls(card.locator(".fb-body"));
  await emit(page, "show-overlay", "copy_fallback");
  await emit(page, "copy-fallback", { text: words, screenshots: [] });
  const modal = page.locator(".fallback-card.fb-modal:not(.wr-card)");
  await expect(modal).toBeVisible();
  await modal.evaluate((node) =>
    Promise.all(node.getAnimations().map((animation) => animation.finished)),
  );
  await scrolls(modal.locator(".fb-body"));
});

test("the cards read right to left in Arabic", async ({ page }) => {
  await openCard(page, result({ action: "replace" }), { language: "ar" });
  await expect(page.locator(".ov-stage")).toHaveAttribute("dir", "rtl");
  await expect(page.locator(".wr-card")).toContainText("استبدال");
});

// --- The editor --------------------------------------------------------------

const editor = (extra: Record<string, unknown> = {}) => ({
  request: "",
  selection: false,
  opened: 1,
  ...extra,
});

async function openEditor(
  page: Page,
  state: Record<string, unknown>,
  options: {
    indicator?: "orb" | "capsule";
    language?: string;
    theme?: string;
  } = {},
) {
  await mockNative(page, { window: "write_editor", editor: state, ...options });
  await page.setViewportSize({ width: 400, height: 200 });
  await page.goto("/src/overlay/write.html");
  await expect(
    page.getByRole("dialog", { name: "Write for me" }),
  ).toBeVisible();
}

for (const theme of ["light", "dark"]) {
  test(`the focused editor keeps the live card's edge in ${theme} mode`, async ({
    page,
  }) => {
    await openEditor(page, editor({ selection: true }), {
      theme,
      indicator: "capsule",
    });
    await expect(page.locator("html")).toHaveAttribute("data-theme", theme);
    const field = page.getByRole("textbox");
    const card = page.locator(".live-card.editor");
    await expect(field).toBeFocused();
    await expect(field).toHaveCSS("outline-style", "none");
    await expect(card).toHaveCSS("outline-style", "none");
    await expect(card).not.toHaveCSS("box-shadow", "none");
    await page.emulateMedia({ forcedColors: "active" });
    await expect(card).toHaveCSS("outline-style", "solid");
    await expect(field).toHaveCSS("outline-style", "none");
  });
}

test("a typed request is sent with Enter or ✓, from the capsule's card", async ({
  page,
}) => {
  await openEditor(page, editor());
  const field = page.getByRole("textbox");
  await expect(field).toBeFocused();
  await expect(field).toHaveAttribute("placeholder", "Say what to write");
  // The live transcript card's place and shape, beneath the capsule.
  const card = page.locator(".live-card.editor");
  expect(Math.round((await card.boundingBox())?.width ?? 0)).toBe(320);
  await expect(field).toHaveCSS("text-align", "start");
  // Nothing copied is read, and there is no switch for it.
  await expect(page.getByRole("switch")).toHaveCount(0);
  expect(await calls(page, "plugin:clipboard-manager|read_text")).toHaveLength(
    0,
  );

  const send = page.getByRole("button", { name: "Write" });
  await expect(send).toBeDisabled();
  // It looks as it always does.
  await expect(send).toHaveCSS("opacity", "1");
  await field.press("Enter");
  expect(await calls(page, "write_submit")).toHaveLength(0);

  await field.fill("reply that Friday works");
  await expect(send).toBeEnabled();
  await field.press("Shift+Enter");
  expect(await calls(page, "write_submit")).toHaveLength(0);
  await expect(field).toHaveValue("reply that Friday works\n");
  await field.press("Backspace");
  await field.press("Enter");
  expect((await calls(page, "write_submit")).map((call) => call.args)).toEqual([
    { request: "reply that Friday works" },
  ]);
  await send.click();
  expect(await calls(page, "write_submit")).toHaveLength(2);
});

test("editing a request starts with it, the caret at its end", async ({
  page,
}) => {
  await openEditor(
    page,
    editor({ request: "make it friendlier", selection: true }),
  );
  const field = page.getByRole("textbox");
  await expect(field).toHaveValue("make it friendlier");
  await expect(field).toHaveAttribute(
    "placeholder",
    "Change it, or ask about it",
  );
  expect(
    await field.evaluate((node: HTMLTextAreaElement) => [
      node.selectionStart,
      node.selectionEnd,
    ]),
  ).toEqual([18, 18]);
  // Typing adds to it; nothing was selected.
  await page.keyboard.type(" and shorter");
  await expect(field).toHaveValue("make it friendlier and shorter");
  expect(await calls(page, "write_submit")).toHaveLength(0);
});

test("the indicator says the request instead", async ({ page }) => {
  await openEditor(page, editor({ request: "draft" }), {
    indicator: "capsule",
  });
  const say = page.getByRole("button", { name: "Say it instead" });
  await expect(say.locator("[data-audio-waveform]")).toBeVisible();
  await say.click();
  expect(await calls(page, "write_speak_instead")).toHaveLength(1);
  expect(await calls(page, "write_submit")).toHaveLength(0);
});

test("Escape also closes the editor from a capsule button", async ({
  page,
}) => {
  await openEditor(page, editor());
  await page.getByRole("button", { name: "Say it instead" }).press("Escape");
  expect(await calls(page, "write_editor_close")).toHaveLength(1);
  expect(await calls(page, "write_speak_instead")).toHaveLength(0);
});

test("Escape, cancel and a click elsewhere close the editor without a request", async ({
  page,
}) => {
  await openEditor(page, editor());
  await page.getByRole("textbox").fill("never mind");
  await page.keyboard.press("Escape");
  await page.getByRole("button", { name: "Close" }).click();
  // Both give the keyboard back to the app the user was in. Each close
  // names its opening, so a late one cannot close a newer editor.
  const closes = async () =>
    (await calls(page, "write_editor_close")).map((call) => call.args);
  expect(await closes()).toEqual([
    { restore: true, opened: 1 },
    { restore: true, opened: 1 },
  ]);
  // A click elsewhere already moved the keyboard.
  await emit(page, "tauri://focus", null);
  await emit(page, "tauri://blur", null);
  expect(await closes()).toEqual([
    { restore: true, opened: 1 },
    { restore: true, opened: 1 },
    { restore: false, opened: 1 },
  ]);
  expect(await calls(page, "write_submit")).toHaveLength(0);
});

/** What the editor told the backend: the request and its caret. */
const reports = async (page: Page) =>
  (await calls(page, "write_editor_text")).map(
    (call) =>
      call.args as {
        opened: number;
        revision: number;
        request: string;
        caret: { start: number; end: number };
      },
  );

test("what is typed is kept for a dictation started from the editor", async ({
  page,
}) => {
  await openEditor(page, editor({ request: "reply to Sam", opened: 3 }));
  const field = page.getByRole("textbox");
  await field.press("End");
  await page.keyboard.type(" warmly");
  const texts = await reports(page);
  // Every change, for this opening, the last one the whole request with
  // the caret after it. Each is numbered, so a late one changes nothing.
  expect(texts.every((args) => args.opened === 3)).toBe(true);
  expect(texts.at(-1)).toMatchObject({
    opened: 3,
    request: "reply to Sam warmly",
    caret: { start: 19, end: 19 },
  });
  const revisions = texts.map((args) => args.revision);
  expect(revisions).toEqual([...revisions].sort((a, b) => a - b));
  expect(new Set(revisions).size).toBe(revisions.length);
  expect(await calls(page, "write_submit")).toHaveLength(0);
});

test("a shortcut conflict explains that W is unavailable during dictation", async ({
  page,
}) => {
  await mockNative(page, { window: "bar_toast" });
  await page.goto("/src/overlay/toast.html");
  await emit(page, "write-switch-unavailable", null);
  await expect(
    page.getByText("W is unavailable. Dictation will continue."),
  ).toBeVisible();
});

test("a failed dictation start explains why without replacing the editor", async ({
  page,
}) => {
  await mockNative(page, { window: "bar_toast" });
  await page.goto("/src/overlay/toast.html");
  await emit(page, "write-editor-unavailable", null);
  await expect(page.getByText("Couldn't load the AI models")).toBeVisible();
  await emit(page, "write-editor-unavailable", "not_ready");
  await expect(page.getByText(/The Cleanup model isn’t ready/)).toBeVisible();
  await emit(page, "write-editor-unavailable", "needs_model");
  await expect(page.getByText(/Write for me needs an AI model/)).toBeVisible();
  expect(await calls(page, "write_editor_close")).toHaveLength(0);
});

test("a fresh editor says its caret is at the end before anything is typed", async ({
  page,
}) => {
  await openEditor(page, editor({ request: "reply to Sam", opened: 2 }));
  await expect
    .poll(async () => (await reports(page)).at(-1))
    .toMatchObject({
      opened: 2,
      request: "reply to Sam",
      caret: { start: 12, end: 12 },
    });
});

test("a click in the request moves where a dictation goes, with nothing typed", async ({
  page,
}) => {
  await openEditor(page, editor({ request: "reply to Sam", opened: 4 }));
  const field = page.getByRole("textbox");
  const box = (await field.boundingBox())!;
  // The start of the first line.
  await page.mouse.click(box.x + 1, box.y + 8);
  await expect
    .poll(async () => (await reports(page)).at(-1))
    .toMatchObject({
      opened: 4,
      request: "reply to Sam",
      caret: { start: 0, end: 0 },
    });
  await expect(field).toHaveValue("reply to Sam");
  expect(await calls(page, "write_submit")).toHaveLength(0);
});

test("the arrow keys and Home move where a dictation goes", async ({
  page,
}) => {
  await openEditor(page, editor({ request: "reply to Sam" }));
  const field = page.getByRole("textbox");
  await field.press("ArrowLeft");
  await field.press("ArrowLeft");
  await field.press("ArrowLeft");
  await expect
    .poll(async () => (await reports(page)).at(-1)?.caret)
    .toEqual({ start: 9, end: 9 });
  await field.press("Home");
  await expect
    .poll(async () => (await reports(page)).at(-1)?.caret)
    .toEqual({ start: 0, end: 0 });
  expect((await reports(page)).at(-1)?.request).toBe("reply to Sam");
});

test("a selection made with the keyboard or the mouse is what a dictation replaces", async ({
  page,
}) => {
  await openEditor(page, editor({ request: "reply to Sam" }));
  const field = page.getByRole("textbox");
  await field.press("Shift+ArrowLeft");
  await field.press("Shift+ArrowLeft");
  await field.press("Shift+ArrowLeft");
  await expect
    .poll(async () => (await reports(page)).at(-1)?.caret)
    .toEqual({ start: 9, end: 12 });
  await field.dblclick({ position: { x: 8, y: 8 } });
  await expect
    .poll(async () => (await reports(page)).at(-1)?.caret.start)
    .toBe(0);
  expect((await reports(page)).at(-1)?.caret.end).toBeGreaterThanOrEqual(5);
  await field.press("ControlOrMeta+a");
  await expect
    .poll(async () => (await reports(page)).at(-1)?.caret)
    .toEqual({ start: 0, end: 12 });
  // Selecting never changes the request or sends it.
  expect((await reports(page)).at(-1)?.request).toBe("reply to Sam");
  expect(await calls(page, "write_submit")).toHaveLength(0);
});

test("the caret counts emoji and accents as the request's field does", async ({
  page,
}) => {
  await openEditor(page, editor({ request: "ciao 👋 José" }));
  const field = page.getByRole("textbox");
  for (let i = 0; i < 5; i++) await field.press("ArrowLeft");
  // After the emoji, which is two units: never inside it.
  await expect
    .poll(async () => (await reports(page)).at(-1)?.caret)
    .toEqual({ start: 7, end: 7 });
  await field.press("ArrowLeft");
  await expect
    .poll(async () => (await reports(page)).at(-1)?.caret)
    .toEqual({ start: 5, end: 5 });
});

test("a request back from a dictation keeps its caret or its selection", async ({
  page,
}) => {
  // Cancelled, silent or failed: the request as typed, selection and all.
  await openEditor(
    page,
    editor({ request: "reply to Sam warmly", caret: { start: 9, end: 12 } }),
  );
  const field = page.getByRole("textbox");
  const selection = () =>
    field.evaluate((node: HTMLTextAreaElement) => [
      node.selectionStart,
      node.selectionEnd,
    ]);
  expect(await selection()).toEqual([9, 12]);
  await page.keyboard.type("Alex");
  await expect(field).toHaveValue("reply to Alex warmly");
  // Too long to send, or typed instead: the caret follows the words. A
  // caret past the end of the request stops at its end.
  await page.evaluate(() =>
    (window as any).native.openEditor({
      request: "reply to my friend Sam",
      selection: false,
      opened: 2,
      caret: { start: 18, end: 18 },
    }),
  );
  await expect(field).toHaveValue("reply to my friend Sam");
  expect(await selection()).toEqual([18, 18]);
  await page.evaluate(() =>
    (window as any).native.openEditor({
      request: "short",
      selection: false,
      opened: 3,
      caret: { start: 40, end: 90 },
    }),
  );
  await expect(field).toHaveValue("short");
  expect(await selection()).toEqual([5, 5]);
});

test("reopening a long request scrolls back to the restored cursor", async ({
  page,
}) => {
  const request = "Hello\n".repeat(14) + "Sam";
  await openEditor(page, editor({ request }));
  const field = page.getByRole("textbox");
  expect(await field.evaluate((node) => node.scrollTop)).toBeGreaterThan(0);
  await page.evaluate((request) => {
    ((window as any).native as Native).openEditor({
      request,
      opened: 2,
      selection: false,
      caret: { start: 2, end: 2 },
    });
  }, request);
  await expect.poll(() => field.evaluate((node) => node.scrollTop)).toBe(0);
});

test("a request too long to send comes back whole", async ({ page }) => {
  const long = "word ".repeat(260).trim();
  await openEditor(
    page,
    editor({ request: long, caret: { start: 600, end: 600 } }),
  );
  const field = page.getByRole("textbox");
  await expect(field).toHaveValue(long);
  expect(long.length).toBeGreaterThan(1000);
  await expect(page.getByRole("button", { name: "Write" })).toHaveAttribute(
    "aria-disabled",
    "true",
  );
  // The whole of it is what the backend holds, to shorten.
  await expect
    .poll(async () => (await reports(page)).at(-1))
    .toMatchObject({ request: long, caret: { start: 600, end: 600 } });
});

test("a blur while the editor loads closes nothing, and the next opening starts afresh", async ({
  page,
}) => {
  await mockNative(page, {
    window: "write_editor",
    editor: editor({ request: "make it friendlier" }),
    editorDelayMs: 400,
  });
  await page.setViewportSize({ width: 400, height: 200 });
  await page.goto("/src/overlay/write.html");
  await expect
    .poll(async () => (await calls(page, "get_write_editor")).length)
    .toBeGreaterThan(0);
  // The window loses the keyboard before the editor has drawn.
  await emit(page, "tauri://focus", null);
  await emit(page, "tauri://blur", null);
  const field = page.getByRole("textbox");
  await expect(field).toHaveValue("make it friendlier");
  expect(await calls(page, "write_editor_close")).toHaveLength(0);

  // Closed, then opened again for another request: its own text, focused,
  // the caret at its end, and closes name the new opening.
  await page.getByRole("button", { name: "Close" }).click();
  await page.evaluate(() =>
    ((window as any).native as Native).openEditor({
      request: "shorter",
      selection: false,
      opened: 2,
    }),
  );
  await expect(field).toHaveValue("shorter");
  await expect(field).toBeFocused();
  expect(
    await field.evaluate((node: HTMLTextAreaElement) => node.selectionStart),
  ).toBe(7);
  await emit(page, "tauri://focus", null);
  await emit(page, "tauri://blur", null);
  expect(
    (await calls(page, "write_editor_close")).map((call) => call.args),
  ).toEqual([
    { restore: true, opened: 1 },
    { restore: false, opened: 2 },
  ]);
});

test("Enter held from the card's pencil does not send the request", async ({
  page,
}) => {
  await openEditor(page, editor({ request: "make it shorter" }));
  const field = page.getByRole("textbox");
  // The repeats of the Enter that pressed the pencil arrive here.
  await field.evaluate((node) =>
    node.dispatchEvent(
      new KeyboardEvent("keydown", {
        key: "Enter",
        repeat: true,
        bubbles: true,
        cancelable: true,
      }),
    ),
  );
  await expect(field).toHaveValue("make it shorter");
  expect(await calls(page, "write_submit")).toHaveLength(0);
  await field.press("Enter");
  expect((await calls(page, "write_submit")).map((call) => call.args)).toEqual([
    { request: "make it shorter" },
  ]);
});

/** Where each part of the capsule and its card is drawn. */
const layout = (page: Page) =>
  page.evaluate(() => {
    const box = (node: Element | null) => {
      if (!node) return null;
      const { x, y, width, height } = node.getBoundingClientRect();
      return { x, y, width, height };
    };
    const capsule = document.querySelector(".cap");
    return {
      capsule: box(capsule),
      className: capsule?.className,
      cancel: box(document.querySelector(".cap .cap-btn.cancel")),
      indicator: box(
        document.querySelector(
          ".cap [data-dictation-orb], .cap [data-audio-waveform]",
        ),
      ),
      accept: box(document.querySelector(".cap .cap-btn.accept")),
      card: box(document.querySelector(".live-card")),
      // Where the first line starts. The field is always two lines tall.
      text: (({ x, y, width }: DOMRect) => ({ x, y, width }))(
        document
          .querySelector(".live-text p, .we-field")!
          .getBoundingClientRect(),
      ),
    };
  });

for (const indicator of ["orb", "capsule"] as const) {
  test(`the editor is the listening capsule and its card, with the ${indicator}`, async ({
    context,
  }) => {
    const overlay = await context.newPage();
    await openCapsule(overlay, listening(), { indicator, live: true });
    // What to say is centred in the listening card, and typed at the start.
    const { text: _said, ...listened } = await layout(overlay);

    const page = await context.newPage();
    await openEditor(page, editor(), { indicator });
    const { text: _typed, ...edited } = await layout(page);
    expect(edited).toEqual(listened);

    // No fill of its own as the pointer rests on the indicator.
    const say = page.getByRole("button", { name: "Say it instead" });
    await say.hover();
    await expect(say).toHaveCSS("background-color", "rgba(0, 0, 0, 0)");
    // The placeholder is quieter than typed words, as the listening card's.
    const muted = await overlay
      .locator(".live-placeholder")
      .evaluate((node) => getComputedStyle(node).color);
    const placeholder = await page
      .getByRole("textbox")
      .evaluate((node) => getComputedStyle(node, "::placeholder").color);
    expect(placeholder).toBe(muted);
  });
}

// The editor's window stays on screen until the capsule reveals itself, and
// hides then (overlay_drawn in write.rs). So the capsule must be complete by
// that moment, in the same place as the editor.
for (const indicator of ["orb", "capsule"] as const) {
  for (const reducedMotion of ["reduce", "no-preference"] as const) {
    test(`the editor gives way only to a finished capsule, with the ${indicator} and ${reducedMotion} motion`, async ({
      context,
    }) => {
      const request = "reply to Sam";
      const page = await context.newPage();
      await openEditor(page, editor({ request }), { indicator });
      const edited = await layout(page);

      // The overlay rests, parked, while the request is edited.
      const overlay = await context.newPage();
      await overlay.emulateMedia({ reducedMotion });
      await mockNative(overlay, { window: "recording_overlay", indicator });
      await overlay.setViewportSize({ width: 400, height: 200 });
      await overlay.goto("/src/overlay/index.html");
      await expect
        .poll(async () => (await calls(overlay, "get_overlay_state")).length)
        .toBeGreaterThan(0);
      await emit(overlay, "overlay-parked", false);
      await expect(overlay.locator(".cap")).toBeVisible();
      expect(await calls(overlay, "reveal_overlay")).toHaveLength(0);

      // What the overlay holds each time it asks to be revealed.
      await overlay.evaluate(() => {
        const internals = (window as any).__TAURI_INTERNALS__;
        const invoke = internals.invoke;
        const reveals: unknown[] = ((window as any).reveals = []);
        internals.invoke = (command: string, args: unknown) => {
          if (command === "reveal_overlay") {
            const stage = document.querySelector(".ov-stage")!;
            const canvas = document.querySelector<HTMLCanvasElement>(
              ".cap [data-dictation-orb]",
            );
            reveals.push({
              args,
              text: document.querySelector(".live-card")?.textContent,
              opacity: getComputedStyle(stage).opacity,
              moving: stage
                .getAnimations({ subtree: true })
                .filter((animation) => animation.playState === "running")
                .length,
              ring: canvas
                ? canvas
                    .getContext("2d")!
                    .getImageData(0, 0, canvas.width, canvas.height)
                    .data.some((value) => value > 0)
                : null,
            });
          }
          return invoke(command, args);
        };
      });
      await show(overlay, listening(false, false, request));
      const reveals = () => overlay.evaluate(() => (window as any).reveals);
      await expect.poll(async () => (await reveals()).length).toBe(1);
      expect(await reveals()).toEqual([
        {
          args: { bar: false },
          text: request,
          opacity: "1",
          moving: 0,
          ring: indicator === "orb" ? true : null,
        },
      ]);
      expect(await layout(overlay)).toEqual(edited);
    });
  }
}

test("the editor reads right to left in Arabic", async ({ page }) => {
  await mockNative(page, {
    window: "write_editor",
    editor: editor(),
    language: "ar",
  });
  await page.setViewportSize({ width: 400, height: 200 });
  await page.goto("/src/overlay/write.html");
  await expect(page.locator(".ov-stage")).toHaveAttribute("dir", "rtl");
  await expect(page.getByRole("textbox")).toHaveAttribute(
    "placeholder",
    "قل ما تريد كتابته",
  );
});

test("the previous result's fade cannot hide a new Write capsule on wake", async ({
  page,
}) => {
  await page.clock.install({ time: new Date("2026-01-01T00:00:00Z") });
  const card = await openCard(page, result());
  await page.clock.pauseAt(new Date("2026-01-01T00:01:00Z"));
  await card.getByRole("button", { name: "Edit request" }).click();
  await emit(page, "hide-overlay", null);
  // The webview missed the next show-overlay while hidden. On wake it
  // reads the listening request from the backend during the old fade.
  await page.evaluate((next) => {
    Object.assign((window as any).native, { card: next });
    document.dispatchEvent(new Event("visibilitychange"));
  }, listening());
  const capsule = page.locator(".cap");
  await expect(capsule).toBeVisible();
  await page.clock.runFor(500);
  await expect(capsule).toBeVisible();
  await expect(page.locator(".live-card")).toHaveText("Say what to write");
  await expect(card).toHaveCount(0);
});
