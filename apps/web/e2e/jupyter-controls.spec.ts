// cdp-kernel's `jupyter.controls` (cdp-kernel#588) in the built app (#1301): the
// in-app kernel's own view modules must survive the build (cdp-kernel#609).
import { expect, type Page, test } from '@playwright/test';
import { outputs, useThisBrowser, waitForReady } from './helpers';

const CELL = `const { slider, dropdown, checkbox, color, text, interact } = jupyter.controls;
const demo = await interact(async (v) => {
  if (v.fail) throw new RangeError("test error");
  await new Promise((r) => setTimeout(r, 100));
  return jupyter.md\`**\${v.name}**: rate \${v.rate}, \${v.count} × \${v.method}, \${v.tint}\`;
}, {
  rate: slider({ label: "Rate (log)", min: 0.0001, max: 1, scale: "log", value: 0.1 }),
  count: slider({ label: "Count", min: 1, max: 50, value: 10 }),
  method: dropdown({ label: "Method", options: ["mean", "median"] }),
  fail: checkbox({ label: "Throw an error" }),
  tint: color({ label: "Color", value: "#3366cc" }),
  name: text({ label: "Name", value: "run 1" }),
});`;

async function runCell(page: Page, code: string) {
  await page.locator('.jp-CodeCell').last().locator('.cm-content').click();
  await page.keyboard.insertText(code);
  await page.keyboard.press('Shift+Enter');
}

for (const colorScheme of ['light', 'dark'] as const) {
  test(`every jupyter.controls control draws and reruns interact (${colorScheme})`, async ({
    page,
  }, testInfo) => {
    await page.emulateMedia({ colorScheme });
    await page.goto('/');
    await useThisBrowser(page);
    await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({
      timeout: 60_000,
    });
    await page.getByRole('button', { name: 'New Notebook' }).first().click();
    await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
    await waitForReady(page);
    await runCell(page, CELL);

    const control = (i: number) => page.locator('.gn-AnyWidget iframe').nth(i).contentFrame();
    const result = outputs(page).last();
    await expect(result).toHaveText(/run 1: rate 0\.1, 10 × mean, #3366cc/, { timeout: 60_000 });
    const rate = control(0).getByRole('slider', { name: 'Rate (log)' });
    await expect(rate).toBeVisible();
    await expect(rate).toHaveValue('750');

    // Dragged with the pointer, to the far end.
    const box = (await rate.boundingBox())!;
    await page.mouse.move(box.x + box.width * 0.75, box.y + box.height / 2);
    await page.mouse.down();
    await page.mouse.move(box.x + box.width + 20, box.y + box.height / 2, { steps: 8 });
    await page.mouse.up();
    await expect(result).toHaveText(/rate 1, 10 × mean/);

    await control(1).getByRole('slider', { name: 'Count' }).fill('42');
    await expect(result).toHaveText(/42 × mean/);
    await control(2).getByRole('combobox', { name: 'Method' }).selectOption('median');
    await expect(result).toHaveText(/42 × median/);
    await control(4).getByLabel('Color').fill('#ff0000');
    await expect(result).toHaveText(/median, #ff0000/);
    const name = control(5).getByRole('textbox', { name: 'Name' });
    await name.fill('run 2');
    await name.press('Enter');
    await expect(result).toHaveText(/run 2: rate 1, 42 × median, #ff0000/);

    const fail = control(3).getByRole('checkbox', { name: 'Throw an error' });
    await fail.check();
    await expect(result).toHaveText(/RangeError: test error/);
    await fail.uncheck();
    await expect(result).toHaveText(/run 2: rate 1/);
    await page.screenshot({ path: testInfo.outputPath(`controls-${colorScheme}.png`) });
  });
}
