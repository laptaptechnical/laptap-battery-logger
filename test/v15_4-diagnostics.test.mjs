// test/v15_4-diagnostics.test.mjs
// The header's "Execute Laptap Diagnostics" button: one POST /api/diagnostics (no body: the exe owns the command),
// in any state; the result shows as a toast, and a failed launch's toast has a Try again button.
// Run: node --test test/
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { closeBrowser } from './harness.mjs';
import { FakeExe151, withExe } from './v15_1-fakeexe.mjs';

after(closeBrowser);

class DiagExe extends FakeExe151 {
  constructor(o) { super(o); this.diag = []; this.diagError = null; }
  post(p, body) {
    if (p === '/api/diagnostics') { this.diag.push(body); return this.diagError ? { ok: false, error: this.diagError } : { ok: true }; }
    return super.post(p, body);
  }
}

test('Execute Laptap Diagnostics: in the header, posts once with no command from the page, works during a test', () => {
  const exe = new DiagExe({ pct: 100, ac: true });
  return withExe(exe, {}, async (L) => {
    await L.step(1000);
    assert.equal((await L.text('header #diagBtn')), 'Execute Laptap Diagnostics');
    await L.click('#diagBtn');
    assert.equal(exe.diag.length, 1, 'one POST');
    assert.deepEqual(exe.diag[0], {}, 'no body: the page never sends a command');
    assert.equal(await L.text('#toastT'), 'Opening Laptap Diagnostics in PowerShell.');
    assert.equal(await L.page.isVisible('#toastFix'), false, 'no fix button on success');
    exe.unplug(); await L.step(4000);
    assert.equal(exe.S && exe.S.status, 'running', 'test running');
    await L.click('#diagBtn');
    assert.equal(exe.diag.length, 2, 'works during a test');
    assert.equal(exe.S.status, 'running', 'the test keeps running');
  });
});

test('a failed launch shows a toast with Try again, which posts again', () => {
  const exe = new DiagExe({ pct: 100, ac: true });
  exe.diagError = "Couldn't open Laptap Diagnostics: The system cannot find the file specified";
  return withExe(exe, {}, async (L) => {
    await L.step(1000);
    await L.click('#diagBtn');
    assert.equal(await L.text('#toastT'), "Couldn't open Laptap Diagnostics.");
    assert.equal(await L.page.getAttribute('#toast', 'title'), exe.diagError, 'the detail is the tooltip');
    assert.ok(await L.page.isVisible('#toastFix'));
    assert.equal(await L.text('#toastFix'), 'Try again');
    exe.diagError = null; await L.click('#toastFix');
    assert.equal(exe.diag.length, 2, 'Try again posts again');
    assert.equal(await L.text('#toastT'), 'Opening Laptap Diagnostics in PowerShell.');
    assert.equal(await L.page.isVisible('#toastFix'), false);
  });
});

test('on a Mac (app.platform "mac") the toasts name Terminal', () => {
  const exe = new DiagExe({ pct: 100, ac: true });
  exe.app.platform = 'mac';
  return withExe(exe, {}, async (L) => {
    await L.step(1000);
    await L.click('#diagBtn');
    assert.equal(await L.text('#toastT'), "Opening Terminal. It may ask for this Mac's password.");
    exe.diagError = 'x'; await L.click('#diagBtn');
    assert.equal(await L.text('#toastT'), "Couldn't open Terminal.");
  });
});
