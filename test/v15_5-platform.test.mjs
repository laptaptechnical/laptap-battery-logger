// test/v15_5-platform.test.mjs
// The same page on Windows and on a Mac (app.platform "mac"): the Done facts (8, with System and the merged Pauses),
// the platform words (Low Power Mode, macOS, Cycles sub), the "Charging stopped at N%" screen, the ran-out line and
// the folder the report was saved to.
// Run: node --test test/
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { closeBrowser } from './harness.mjs';
import { FakeExe151, withExe, SEL, MIN } from './v15_1-fakeexe.mjs';

after(closeBrowser);
const stage = (L) => L.text(SEL.stage);
async function toLogging(L, exe) { await L.step(1000); exe.unplug(); await L.step(4000); assert.equal(exe.S && exe.S.status, 'running', 'test started'); }
async function toDone(L, exe, patch) {
  await toLogging(L, exe);
  for (let i = 0; i < 3; i++) { exe.at += 10 * MIN; exe.drain(90 - i * 10); }
  exe.end('stop'); Object.assign(exe.result, patch || {}); await L.step(5000);
}
const facts = (L) => L.page.$$eval('#facts .fact', (els) => els.map((e) => ({
  k: e.querySelector('.k').textContent, v: e.querySelector('.v').textContent, s: e.querySelector('.s').textContent })));

test('Windows Done: 8 facts, System = Windows + power plan, one Pauses fact, "reported by Windows"', () => {
  const exe = new FakeExe151({ pct: 100, ac: true });
  return withExe(exe, {}, async (L) => {
    await toDone(L, exe, { pauseCount: 2, pauseS: 420, sleepCount: 1, sleepS: 750 });
    const f = await facts(L);
    assert.deepEqual(f.map((x) => x.k), ['est. 100 → 0%', 'Health', 'Average draw', 'Cycles', 'Pauses', 'Video', 'Brightness', 'System']);
    const by = Object.fromEntries(f.map((x) => [x.k, x]));
    assert.equal(by.System.v, 'Windows 11 Pro'); assert.equal(by.System.s, 'Power plan: Balanced');
    assert.equal(by.Pauses.v, '2 + 1 sleep'); assert.match(by.Pauses.s, /7 min paused · sleep .* not counted/);
    assert.equal(by.Cycles.s, 'reported by Windows');
    assert.equal(by.Brightness.s, 'battery saver off');
    assert.match(await stage(L), /Report saved to the Desktop/);
    assert.deepEqual(L.consoleErrors, []);
  });
});

test('Mac Done: System = macOS version with no power plan, Low Power Mode, "reported by macOS"', () => {
  const exe = new FakeExe151({ pct: 100, ac: true });
  exe.app.platform = 'mac';
  return withExe(exe, {}, async (L) => {
    await toDone(L, exe, { windows: 'macOS 12.7.6', plan: 'n/a',
      files: { html: '/Users/tech/Desktop/Battery C02VK1ABHV2J 2026-12-03 0900.html', csv: '/Users/tech/Desktop/x.csv', folder: '/Users/tech/Desktop' } });
    const by = Object.fromEntries((await facts(L)).map((x) => [x.k, x]));
    assert.equal(Object.keys(by).length, 8);
    assert.equal(by.System.v, 'macOS 12.7.6'); assert.equal(by.System.s, '');
    assert.equal(by.Pauses.v, '0'); assert.equal(by.Pauses.s, 'none');
    assert.equal(by.Cycles.s, 'reported by macOS');
    assert.equal(by.Brightness.s, 'Low Power Mode off');
    const s = await stage(L);
    assert.match(s, /Report saved to the Desktop/); assert.match(s, /Battery C02VK1ABHV2J 2026-12-03 0900\.html/);
    assert.doesNotMatch(s, /Windows|Power plan|undefined|NaN/);
  });
});

test('Mac: Desktop refused → "Report saved to Documents"', () => {
  const exe = new FakeExe151({ pct: 100, ac: true });
  exe.app.platform = 'mac';
  return withExe(exe, {}, async (L) => {
    const dir = '/Users/tech/Documents/Laptap Battery Logger';
    await toDone(L, exe, { windows: 'macOS 14.5', files: { html: dir + '/a.html', csv: dir + '/a.csv', folder: dir } });
    assert.equal(await L.text('#savedT'), 'Report saved to Documents');
  });
});

test('Mac battery ran out: "macOS put the Mac to sleep at x% after h:mm (counted time)"', () => {
  const exe = new FakeExe151({ pct: 100, ac: true });
  exe.app.platform = 'mac';
  return withExe(exe, {}, async (L) => {
    await toDone(L, exe, { kind: 'battery_ran_out', endPct: 4, runtimeS: 3 * 3600 + 12 * 60 });
    assert.equal(await L.text('#doneTitle'), 'Battery ran out');
    assert.equal(await L.text('#range'), 'macOS put the Mac to sleep at 4% after 3:12 (counted time)');
  });
});

test('charge limit: "Charging stopped at N%" with the platform hint (Windows, then Mac)', async () => {
  class Capped extends FakeExe151 { checks() { const c = super.checks(); c.chargeLimitHint = true; return c; } }
  for (const [platform, hint] of [['windows', "A battery charge-limit setting may stop it at 80%. Turn it off in the maker's battery app."],
    ['mac', 'Optimized Battery Charging may stop at 80%. Turn it off in Battery settings.']]) {
    const exe = new Capped({ pct: 80, ac: true });
    exe.app.platform = platform;
    await withExe(exe, {}, async (L) => {
      await L.step(2000);
      assert.equal(await L.text('#step'), 'Charging stopped at 80%', platform);
      assert.equal(await L.text('#hint'), hint, platform);
    });
  }
});

test('Mac Logging: battery detail says Low Power Mode and the critical note names macOS', () => {
  const exe = new FakeExe151({ pct: 100, ac: true });
  exe.app.platform = 'mac';
  return withExe(exe, {}, async (L) => {
    await toLogging(L, exe);
    assert.match(await L.page.locator('#bdet').innerHTML(), /Low Power Mode/);
    assert.match(await L.page.locator('#critNote').textContent(), /^Logs until macOS puts the Mac to sleep/);
  });
});

test('Mac Diagnostics: app.diagnostics "failed" after the click shows "didn\'t start" with Try again', () => {
  const exe = new FakeExe151({ pct: 100, ac: true });
  exe.app.platform = 'mac'; exe.app.diagnostics = null;
  return withExe(exe, {}, async (L) => {
    await L.step(1000);
    exe.app.diagnostics = { state: 'starting', ms: 1 }; await L.step(1000);
    assert.equal(await L.page.isVisible('#toastFix'), false);
    exe.app.diagnostics = { state: 'failed', ms: 2 }; await L.step(1000);
    assert.equal(await L.text('#toastT'), "Laptap Diagnostics didn't start.");
    assert.ok(await L.page.isVisible('#toastFix'));
  });
});

test('Mac battery row: Charge = the Charge tile %, Energy left on its own row, serial shown', () => {
  const exe = new FakeExe151({ pct: 86, ac: true });
  exe.app.platform = 'mac';
  exe.batteries = [{ id: 'b0', maker: 'DP', serial: 'D8653xxxx', designMwh: 54400, fullMwh: 54400, nowMwh: 44200, pct: 86,
    energyNote: 'remaining, from the battery', status: 'charging', cycles: 312 }];
  return withExe(exe, {}, async (L) => {
    await L.step(2000);
    const h = await L.page.locator('#bdet').innerText();
    assert.match(h, /Charge\s*86%/); assert.match(h, /Energy left\s*44\.2 Wh \(remaining, from the battery\)/);
    assert.match(h, /Serial\s*D8653xxxx/); assert.doesNotMatch(h, /81%/);
  });
});
