// WG Shield Arm64 - WebUI check (node, no browser): a tunnel row rendered for
// a name with quotes keeps the name out of its handler code.
//   node tests/webui_rows.js webroot/index.html
// With the output of `ctl.sh files` and the file names in it, the page's own
// parser (parseKV + fileRow) is checked on it as well:
//   node tests/webui_rows.js webroot/index.html FILES_OUTPUT NAME...
// The outside-link check reads every page next to index.html (help.html too).
// Prints one "ok"/"FAIL" line per check; exit 1 on a failure.
const fs = require('fs'), path = require('path'), vm = require('vm');
const html = fs.readFileSync(process.argv[2], 'utf8');
const js = html.slice(html.indexOf('<script>') + 8, html.lastIndexOf('</script>'));
// the page script runs against a do-nothing DOM; only its functions are used
const stub = new Proxy(function () {}, { get: (t, k) => k === Symbol.toPrimitive ? () => '' : stub, apply: () => stub, construct: () => stub, set: () => true });
const ctx = { document: stub, window: stub, localStorage: stub, navigator: stub, location: stub, setInterval: () => 0, setTimeout: () => 0, performance: { now: () => 0 }, console };
vm.createContext(ctx);
vm.runInContext(js, ctx);
const dec = s => s.replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
let fail = 0;
const check = (d, ok) => { console.log((ok ? '  ok   ' : '  FAIL ') + d); if (!ok) fail++; };
const name = `it's "x" <b>&`;
const st = { active: name, state: 'up', handshake_age: '5', awg_kernel: '1' };
for (const fav of [false, true]) {
  const row = vm.runInContext('tunRow', ctx)({ name, ep: '203.0.113.1:51820', addr: '10.2.0.2/32', valid: '1', v6: '0', type: 'wireguard', fav, cc: '' }, st, false);
  const els = [...row.matchAll(/<(button|input)\b([^>]*)>/g)].map(m => Object.fromEntries([...m[2].matchAll(/([a-z-]+)="([^"]*)"/g)].map(a => [a[1], dec(a[2])])));
  const h = els.filter(e => e.onclick || e.onchange);
  check(`fav=${fav}: three handlers`, h.length === 3);
  check(`fav=${fav}: no handler contains the name`, h.every(e => { const c = e.onclick || e.onchange; return !c.includes("it's") && !c.includes('"x"'); }));
  check(`fav=${fav}: the name reaches each handler whole`, h.every(e => e['data-n'] === name));
  check(`fav=${fav}: handler code is valid JS`, h.every(e => { try { new Function(e.onclick || e.onchange); return true; } catch (x) { return false; } }));
}
// outside sites: never loaded in this WebView, which carries the root bridge -
// no link to one (any quoting), no new window, no script navigation, on any page
const dir = path.dirname(process.argv[2]), far = '(?:https?:)?//';
const nav = [
  new RegExp(`<a\\b[^>]*\\bhref\\s*=\\s*["']?${far}`, 'i'),
  new RegExp('\\btarget\\s*=\\s*["\']?_blank', 'i'),
  new RegExp(`\\blocation(?:\\.href)?\\s*=\\s*["'\`]${far}`, 'i'),
  new RegExp(`\\blocation\\.(?:assign|replace)\\s*\\(\\s*["'\`]${far}`, 'i'),
  new RegExp(`\\bwindow\\.open\\s*\\(\\s*["'\`]${far}`, 'i'),
];
for (const f of fs.readdirSync(dir).filter(n => /\.html?$/i.test(n)).sort()) {
  const t = fs.readFileSync(path.join(dir, f), 'utf8');
  check(`${f}: no link or script navigates the WebUI to an outside site`, !nav.some(r => r.test(t)));
}
// the manager's description line and Action button (sh/common.sh reason_words)
// say the error reasons in the WebUI's words: the same tokens, the same words,
// besides them only the down and paused reasons
{
  const sh = fs.readFileSync(path.join(dir, '..', 'sh', 'common.sh'), 'utf8');
  const body = (sh.match(/\nreason_words\(\) \{\n([\s\S]*?)\n\}\n/) || [, ''])[1];
  const words = Object.fromEntries([...body.matchAll(/^\s+([a-z0-9_]+)\) printf '%s\\n' '([^']*)' ;;$/gm)].map(m => [m[1], m[2]]));
  const R = vm.runInContext('REASON', ctx), downPaused = ['no_handshake', 'no_answer', 'no_network', 'android_vpn'];
  check('sh reason words: every WebUI error reason, in the same words', Object.keys(R).length > 0 && Object.keys(R).every(k => words[k] === R[k]));
  check('sh reason words: no tokens besides the WebUI error reasons and the down/paused reasons', Object.keys(words).sort().join() === [...Object.keys(R), ...downPaused].sort().join());
  check('sh reason words: trusted_wifi (off on a trusted Wi-Fi) in both lists, the same words', words.trusted_wifi === 'on a trusted Wi-Fi' && R.trusted_wifi === words.trusted_wifi);
  check('sh reason words: invalid_tunnel keeps what is wrong after the WebUI\'s words', body.includes(`"invalid_tunnel: "*) printf '%s\\n' "${vm.runInContext('reasonText', ctx)('invalid_tunnel: ')}\${1#invalid_tunnel: }"`));
}
if (process.argv[3]) {
  const want = process.argv.slice(4).sort();
  const r = vm.runInContext('parseKV', ctx)(fs.readFileSync(process.argv[3], 'utf8'));
  const rows = r.file.map(l => vm.runInContext('fileRow', ctx)(l));
  const got = rows.map(x => x.name).sort();
  check(`files: names whole (${JSON.stringify(got)})`, JSON.stringify(got) === JSON.stringify(want));
  check('files: size, time and count are numbers', rows.length > 0 && rows.every(x => /^\d+$/.test(x.size) && /^\d+$/.test(x.mtime) && /^\d+$/.test(x.n)));
}
// the button an action marks as working is the one tapped for it: a tap on a
// switch or the select (no button) after a tab must not mark that tab (its
// .working takes its pointer events for the whole action)
{
  const L = {};
  const el = () => { const c = new Set(); return { c, classList: { add: x => c.add(x), remove: x => c.delete(x), contains: x => c.has(x), toggle() {} } }; };
  const tab = el(), any = el();
  const doc = { addEventListener: (t, f) => { (L[t] = L[t] || []).push(f); }, getElementById: () => any, body: { contains: () => true, classList: any.classList }, querySelector: () => stub, querySelectorAll: () => [] };
  const c2 = { document: doc, window: {}, localStorage: stub, navigator: stub, location: stub, setInterval: () => 0, setTimeout: () => 0, performance: { now: () => 0 }, console, ksu: { exec: () => '' }, atob: s => Buffer.from(s, 'base64').toString('binary'), TextDecoder };
  vm.createContext(c2);
  vm.runInContext(js, c2);
  const down = b => (L.pointerdown || []).forEach(f => f({ target: { closest: s => s === 'button' ? b : null } }));
  down(tab);
  down(null);
  vm.runInContext('ctl', c2)('set killswitch 1').catch(() => {});
  check('a switch tapped after a tab: the tab is not marked working', (L.pointerdown || []).length > 0 && !tab.c.has('working'));
  down(tab);
  vm.runInContext('ctl', c2)('set killswitch 0').catch(() => {});
  check('a button tapped for an action is marked working', tab.c.has('working'));
}
// openExt: the outside site goes to the browser through am start; when that
// fails (no root bridge, an exception, a non-zero exit, am's "Error:" line)
// the page says so (toast), in both forms of ksu.exec. Async: every check
// below must have run before the exit, else that is a failure too.
let asyncDone = false;
process.on('exit', () => { if (!asyncDone) { console.log('  FAIL the openExt checks did not finish'); process.exitCode = 1; } });
(async () => {
  const oe = vm.runInContext('typeof openExt === "function" ? openExt : null', ctx);
  check('openExt exists', !!oe);
  if (!oe) return;
  const toasts = [];
  ctx.toast = (m, t, ms) => { toasts.push([String(m), t, ms]); };
  // the hook sees the page's own toasts (Backup with no tunnels always toasts)
  await vm.runInContext('doBackup', ctx)(null);
  check('the toast hook sees the page\'s toasts', toasts.length === 1 && toasts[0][1] === 'err');
  ctx.window = {};                       // callbackExec keeps its callback here
  let cmd = null, ans = null;
  // ans: [errno, stdout, stderr] for the callback form; for the legacy one a
  // string, or [stdout, stderr]: that form hands back stdout only, so am's
  // stderr comes back only when the command sends it there (2>&1)
  ctx.ksu = { exec: (c, o, cb) => {
    cmd = c;
    if (ans instanceof Error) throw ans;
    if (cb) { Promise.resolve().then(() => ctx.window[cb](...ans)); return; }
    return Array.isArray(ans) ? ans[0] + (/ 2>&1$/.test(c) ? ans[1] : '') : ans;
  } };
  const run = async (url, a, mode) => {
    vm.runInContext(`EXEC_MODE = ${JSON.stringify(mode || 'callback')}`, ctx);
    cmd = null; ans = a; toasts.length = 0;
    let r, threw = false;
    try { r = await oe(url); } catch (e) { threw = true; }
    return { cmd, r, threw, err: toasts.filter(t => t[1] === 'err').map(t => t[0]) };
  };
  const ok = 'Starting: Intent { act=android.intent.action.VIEW dat=https://www.example.org/... }\n';
  const nf = 'Error: Activity not started, unable to resolve Intent { act=android.intent.action.VIEW }\n';
  let x = await run('https://www.example.org/', [0, ok, '']);
  check('an outside site opens in the browser (am start VIEW)', /^am start -a android\.intent\.action\.VIEW -d 'https:\/\/www\.example\.org\/' 2>&1$/.test(x.cmd) && x.err.length === 0);
  x = await run("https://x.example.org/'; reboot; '", [0, ok, '']);
  check('a URL with a quote is refused', x.cmd === null);
  x = await run('javascript:alert(1)', [0, ok, '']);
  check('a URL that is not https is refused', x.cmd === null);
  x = await run('https://www.example.org/', [1, '', 'Exception occurred while executing: ...\n']);
  check('am start ends non-zero: an error toast', x.err.length === 1 && !x.threw);
  x = await run('https://www.example.org/', [0, nf, '']);
  check('am start prints "Error: Activity not started": an error toast naming it', x.err.length === 1 && /Activity not started/.test(x.err[0]));
  x = await run('https://www.example.org/', new Error('bridge gone'));
  check('ksu.exec throws: an error toast, no exception out of openExt', x.err.length === 1 && !x.threw);
  x = await run('https://www.example.org/', ['', nf], 'legacy');
  check('legacy form, "Error:" on stderr: an error toast', x.err.length === 1 && /Activity not started/.test(x.err[0]));
  x = await run('https://www.example.org/', [ok, ''], 'legacy');
  check('legacy form, the browser opens: no toast', x.cmd !== null && x.err.length === 0);
  delete ctx.ksu;
  x = await run('https://www.example.org/', [0, ok, '']);
  check('no root bridge: an error toast', x.err.length === 1 && !x.threw);
  // ctl: a command whose exec fails (an exception, no answer in time) is
  // reported for an action; poll keeps its banner, no toast every 4 s
  const ctl = vm.runInContext('ctl', ctx);
  const ctlRun = async (args, exec) => {
    vm.runInContext('EXEC_MODE = "legacy"', ctx);
    ctx.ksu = { exec }; toasts.length = 0;
    let threw = false;
    try { await ctl(args); } catch (e) { threw = true; }
    return { threw, err: toasts.filter(t => t[1] === 'err').map(t => t[0]) };
  };
  x = await ctlRun('backup', () => { throw new Error('bridge gone'); });
  check('an action whose command fails to run: an error toast', x.threw && x.err.length === 1 && /bridge gone/.test(x.err[0]));
  x = await ctlRun('poll', () => { throw new Error('bridge gone'); });
  check('poll whose command fails to run: no toast (the banner says it)', x.threw && x.err.length === 0);
  x = await ctlRun('backup', () => 'b2s9MQ==');
  check('an action that runs: no toast from ctl', !x.threw && x.err.length === 0);
  delete ctx.ksu;
  // no answer in time (callback form, the timer fires): openExt stays quiet
  // (the browser took the screen), an action says the module gave no answer
  const st0 = ctx.setTimeout;
  ctx.setTimeout = f => { Promise.resolve().then(f); return 0; };
  vm.runInContext('EXEC_MODE = "callback"', ctx);
  ctx.ksu = { exec: (c) => { cmd = c; } };
  toasts.length = 0; cmd = null;
  const oeR = await oe('https://www.example.org/');
  check('openExt, no answer in time: no toast', cmd !== null && oeR === true && toasts.length === 0);
  toasts.length = 0;
  let toThrew = false;
  try { await ctl('backup'); } catch (e) { toThrew = true; }
  check('an action, no answer in time: an error toast', toThrew && toasts.filter(t => t[1] === 'err' && /timeout/.test(t[0])).length === 1);
  ctx.setTimeout = st0; delete ctx.ksu;
  // the Tunnels tab's lists: a read that fails shows their error line instead
  // of "Looking for ..." for good, and nothing is rejected (showTab does not wait)
  const els = {}, doc = ctx.document;
  ctx.document = { getElementById: id => els[id] || (els[id] = { innerHTML: '', textContent: '', disabled: false }) };
  for (const [fn, id, txt] of [['loadFiles', 'file-body', 'Could not read Download'], ['loadBackup', 'bk-body', 'Could not read the backup folder']]) {
    vm.runInContext('EXEC_MODE = "legacy"', ctx);
    ctx.ksu = { exec: () => { throw new Error('bridge gone'); } };
    let threw = false;
    try { await vm.runInContext(fn, ctx)(); } catch (e) { threw = true; }
    check(`${fn}: a read that fails shows "${txt}", no rejection`, !threw && (els[id] || {}).innerHTML.includes(txt));
  }
  // Check (exit address): a command that gets no answer ends "Asking..." with a message
  vm.runInContext('EXEC_MODE = "legacy"', ctx);
  ctx.ksu = { exec: () => { throw new Error('bridge gone'); } };
  let exThrew = false;
  try { await vm.runInContext('checkExit', ctx)(); } catch (e) { exThrew = true; }
  check('checkExit: no answer ends "Asking..." with a message, no rejection', !exThrew && /no answer/i.test((els['exit-sub'] || {}).textContent || '') && !/Asking/.test(els['exit-sub'].textContent));
  // Log: Clear succeeds, the reload of the lines that follows gets no answer:
  // the page says the log was cleared, the old lines are gone, nothing rejected
  {
    const ctlL = ctx.ctl, ct0 = ctx.clearTimeout;
    ctx.clearTimeout = () => {};
    ctx.ctl = async (args) => { if (args === 'log clear') return 'ok=1\n'; if (/^log \d/.test(args)) throw new Error('exec timeout'); return ''; };
    vm.runInContext('LOGTXT = "2026-01-01 10:00:00 [INFO] old line example"; drawLog()', ctx);
    const had = /old line example/.test(els['log-body'].innerHTML);
    toasts.length = 0;
    let lThrew = false;
    try { await vm.runInContext('clearLog', ctx)({ classList: { contains: () => true, remove: () => {} }, textContent: '' }); } catch (e) { lThrew = true; }
    check('Log: Clear done, the reload gets no answer: "Log cleared", old lines gone, no rejection', had && !lThrew && toasts.some(t => t[1] === 'ok' && /Log cleared/.test(t[0])) && !/old line example/.test(els['log-body'].innerHTML));
    ctx.ctl = ctlL; ctx.clearTimeout = ct0;
  }
  // Settings: Google Pay around the tunnel is on by default - a status without
  // the gpay key (none written yet) shows it on, only gpay=0 shows it off
  const sEls = {};
  ctx.document = { getElementById: id => sEls[id] || (sEls[id] = { classList: { contains: () => false, toggle: () => {} }, checked: null, value: '', textContent: '', className: '' }), querySelectorAll: () => [], activeElement: null };
  const gp = s => { vm.runInContext('renderSettings', ctx)(s); return sEls['cb-gp'].checked; };
  check('settings: Google Pay box on without a gpay key, on with gpay=1, off with gpay=0', [gp({}), gp({ gpay: '1' }), gp({ gpay: '0' })].join() === 'true,true,false');
  // Settings: trusted Wi-Fi - poll gives each name as the hex of its bytes
  // (tw=); the list shows them as text, escaped; Add and Remove hand ctl the
  // exact name as one shell word (sh reads it back the same)
  {
    const cp = require('child_process');
    const hex = s => Buffer.from(s, 'utf8').toString('hex');
    const shWord = w => { try { return cp.execFileSync('sh', ['-c', 'set -- ' + w + '; printf %s "$1"'], { stdio: ['ignore', 'pipe', 'ignore'] }).toString(); } catch (e) { return null; } };
    const names = [`a'b"c$d\`e;f g`, 'Café ☕ <b>&', 'two\nlines', 'k=v'];
    const kv = vm.runInContext('parseKV', ctx)('ok=1\n' + names.map(n => 'tw=' + hex(n)).join('\n') + '\n');
    check('trusted Wi-Fi: poll\'s tw= lines all kept', kv.tw.length === names.length);
    vm.runInContext('typeof _twSig === "undefined" || (_twSig = null)', ctx);
    vm.runInContext('renderSettings', ctx)({ ...kv, state: 'up' });
    const list = (sEls['tw-list'] || {}).innerHTML || '';
    check('trusted Wi-Fi list: each name as text, escaped, a newline as a line break', list.includes('a&#39;b&quot;c$d`e;f g') && list.includes('Café ☕ &lt;b&gt;&amp;') && list.includes('two<br>lines') && list.includes('k=v') && !list.includes('<b>&'));
    check('trusted Wi-Fi list: the remove buttons carry only an index (data-i), no name in handler code', [...list.matchAll(/data-i="([^"]*)" onclick="([^"]*)"/g)].map(m => m[1] + ' ' + m[2]).join('|') === names.map((n, i) => `${i} delTrusted(this, +this.dataset.i)`).join('|'));
    const fn = n => vm.runInContext(`typeof ${n} === 'function' ? ${n} : async () => {}`, ctx);
    const ctlW = ctx.ctl, pollW = ctx.poll, ctW = ctx.clearTimeout, calls = [];
    ctx.clearTimeout = () => {};
    ctx.ctl = async a => { calls.push(a); return 'ok=1\n'; }; ctx.poll = async () => {};
    for (const n of names) {
      calls.length = 0; ctx.document.getElementById('tw-name').value = n;
      await fn('addTrusted')({});
      check(`trusted Wi-Fi Add ${JSON.stringify(n)}: ctl trust add gets it as one word, whole`, calls.length === 1 && calls[0].startsWith('trust add ') && shWord(calls[0].slice(10)) === n);
    }
    const b = { c: new Set(), textContent: '✕' };
    b.classList = { contains: x => b.c.has(x), add: x => b.c.add(x), remove: x => b.c.delete(x) };
    for (let i = 0; i < names.length; i++) {
      calls.length = 0;
      await fn('delTrusted')(b, i);
      const first = calls.length;
      await fn('delTrusted')(b, i);
      check(`trusted Wi-Fi Remove ${JSON.stringify(names[i])}: asks first, then ctl trust del gets it whole`, first === 0 && calls.length === 1 && calls[0].startsWith('trust del ') && shWord(calls[0].slice(10)) === names[i]);
    }
    ctx.ctl = ctlW; ctx.poll = pollW; ctx.clearTimeout = ctW;
    // a name that is no UTF-8 (tw=fffe: the bytes ff fe, added with ctl):
    // shown as its hex, the rest of the list as text
    vm.runInContext('typeof _twSig === "undefined" || (_twSig = null)', ctx);
    let hx = '';
    try { vm.runInContext('renderSettings', ctx)({ ...vm.runInContext('parseKV', ctx)('ok=1\ntw=fffe\ntw=' + hex('k=v') + '\n'), state: 'up' }); hx = (sEls['tw-list'] || {}).innerHTML || ''; } catch (e) { hx = ''; }
    check('trusted Wi-Fi list: a name that is no UTF-8 shown as its hex, the others as text', hx.includes('<b>fffe</b>') && hx.includes('<b>k=v</b>'));
    // on the trusted Wi-Fi the note names it
    vm.runInContext('renderSettings', ctx)({ ...vm.runInContext('parseKV', ctx)('ok=1\ntw=' + hex('Home Net') + '\n'), state: 'paused', reason: 'trusted_wifi', trusted_wifi: 'Home Net' });
    check('trusted Wi-Fi note: on the trusted Wi-Fi it names it', ((sEls['tw-note'] || {}).textContent || '').includes('Home Net'));
    // Add and Remove after ctl answers: an empty field sends nothing; a saved
    // name empties the field, a refused one stays; each answer in a toast,
    // the phone on the added Wi-Fi said so
    const toasts = [], toastW = ctx.toast;
    let ans = 'ok=1\n';
    ctx.toast = (m, k) => toasts.push((k || '') + ':' + m);
    ctx.clearTimeout = () => {}; ctx.poll = async () => {};
    ctx.ctl = async a => { calls.push(a); return ans; };
    const fld = ctx.document.getElementById('tw-name');
    const add = async (v, a) => { calls.length = 0; toasts.length = 0; fld.value = v; ans = a; await fn('addTrusted')({}); return [calls.length, fld.value, toasts.join('|')]; };
    let r = await add('', 'ok=1\n');
    check('trusted Wi-Fi Add, empty field: no ctl call, an error toast', r[0] === 0 && r[2].startsWith('err:'));
    r = await add('Home Net', 'ok=1\nreason=trusted_wifi\n');
    check('trusted Wi-Fi Add, saved while on it: field emptied, the toast says the tunnel is off', r[0] === 1 && r[1] === '' && r[2].startsWith('ok:Home Net') && r[2].includes('the tunnel is off'));
    r = await add('Home Net', 'ok=1\n');
    check('trusted Wi-Fi Add, saved elsewhere: field emptied, no "tunnel is off"', r[0] === 1 && r[1] === '' && r[2].startsWith('ok:Home Net') && !r[2].includes('tunnel is off'));
    r = await add('Home Net', 'ok=0\nerror=busy - try again\n');
    check('trusted Wi-Fi Add, refused: the name stays in the field, the error in the toast', r[0] === 1 && r[1] === 'Home Net' && r[2] === 'err:busy - try again');
    const rb = { c: new Set(), textContent: '✕' };
    rb.classList = { contains: x => rb.c.has(x), add: x => rb.c.add(x), remove: x => rb.c.delete(x) };
    const del = async a => { toasts.length = 0; ans = a; await fn('delTrusted')(rb, 0); await fn('delTrusted')(rb, 0); return toasts.join('|'); };
    check('trusted Wi-Fi Remove: done and refused each in a toast', (await del('ok=1\n')) === 'ok:Home Net: no longer trusted' && (await del('ok=0\nerror=busy - try again\n')) === 'err:busy - try again');
    ctx.toast = toastW; ctx.ctl = ctlW; ctx.poll = pollW; ctx.clearTimeout = ctW;
  }
  // the banner (an error's reason, a recovery step) and the toast show a long
  // message whole: every style rule of theirs wraps, none cuts it to one line
  const css = html.slice(html.indexOf('<style>'), html.indexOf('</style>'));
  const rules = sel => [...css.matchAll(/([^{}]+)\{([^}]*)\}/g)].filter(m => m[1].split(',').some(s => ((s.trim() + ' ').match(/^[#.]?[\w-]+/) || [''])[0] === sel)).map(m => m[2]);
  // (white-space: pre and text-wrap: nowrap keep one line too; pre-wrap and pre-line wrap)
  const cut = d => /white-space:\s*(nowrap|pre)(?![\w-])|text-wrap(-mode)?:\s*nowrap|text-overflow:\s*ellipsis/.test(d);
  const wraps = sel => { const r = rules(sel); return r.length > 0 && !r.some(cut) && r.some(d => /overflow-wrap:\s*anywhere/.test(d)); };
  check('banner and toast: a long message wraps, never cut to one line', wraps('#banner') && wraps('.toast'));
  // speed test: the page waits for `ctl test` as long as its box can take -
  // per tunnel of the box (every type, as speed.sh test_in_box counts them)
  const ctl0 = ctx.ctl, tc = [];
  ctx.ctl = async (args, ms) => { tc.push([args, ms]); return /^test /.test(args) ? 'ok=1\naddresses=1\ntunnels=1\n' : ''; };
  const trow = (n, cc, ty) => Array.from({ length: n }, (_, i) => `wg-${cc}-${i + 1}|203.0.113.${i + 1}:51820|10.2.0.2/32|1|0|${ty}|0`);
  for (const [n, want] of [[2, 300000], [40, 60000 + 60000 * 40]]) {
    const t = trow(n / 2, 'BG', 'wireguard').concat(trow(n / 2, 'BG', 'amneziawg').map(l => l.replace('wg-BG-', 'awg-BG-')), trow(5, 'NL', 'wireguard'));
    vm.runInContext(`TUN_SEL = "BG"; TUN_FILT = "wireguard"; ST = ${JSON.stringify({ t })}`, ctx);
    tc.length = 0;
    let tThrew = false;
    try { await vm.runInContext('runTest', ctx)({ disabled: false, textContent: '' }); } catch (e) { tThrew = true; }
    const c = tc.find(x => /^test /.test(x[0]));
    check(`speed test of a box of ${n} tunnels (both types): the page waits ${want / 1000} s for it`, !tThrew && !!c && c[0] === "test 'BG'" && c[1] === want);
  }
  ctx.ctl = ctl0;
  // Copy report without navigator.clipboard: the page says "Report copied"
  // only when the copy worked (execCommand returns false when it did not)
  const nav0 = ctx.navigator;
  ctx.navigator = {};
  for (const [res, want] of [[false, 'err'], [true, 'ok']]) {
    ctx.document = { getElementById: () => ({ textContent: 'report' }), createElement: () => ({ select() {}, remove() {} }), body: { appendChild() {} }, execCommand: () => res };
    toasts.length = 0;
    vm.runInContext('copyDiag', ctx)();
    check(`Copy report, the copy ${res ? 'works: "Report copied"' : 'fails: an error toast, not "Report copied"'}`, toasts.length === 1 && toasts[0][1] === want && /Report copied/.test(toasts[0][0]) === res);
  }
  ctx.navigator = nav0;
  // the error banner says what is wrong in words, also for a tunnel file that
  // is no longer valid (reason invalid_tunnel: <why>, the why from the file)
  ctx.document = { getElementById: id => els[id] || (els[id] = { innerHTML: '', textContent: '' }) };
  for (const [reason, want] of [['tunnel_missing', 'Error - direct connection: the tunnel file is missing'], ['invalid_tunnel: Endpoint has no host <b>x</b>', 'Error - direct connection: the tunnel file is invalid: Endpoint has no host &lt;b&gt;x&lt;/b&gt;']]) {
    vm.runInContext('renderBanner', ctx)({ watchdog: 'running', state: 'error', reason, killswitch: '0', tunnel: 'wg-X' });
    const b = (els.banner || {}).innerHTML || '';
    check(`error banner, reason ${reason.split(':')[0]}: in words, the file's text escaped`, b.endsWith(want) && !b.includes('invalid_tunnel'));
  }
  // on a trusted Wi-Fi (state paused, reason trusted_wifi): the banner names
  // the Wi-Fi, escaped, and says the connection is direct - not "another VPN"
  vm.runInContext('renderBanner', ctx)({ watchdog: 'running', state: 'paused', reason: 'trusted_wifi', trusted_wifi: 'Home <b>&', killswitch: '1', tunnel: 'wg-X' });
  check('banner, trusted Wi-Fi: its name escaped, direct, back on other networks', ((els.banner || {}).innerHTML || '').endsWith('Off on trusted Wi-Fi Home &lt;b&gt;&amp; · direct connection - the tunnel starts on other networks'));
  // the route's tunnel node of a down tunnel names the status reason: it
  // handshakes but nothing answers through it (no_answer), no handshake, no network
  for (const [reason, want] of [['no_answer', 'no answer'], ['no_handshake', 'no handshake'], ['no_network', 'no network']]) {
    vm.runInContext('renderRoute', ctx)({ state: 'down', reason, killswitch: '1', tunnel: 'wg-X', endpoint: '203.0.113.1:51820' });
    check(`route, down (${reason}): the tunnel node says "${want}"`, (els['rn-tun2'] || {}).textContent === want);
  }
  // Import: the toast names the first skipped file and why (ctl prints
  // skipped=<file> reason=<why> per file, then the count skipped=N)
  {
    const ctlI = ctx.ctl;
    let impOut = '';
    ctx.ctl = async (args) => /^import /.test(args) ? impOut : '';
    vm.runInContext('FILES = ["export.zip"]', ctx);
    const imp = async (o) => { impOut = o; toasts.length = 0; let threw = false; try { await vm.runInContext('importFile', ctx)({ dataset: { i: '0' } }); } catch (e) { threw = true; } return threw ? ['threw'] : toasts.map(t => t[1] + ' ' + t[0] + (t[2] >= 8000 ? ' [8s+]' : '')); };
    let got = await imp('skipped=bad <b>1</b> reason=Endpoint has no host\nok=1\nimported=2\nskipped=1\nnote=delete the export\n');
    check('import, one file skipped: the toast names it and why, shown 8 s', got.length === 1 && got[0] === 'ok Imported 2, skipped 1 (bad <b>1</b>: Endpoint has no host) - delete the file now [8s+]');
    got = await imp('skipped=a reason=no PrivateKey\nskipped=b reason=no peer PublicKey\nok=0\nimported=0\nskipped=2\n');
    check('import, every file skipped: the first one and why, the rest in Log', got.length === 1 && got[0] === 'err Nothing imported: 2 skipped (a: no PrivateKey - all in Log) [8s+]');
    got = await imp('skipped=c reason=' + 'x'.repeat(300) + '\nok=0\nimported=0\nskipped=1\n');
    check('import, a long reason: cut short', got.length === 1 && got[0].length < 200 && got[0].startsWith('err Nothing imported: 1 skipped (c: xxx') && got[0].endsWith('…) [8s+]'));
    ctx.ctl = ctlI;
  }
  // switching a tunnel on: the toast gives the state's reason in words,
  // not the status token (error reasons as the banner has them)
  {
    const ctlT = ctx.ctl, pollT = ctx.poll;
    let upOut = '';
    ctx.ctl = async () => upOut; ctx.poll = async () => {};
    const sw = { classList: { add() {}, remove() {} } };
    const up = async (o) => { upOut = o; toasts.length = 0; await vm.runInContext('toggleTunnel', ctx)({ checked: true, closest: () => sw }, 'wg-X'); return toasts.map(t => t[1] + ' ' + t[0]); };
    for (const [out, want] of [
      ['ok=1\nstate=error\nreason=endpoint_needs_ipv6\n', 'err wg-X: error (the server address is IPv6 - this network has no IPv6, or IPv6 is off on this phone)'],
      ['ok=1\nstate=error\nreason=invalid_tunnel: Endpoint has no host\n', 'err wg-X: error (the tunnel file is invalid: Endpoint has no host)'],
      ['ok=1\nstate=down\nreason=no_handshake\n', 'err wg-X: down (no handshake)'],
      ['ok=1\nstate=up\n', 'ok wg-X connected'],
      ['ok=1\nstate=paused\nreason=trusted_wifi\ntrusted_wifi=Home Net\n', 'ok wg-X: off on trusted Wi-Fi Home Net - it starts on other networks'],
    ]) {
      const got = await up(out);
      check(`tunnel on, ${out.split('\n').slice(1, 3).join(' ')}: toast "${want.slice(0, 40)}…"`, got.length === 1 && got[0] === want);
    }
    ctx.ctl = ctlT; ctx.poll = pollT;
  }
  // the Backup card: a zip that is another one than was saved here (backupinfo
  // changed=1) is named so in the card's row, before the two taps on Restore
  {
    const ctlB = ctx.ctl, pollB = ctx.poll, ctB = ctx.clearTimeout, docB = ctx.document, calls = [], bEls = {};
    const words = /changed since it was saved here/i, text = s => s.replace(/<[^>]*>/g, '');
    const info = 'ok=1\nfile=/x/wg-shield-backup.zip\nexists=1\ntunnels=2\ncreated=1767225600\nfavorites=1\nsize=900\n';
    let ans = info;
    ctx.document = { getElementById: id => bEls[id] || (bEls[id] = { innerHTML: '', textContent: '', disabled: null }) };
    ctx.clearTimeout = () => {}; ctx.poll = async () => {};
    ctx.ctl = async a => { calls.push(a); return a === 'backupinfo' ? ans : 'ok=1\nimported=2\nskipped=0\nfavorites=1\n'; };
    const card = async a => { ans = a; bEls['bk-body'] = { innerHTML: '' }; await vm.runInContext('loadBackup', ctx)(); return bEls['bk-body'].innerHTML; };
    const plain = await card(info);
    check('Backup card, no changed line: tunnels, date, favorites and size, not a word about a change', /^<div class="row">/.test(plain) && /^2 tunnelssaved .+ · 1 favorite · 900 B$/.test(text(plain)) && !/chang/i.test(plain));
    const chg = await card(info + 'changed=1\n');
    check('Backup card, changed=1: its row says that the file was changed since it was saved here', /^<div class="row">/.test(chg) && words.test(text(chg)));
    check('Backup card, changed=1: tunnels, date, favorites and size are still there', text(chg).startsWith('2 tunnelssaved ') && text(chg).includes(' · 1 favorite · 900 B'));
    const rb = { c: new Set(), textContent: 'Restore' };
    rb.classList = { contains: x => rb.c.has(x), add: x => rb.c.add(x), remove: x => rb.c.delete(x) };
    calls.length = 0;
    await vm.runInContext('doRestore', ctx)(rb);
    const first = calls.length;
    await vm.runInContext('doRestore', ctx)(rb);
    check('Backup card, changed=1: Restore can be tapped, asks first, restores at the second tap', bEls['bk-rest'].disabled === false && first === 0 && calls[0] === 'restore');
    check('Backup card, saved again (no changed line): the words are gone', (await card(info)) === plain);
    check('Backup card, no backup: "No backup yet", not a word about a change', text(await card('ok=1\nfile=/x/wg-shield-backup.zip\nexists=0\n')) === 'No backup yet.' && bEls['bk-rest'].disabled === true);
    ctx.ctl = ctlB; ctx.poll = pollB; ctx.clearTimeout = ctB; ctx.document = docB;
  }
  ctx.document = doc; delete ctx.ksu;
})().catch(e => check(`openExt checks: no exception (${e && e.message})`, false))
  .finally(() => { asyncDone = true; process.exit(fail ? 1 : 0); });
