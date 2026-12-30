import { hideDuringSettingsRead, openIndicator } from "./indicator";
import { test, expect } from "@playwright/test";

for (const reducedMotion of ["no-preference", "reduce"] as const) {
  test(
    `capsule waveform responds, rolls a wave while processing, and resets with ${reducedMotion} motion`,
    { tag: "@webkit" },
    async ({ page }) => {
      const pendingFrames = await openIndicator(page, "capsule", reducedMotion);
      const bars = page.locator("[data-audio-waveform] > i");
      await expect(bars).toHaveCount(10);
      const tallestBar = () =>
        bars.evaluateAll((elements) =>
          Math.max(
            ...elements.map(
              (element) => element.getBoundingClientRect().height,
            ),
          ),
        );
      await expect.poll(tallestBar).toBe(3);
      await expect.poll(pendingFrames).toBe(0);
      await page.evaluate(() =>
        (window as any).emitNative("mic-level", Array(16).fill(0.8)),
      );
      await expect.poll(tallestBar).toBeGreaterThan(8);
      const capsule = await page.locator(".cap").boundingBox();
      expect(capsule?.width).toBe(71);
      expect(capsule?.height).toBe(28);

      // Processing rolls a crest from the first bar to the last, so the bars go
      // lopsided; listening's ripple stays symmetric about the center.
      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "processing"),
      );
      const heights = () =>
        bars.evaluateAll((elements) =>
          elements.map((element) => element.getBoundingClientRect().height),
        );
      if (reducedMotion === "reduce") {
        // Reduced motion holds the wave still at half height.
        await expect.poll(tallestBar).toBeCloseTo(3 + 0.5 * 0.45 * 17, 1);
        await expect.poll(pendingFrames).toBe(0);
      } else {
        const lopsided = async () => {
          const h = await heights();
          return Math.max(
            ...h.map((v, i) => Math.abs(v - h[h.length - 1 - i])),
          );
        };
        await expect.poll(lopsided).toBeGreaterThan(1);
        expect(await pendingFrames()).toBeGreaterThan(0);
      }
      expect(await page.locator(".cap").boundingBox()).toMatchObject({
        width: 71,
        height: 28,
      });
      const before = await heights();
      // Late microphone events must not pull the bars back to listening.
      for (let i = 0; i < 5; i++)
        await page.evaluate(() =>
          (window as any).emitNative("mic-level", Array(16).fill(0.8)),
        );
      await page.waitForTimeout(300);
      expect(await tallestBar()).toBeLessThan(13);
      if (reducedMotion === "reduce") {
        expect(await heights()).toEqual(before);
        expect(await pendingFrames()).toBe(0);
      }
      await page.evaluate(() =>
        (window as any).emitNative("hide-overlay", null),
      );
      await expect(bars).toHaveCount(0);
      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "recording"),
      );
      await expect(bars).toHaveCount(10);
      await expect.poll(tallestBar).toBe(3);

      await hideDuringSettingsRead(page, () =>
        expect.poll(tallestBar).toBeGreaterThan(4),
      );
      await expect(bars).toHaveCount(0);
      await expect.poll(pendingFrames).toBe(0);

      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "recording"),
      );
      await expect(bars).toHaveCount(10);
      await page.evaluate(() =>
        (window as any).emitNative("mic-level", Array(16).fill(0.8)),
      );
      await expect.poll(tallestBar).toBeGreaterThan(8);
    },
  );
}
