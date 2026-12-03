// test/v15_4-log-once.test.mjs
// Every event shows exactly once in the live log: a button's command answering while the timer's state poll is still
// out (the "Start anyway" double rows), a reload, the logger going quiet and coming back, and an exe restart.
// Run: node --test test/
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { closeBrowser } from './harness.mjs';
import { FakeExe151, withExe } from './v15_1-fakeexe.mjs';

after(closeBrowser);

// The exe's events carry an id (EventRow.Seq) and its state a boot id. GET /api/state can be held to line up the race.
class IdExe extends FakeExe151 {
  constructor(o) { super(o); this.evSeq = 0; this.boot = 'boot-1'; this.hold = null; }
  checks() { const c = super.checks(); c.startAnyway = !this.S; return c; }
  ev(type, x = {}) { super.ev(type, { id: ++this.evSeq, ...x }); }
  state(since) { return { ...super.state(since), boot: this.boot }; }
  post(p, body) {
    if (p === '/api/start-anyway') {   // Session.cs StartAnyway → StartTest(manual): unplugged, manual_start, start
      if (this.S) return { ok: false, error: 'A test is already running.' };
      this.startTest();
      this.events = []; this.evSeq = 0;
      this.ev('unplugged'); this.ev('manual_start'); this.at += 1000; this.ev('start'); this.sample();
      return { ok: true };
    }
    return super.post(p, body);
  }
  routes() {
    const [[pat, base]] = super.routes();
    return [[pat, async (route) => {
      const u = new URL(route.request().url());
      if (this.hold && route.request().method() === 'GET' && u.pathname === '/api/state') { this.held = (this.held || 0) + 1; await this.hold; }
      return base(route);
    }]];
  }
}

async function labels(L) {
  return (await L.page.locator('#rows tr').allInnerTexts()).map(t => t.split('\t')[1] || t);
}
function count(rows, re) { return rows.filter(t => re.test(t)).length; }

test('Start anyway while a state poll is out: Unplugged, Manual start and Test started once each', () => {
  const exe = new IdExe({ pct: 76, ac: false });
  return withExe(exe, {}, async (L) => {
    await L.step(2000);
    let release; exe.hold = new Promise(r => { release = r; });
    await L.run(1500);                                   // the timer's poll goes out and is held
    assert.ok(exe.held >= 1, 'a state poll is in flight');
    await L.click('#anyBtn'); await L.click('#confYes'); // the command answers; the page wants fresh state
    await L.run(300);
    assert.equal(exe.held, 1, 'no second state request while one is out');
    exe.hold = null; release();
    await L.step(3000);
    const rows = await labels(L);
    assert.equal(count(rows, /^Unplugged/), 1, rows.join(' | '));
    assert.equal(count(rows, /^Manual start at 76% \(below 96%\)/), 1, rows.join(' | '));
    assert.equal(count(rows, /^Test started/), 1, rows.join(' | '));
    assert.equal(exe.events.length, 3, 'the exe logged three events');
  });
});

test('a reload, the logger going quiet and coming back, and an exe restart never repeat a row', () => {
  const exe = new IdExe({ pct: 76, ac: false });
  return withExe(exe, {}, async (L) => {
    await L.step(2000);
    await L.click('#anyBtn'); await L.click('#confYes'); await L.step(2000);
    const once = (rows, when) => ['Unplugged', 'Manual start', 'Test started'].forEach(w => assert.equal(count(rows, new RegExp('^' + w)), 1, when + ': ' + w + ': ' + rows.join(' | ')));
    once(await labels(L), 'first');

    await L.page.reload(); await L.step(3000);
    once(await labels(L), 'reload');

    exe.down = true; await L.step(2500); exe.down = false; await L.step(4000);   // two failed polls, then back
    once(await labels(L), 'reconnect');

    exe.boot = 'boot-2'; exe.rev += 5; await L.step(2000);                      // the same test after an exe restart
    once(await labels(L), 'restart');
  });
});
