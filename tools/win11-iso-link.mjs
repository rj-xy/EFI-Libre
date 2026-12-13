// Gets the Windows 11 x64 ISO download link from Microsoft's download page
// by clicking through it in headless Brave, the same as a person would.
// Usage: node win11-iso-link.mjs ["English (United Kingdom)"]
// Prints the link on stdout; on failure saves a screenshot to $EFILIBRE_SHOTS (default /tmp/efilibre).
import { mkdirSync } from 'node:fs';
import { chromium } from 'playwright-core';

const lang = process.argv[2] ?? 'English (United Kingdom)';
const page_url = 'https://www.microsoft.com/en-au/software-download/windows11';

const browser = await chromium.launch({
  executablePath: '/usr/bin/brave-browser',
  headless: true,
});
const page = await browser.newPage({ locale: 'en-AU' });

try {
  await page.goto(page_url, { waitUntil: 'domcontentloaded' });

  const edition = page.locator('#product-edition');
  await edition.waitFor({ timeout: 30000 });
  const value = await edition.locator('option', { hasText: 'Windows 11' }).first().getAttribute('value');
  await edition.selectOption(value);
  await page.locator('#submit-product-edition').click();
  console.error(`🟢 edition ${value}`);

  const languages = page.locator('#product-languages');
  await languages.waitFor({ timeout: 60000 });
  await page.waitForFunction(
    (l) => [...document.querySelectorAll('#product-languages option')].some((o) => o.textContent.includes(l)),
    lang,
    { timeout: 60000 },
  );
  const option = await languages.locator('option', { hasText: lang }).first().getAttribute('value');
  await languages.selectOption(option);
  await page.locator('#submit-sku').click();
  console.error(`🟢 language ${lang}`);

  const link = page.locator('a[href*="prss.microsoft.com"], a[href*=".iso"]').filter({ hasText: /64/ }).first();
  await link.waitFor({ timeout: 60000 });
  console.log(await link.getAttribute('href'));
} catch (err) {
  const shots = process.env.EFILIBRE_SHOTS ?? '/tmp/efilibre';
  mkdirSync(shots, { recursive: true });
  await page.screenshot({ path: `${shots}/win11-iso-link-fail.png`, fullPage: true });
  console.error(`🪵 screenshot: ${shots}/win11-iso-link-fail.png`);
  const options = await page.locator('#product-languages option').allTextContents().catch(() => []);
  console.error(`🔴 ${err.message}\n--- language options ---\n${JSON.stringify(options)}`);
  process.exitCode = 1;
} finally {
  await browser.close();
}
