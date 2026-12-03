// tests/css-safari15.test.mjs
// The Mac app draws the page in macOS's own WebKit; macOS 12 has Safari 15's engine. That engine silently drops any CSS
// declaration it can't parse, which broke the whole Mac layout in 15.5.0 (container units). This keeps every style
// in the page to what Safari 15.0 understands. Runs in build.ps1 and on the Mac CI build (node --test tests/).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const html = fs.readFileSync(path.join(ROOT, 'src', 'web', 'index.html'), 'utf8');
// All <style> blocks and style="" attributes, comments removed.
const css = [...html.matchAll(/<style[^>]*>([\s\S]*?)<\/style>/g)].map((m) => m[1])
  .concat([...html.matchAll(/\sstyle="([^"]*)"/g)].map((m) => m[1]))
  .join('\n').replace(/\/\*[\s\S]*?\*\//g, '');
// Inline styles set from script (el.style.x = '...') too.
const js = [...html.matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)].map((m) => m[1]).join('\n');

// Feature → first Safari that has it (all newer than 15.0).
const NOT_IN_SAFARI15 = [
  [/\b\d*\.?\d+cq(?:w|h|i|b|min|max)\b/, 'container units (Safari 16)'],
  [/@container\b|container-type|container-name/, '@container (Safari 16)'],
  [/:has\(/, ':has() (Safari 15.4)'],
  [/color-mix\(/, 'color-mix() (Safari 16.2)'],
  [/\b\d*\.?\d+[dsl]v(?:h|w|min|max)\b/, 'dvh/svh/lvh (Safari 15.4)'],
  [/\bsubgrid\b/, 'subgrid (Safari 16)'],
  [/@layer\b/, '@layer (Safari 15.4)'],
  [/\btext-wrap\s*:\s*(?:pretty|stable)/, 'text-wrap pretty/stable'],
  [/[{;]\s*&/, 'CSS nesting (Safari 16.5)'],
  [/\b(?:round|mod|rem)\(/, 'round()/mod()/rem() (Safari 15.4)'],
  [/\boklch\(|\boklab\(|\blch\(/, 'oklch/lch colours (Safari 15.4)'],
  [/accent-color/, 'accent-color (Safari 15.4)'],
];

for (const [re, what] of NOT_IN_SAFARI15) {
  test(`page CSS has no ${what}`, () => {
    const m = css.match(re);
    assert.equal(m, null, m ? `found "${m[0]}" near: ${css.slice(Math.max(0, m.index - 60), m.index + 40)}` : '');
    const j = js.match(new RegExp(`style[^\\n]{0,80}${re.source}`));
    assert.equal(j, null, j ? `script sets "${j[0]}"` : '');
  });
}

test(':focus-visible always has a :focus fallback (Safari 15.4+ only)', () => {
  const fv = (css.match(/:focus-visible/g) || []).length;
  if (fv) assert.ok(/:focus(?![-\w])/.test(css), 'add a plain :focus rule so Safari 15.0–15.3 still shows a focus ring');
});
