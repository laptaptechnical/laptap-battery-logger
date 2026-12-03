// test/v15_5_1-webkit.test.mjs
// The Mac draws the page in WebKit, Windows in Chromium (WebView2). Ready, Logging and Done must lay out the same in
// both: every main block within a few pixels, the same font sizes and paddings, and no page scroll. macOS 12's older
// WebKit: the WebKit side loads the page with the CSS Safari 15 can't parse removed (asSafari15), so the
// 15.5.0 bug (container units) fails here. tests/css-safari15.test.mjs also refuses such CSS outright.
// Run: node --test --test-concurrency=1 test/      (WebKit = Playwright's cached build; nothing is installed)
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { closeBrowser, asSafari15 } from './harness.mjs';
import { FakeExe151, withExe, MIN } from './v15_1-fakeexe.mjs';

after(closeBrowser);

const BLOCKS = ['header', '.band', '.stats', '.actions', '.runbody', '.loghead', '.pre', '.pre .step', 'button.huge',
  '.done .left', '.done .right', '.runtime', '#facts'];

async function measure(L) {
  return L.page.evaluate((sels) => {
    const out = {};
    for (const s of sels) {
      const e = document.querySelector(s);
      if (!e || !e.offsetParent) continue;
      const r = e.getBoundingClientRect(), cs = getComputedStyle(e);
      out[s] = { x: r.x, y: r.y, w: r.width, h: r.height, fs: parseFloat(cs.fontSize), pt: parseFloat(cs.paddingTop), pl: parseFloat(cs.paddingLeft) };
    }
    out.scroll = document.scrollingElement.scrollHeight > innerHeight + 1 || document.scrollingElement.scrollWidth > innerWidth + 1;
    return out;
  }, BLOCKS);
}

async function screens(engine, viewport, filter) {
  const got = {};
  const exe = new FakeExe151({ pct: 100, ac: true });
  exe.pageFilter = filter;
  await withExe(exe, { engine, viewport }, async (L) => {
    await L.step(1500); got.ready = await measure(L);
    exe.unplug(); await L.step(4000);
    for (let i = 0; i < 4; i++) { exe.at += 5 * MIN; exe.drain(97 - i * 3); }
    await L.step(2000); got.logging = await measure(L);
    exe.end('stop'); await L.step(3000); got.done = await measure(L);
  });
  return got;
}

const TOL = 6; // px: text metrics differ slightly between engines
for (const [w, h] of [[1024, 600], [1366, 768]]) {
  test(`WebKit lays out like Chromium at ${w}×${h}`, async () => {
    const c = await screens('chromium', { width: w, height: h });
    const k = await screens('webkit', { width: w, height: h }, asSafari15);   // as a macOS 12 Mac parses it
    for (const scr of ['ready', 'logging', 'done']) {
      assert.equal(k[scr].scroll, false, `${scr}: WebKit page scrolls`);
      const keys = Object.keys(c[scr]).filter((s) => s !== 'scroll');
      assert.ok(keys.length >= 3, `${scr}: blocks found`);
      for (const s of keys) {
        const a = c[scr][s], b = k[scr][s];
        assert.ok(b, `${scr}: ${s} missing in WebKit`);
        for (const p of ['x', 'y', 'w', 'h']) assert.ok(Math.abs(a[p] - b[p]) <= TOL, `${scr} ${s} ${p}: chromium ${a[p]} vs webkit ${b[p]}`);
        for (const p of ['fs', 'pt', 'pl']) assert.ok(Math.abs(a[p] - b[p]) <= 0.5, `${scr} ${s} ${p}: chromium ${a[p]} vs webkit ${b[p]}`);
      }
    }
  });
}
