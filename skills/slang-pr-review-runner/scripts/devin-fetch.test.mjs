// Runs the page expressions shipped in devin-fetch.sh (DONE_EXPR, EXPAND_EXPR,
// FINDINGS_EXPR, FRESHNESS_EXPR) and its markdown extractor against fake pages,
// so the test exercises the script's own code and not a copy of it. The findings
// cases replay devin-fetch.fixture.json, trimmed from live Devin pages.
// Run: node devin-fetch.test.mjs
import {spawnSync} from 'child_process';
import {mkdtempSync, readFileSync, writeFileSync} from 'fs';
import {tmpdir} from 'os';
import {dirname, join} from 'path';
import {fileURLToPath} from 'url';

const here = dirname(fileURLToPath(import.meta.url));
const sh = readFileSync(join(here, 'devin-fetch.sh'), 'utf8');
function expr(name) {
  const m = sh.match(new RegExp(`^${name}='([\\s\\S]*?)'\\n`, 'm'));
  if (!m) { console.error(`could not extract ${name} from devin-fetch.sh`); process.exit(2); }
  return m[1];
}

// A fake page: innerText plus buttons with a label, an optional aria-expanded
// value, and a click log.
function page(text, buttons = [], flags = {}) {
  const clicked = [];
  const els = buttons.map(([label, expanded]) => ({
    textContent: label,
    getAttribute: (n) => (n === 'aria-expanded' ? (expanded ?? null) : null),
    click: () => clicked.push(label),
  }));
  globalThis.window = {...flags};
  globalThis.document = {body: {innerText: text}, querySelectorAll: () => els};
  return clicked;
}

let bad = 0;
function check(name, got, want) {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) bad++;
  console.log(`${ok ? 'ok  ' : 'BAD '} ${name}${ok ? '' : `: want ${JSON.stringify(want)}, got ${JSON.stringify(got)}`}`);
}

const DONE = expr('DONE_EXPR');
const H = "Devin's analysis";
const polled = {__devinFetchViewClicked: true, __devinFetchNewClicked: true};
const doneCases = [
  ['finished page: heading, flags, settled rail', `${H}\n2 Flags\nChecks\n9/9`, true],
  ['finished page: per-category counts', `${H}\n0 Vulnerabilities\n1 Bug\n1 Flag`, true],
  ['older heading spelling', "Devin's AI analysis\n2 Flags\nChecks 22/22", true],
  ['transition card: Analysis complete', `${H}\nAnalysis complete`, true],
  ['settled rail before the banner renders', `${H}\nChecks 22/22`, true],
  ['failed checks still carry a verdict', `${H}\n1 Flag\n2 checks failed`, true],
  ['no flags with the all-passed banner', `${H}\nNo flags\nAll checks passed`, true],
  ['partial rail with the verdict behind View results', `${H}\nView results\nChecks 12/22`, false],
  ['partial rail while diffs load', `${H}\nChecks 3/22\nLoading diffs…`, false],
  ['still generating', `${H}\nGenerating...\nNo flags`, false],
  ['in progress, no result', `PR analysis in progress\n${H}`, false],
  ['partial rail only, no heading', 'Checks 12/22', false],
];
for (const [name, text, want] of doneCases) { page(text, [], polled); check(`done: ${name}`, eval(DONE), want); }

let clicks = page(`${H}\n2 Flags\nChecks 9/9`, [['New analysis 2'], ['View results']]);
check('done: first poll opens the newest analysis and waits', [eval(DONE), clicks], [false, ['New analysis 2']]);
clicks = page(`${H}\nAnalysis complete`, [['New analysis 2'], ['View results']], {__devinFetchNewClicked: true});
check('done: next poll clicks View results once and waits', [eval(DONE), clicks], [false, ['View results']]);

const EXPAND = expr('EXPAND_EXPR');
clicks = page('', [['1 Bug', 'true'], ['1 Flag', 'false'], ['0 Vulnerabilities', 'true'], ['2 Flags'], ['Outdated1 Bug', 'false'], ['Post to GitHub'], ['Copy'], ['Read more']]);
eval(EXPAND);
check('expand: clicks closed and legacy headers only, never Post to GitHub', clicks, ['1 Flag', '2 Flags', 'Outdated1 Bug', 'Read more']);

const FRESH = expr('FRESHNESS_EXPR');
const tab = (rows) => `Description\nDiscussion\n1\nCommits\n${rows.length}\n` + rows.map(([title, sha, current]) =>
  `${title}\n${current ? 'Current\n•\n' : ''}5 minutes ago\n•\nwriter\n${current ? '•\n' : ''}${sha}\n${current ? 'Analysis complete\n' : ''}`).join('');
page(tab([['Merge main', '4499555', true], ['Fix timeout', '2af0bda'], ['Add test', '8f74de2']]));
check('freshness: analysed commit is the newest', eval(FRESH), 'Analysis is up to date (4499555)');
page(tab([['Merge main', '4499555'], ['Fix timeout', '2af0bda', true], ['Add test', '8f74de2']]));
check('freshness: analysed commit is older than the head', eval(FRESH), 'Analysis is behind the head commit (analysed 2af0bda, head 4499555)');
page(`${H}\nCommits\n3\n${H}\nNarrative text`);
check('freshness: tab did not open, no Current marker', eval(FRESH), 'unknown');
page(`${H}\n1 Flag`);
check('freshness: no Commits tab', eval(FRESH), 'unknown');

// A fixture page for FINDINGS_EXPR: section headers whose aria-controls names the
// region of finding rows, and a click on a row that shows its comment card when
// the fixture has one. A card's text gains the Learn more part once its
// <details> is open. A fake clock makes the wait for a missing card instant.
const fx = JSON.parse(readFileSync(join(here, 'devin-fetch.fixture.json'), 'utf8'));
let now = 0;
Date.now = () => now;
globalThis.setTimeout = (fn, ms) => { now += ms; queueMicrotask(fn); };
function findingsPage({sections, cards}) {
  const clicked = [], shown = [], regions = {}, buttons = [];
  sections.forEach(({header, expanded, rows}, i) => {
    buttons.push({textContent: header, getAttribute: (n) => ({'aria-expanded': expanded, 'aria-controls': rows ? `r${i}` : null})[n] ?? null});
    if (!rows) return;
    const els = rows.map(({text, aria}) => ({innerText: text, textContent: text.replace(/\n/g, ''), getAttribute: (n) => (n === 'aria-label' ? aria : null), click() {
      clicked.push(text.split('\n')[0] || aria);
      const c = cards.find((k) => k.closed.split('\n').includes(text.split('\n')[0]));
      const details = {open: false};
      if (c) shown.push({get innerText() { return details.open ? c.open : c.closed; }, querySelectorAll: () => (c.open ? [details] : [])});
    }}));
    regions[`r${i}`] = {querySelectorAll: () => els};
    buttons.push(...els);
  });
  globalThis.document = {getElementById: (id) => regions[id] ?? null, querySelectorAll: (s) => (s === 'button' ? buttons : s === '[data-quote-comment-id]' ? shown : [])};
  return clicked;
}

// The markdown extractor (the PY heredoc), run on a page text and harvested findings.
const py = sh.match(/<<'PY'\n([\s\S]*?)\nPY\n/)[1];
function extract(text, findings) {
  const dir = mkdtempSync(join(tmpdir(), 'devin-fetch-'));
  writeFileSync(join(dir, 'page.txt'), text);
  writeFileSync(join(dir, 'findings.json'), findings);
  const r = spawnSync('python3', ['-', join(dir, 'page.txt'), join(dir, 'none'), join(dir, 'none'), join(dir, 'findings.json')], {input: py, encoding: 'utf8'});
  return r.stdout + r.stderr;
}
const section = (md, name) => md.split(`\n## ${name}\n`)[1].split('\n## ')[0].trim();

const FINDINGS = expr('FINDINGS_EXPR');
clicks = findingsPage(fx.pages[14874]);
let got = await eval(FINDINGS);
const [bug] = JSON.parse(got);
check('findings: reads the bug card with its Learn more part', [bug.cat, bug.title, bug.kind, bug.loc, bug.label, bug.body.startsWith('For a by-value struct'), /\n\nMetal storage lowering[\s\S]*\n\nRecommended fix: Restrict/.test(bug.body), /Learn more|Copy bug|Mark resolved/.test(bug.body)],
  ['bugs', 'By-value shader arguments lose their snapshots', 'Bug', 'slang-emit.cpp:2796', 'Potential Bug', true, true, false]);
check('findings: clicks only the finding row', clicks, ['By-value shader arguments lose their snapshots']);
let md = extract(fx.pages[14874].text, got);
check('extract: the bug keeps title, kind, location and full body', [/^### By-value shader arguments lose their snapshots\n\nBug \(Potential Bug\) · slang-emit\.cpp:2796\n\nFor a by-value[\s\S]*Recommended fix:/.test(section(md, 'Bugs')), section(md, 'Flags'), section(md, 'Vulnerabilities')],
  [true, '(none reported)', '(none reported)']);

clicks = findingsPage(fx.pages[13583]);
got = await eval(FINDINGS);
check('findings: a flag without a card keeps an empty body', JSON.parse(got).map((f) => [f.cat, f.kind, f.loc, f.body.slice(0, 20)]),
  [['flags', 'Investigate', 'promote-param-fields.slang:86-88', 'The size floor is go'], ['flags', 'Investigate', 'slang-emit.cpp:2471-2474', ''], ['flags', 'Investigate', 'slang-ir-promote-param-fields.cpp:407-425', '']]);
check('findings: never clicks Resolve, Post to GitHub or Copy', clicks.filter((c) => /^(Resolve|Post to GitHub|Copy)$/.test(c)), []);
md = extract(fx.pages[13583].text, got);
check('extract: unread bodies get BODY-MISSING, rows without cards too', [(section(md, 'Flags').match(/BODY-MISSING/g) || []).length, /^Exported functions lose their public signatures\nBug\n.*\n\nBODY-MISSING/.test(section(md, 'Bugs'))], [2, true]);
check('extract: unreadable findings file falls back to the page rows', /lose their snapshots\nBug\nslang-emit.cpp:2796[\s\S]*BODY-MISSING/.test(section(extract(fx.pages[14874].text, 'not json'), 'Bugs')), true);

console.log(`\n${bad} failing`);
process.exit(bad ? 1 : 0);
