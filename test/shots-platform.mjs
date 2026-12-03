// test/shots-platform.mjs
// Screenshots of the main screens (Ready, Logging, Done) in Chromium (Windows' engine) and WebKit (the Mac's engine),
// at 1024×600, 1366×768 and 1440×900, light and dark, into test/results/shots/<label>/.
//   node test/shots-platform.mjs <label> [--safari15]
// --safari15 serves the page with the CSS Safari 15 (macOS 12's WebKit) can't parse removed: any declaration with
// container units (cqw/cqh/cqi/cqb/cqmin/cqmax) and every @container block. It shows what a macOS 12 Mac draws.
// LOGGER_PAGE=<file> screenshots another copy of the page (e.g. an older one, for a before/after).
import fs from 'node:fs';
import path from 'node:path';
import { ROOT, asSafari15 } from './harness.mjs';

const label = process.argv[2] || 'now';
const safari15 = process.argv.includes('--safari15');
const src = process.env.LOGGER_PAGE ? path.resolve(process.env.LOGGER_PAGE) : path.join(ROOT, 'src', 'web', 'index.html');
const out = path.join(ROOT, 'test', 'results', 'shots', label);
fs.mkdirSync(out, { recursive: true });

if (safari15) {
  const tmp = path.join(out, 'page-safari15.html');
  fs.writeFileSync(tmp, asSafari15(fs.readFileSync(src, 'utf8')));
  process.env.LOGGER_PAGE = tmp;
} else process.env.LOGGER_PAGE = src;

const { FakeExe151, withExe, MIN } = await import('./v15_1-fakeexe.mjs');
const { closeBrowser } = await import('./harness.mjs');

const sizes = [[1024, 600], [1366, 768], [1440, 900]];
let n = 0;
for (const engine of ['chromium', 'webkit']) {
  for (const [w, h] of sizes) {
    for (const scheme of ['light', 'dark']) {
      const exe = new FakeExe151({ pct: 100, ac: true });
      await withExe(exe, { engine, viewport: { width: w, height: h }, colorScheme: scheme }, async (L) => {
        const shot = async (screen) => { await L.page.screenshot({ path: path.join(out, `${screen}-${w}x${h}-${scheme}-${engine}.png`) }); n++; };
        await L.step(1500); await shot('ready');
        exe.unplug(); await L.step(4000);
        for (let i = 0; i < 6; i++) { exe.at += 5 * MIN; exe.drain(98 - i * 3); }
        await L.step(2000); await shot('logging');
        exe.end('stop'); await L.step(3000); await shot('done');
      });
    }
  }
}
await closeBrowser();
console.log(`${n} screenshots in ${out}`);
