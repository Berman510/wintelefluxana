// Whole-page pictures of dashboards in a test Grafana that needs no login (tests/Invoke-CanvasCheck.ps1), with Microsoft
// Edge or Chrome over its own debugging port; nothing to install.
//   node canvas-shot.mjs <Grafana address> <width> <picture scale> <uid?query>=<file.png> ...
// Prints a line of JSON per dashboard: what was drawn, texts that do not fit their place, and errors of the page.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const [root, width, scale, ...jobs] = process.argv.slice(2);
const browsers = [process.env.WTF_TEST_BROWSER, 'C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe', 'C:/Program Files/Google/Chrome/Application/chrome.exe'];
const exe = browsers.find((b) => b && fs.existsSync(b));
if (!exe) throw new Error('No Edge or Chrome found (WTF_TEST_BROWSER names another one).');
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
// What a canvas shows: its texts, and those wider than their element.
const look = `(() => {
  const panel = [...document.querySelectorAll('.react-grid-item')];
  const texts = [...document.querySelectorAll('.react-grid-item span')].filter((e) => !e.children.length && e.textContent.trim());
  const cut = [];
  for (const e of texts) {
    let box = e; while (box && !(box.style && box.style.position === 'absolute')) box = box.parentElement;
    if (!box) continue;
    const range = document.createRange(); range.selectNodeContents(e);
    const t = range.getBoundingClientRect(), b = box.getBoundingClientRect();
    if (t.width > b.width + 1.5 || t.left < b.left - 1.5 || t.right > b.right + 1.5 || t.height > Math.max(b.height, 14) + 6) cut.push(e.textContent.trim() + ' (' + Math.round(t.width) + ' in ' + Math.round(b.width) + ')');
  }
  // What each element of the canvas shows, in the order of the dashboard's file.
  let one = texts.find((e) => e.textContent.trim() === 'System status'); while (one && !(one.style && one.style.position === 'absolute')) one = one.parentElement;
  const drawn = one ? [...one.parentElement.children].map((e) => e.textContent.trim()) : [];
  return { drawn, panels: panel.length, bottom: Math.max(0, ...panel.map((e) => e.getBoundingClientRect().bottom)), ready: document.body.innerText.includes('System status'),
    busy: !!document.querySelector('[aria-label="Panel loading bar"]') || /Loading plugin panel/.test(document.body.innerText), texts: texts.map((e) => e.textContent.trim()), cut };
})()`;

// Edge starts itself again under another process id, so ending the one started here leaves the browser running (and its memory
// in use). It is asked to close over its own port, and gone when that port no longer answers.
async function closeBrowser(browser, dir) {
  let port; try { port = fs.readFileSync(path.join(dir, 'DevToolsActivePort'), 'utf8').split('\n')[0]; } catch { /* it never started */ }
  const version = () => fetch(`http://127.0.0.1:${port}/json/version`).then((r) => r.json()).catch(() => null);
  const at = port && await version();
  if (at) {
    const ws = new WebSocket(at.webSocketDebuggerUrl); await new Promise((done) => { ws.onopen = done; ws.onerror = done; });
    ws.send(JSON.stringify({ id: 1, method: 'Browser.close' }));
    for (let i = 0; i < 40 && await version(); i++) await sleep(250);
    if (await version()) { console.error(`The test browser with the profile ${dir} is still running: end it.`); process.exitCode = 1; }
  }
  browser.kill();
  for (let i = 0; i < 20; i++) { try { fs.rmSync(dir, { recursive: true, force: true }); return; } catch { await sleep(250); } }
}

const next = [...jobs];
// Each browser one page at a time: a tab behind another is drawn slowly.
async function work() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wtf-canvas-shot-'));
  // Without these flags a page nobody can see is not drawn.
  const browser = spawn(exe, ['--headless=new', '--disable-gpu', '--no-first-run', '--disable-backgrounding-occluded-windows', '--disable-renderer-backgrounding',
    '--disable-features=CalculateNativeWinOcclusion', '--remote-debugging-port=0', `--user-data-dir=${dir}`, 'about:blank'], { stdio: 'ignore' });
  try {
    let port;
    for (let i = 0; i < 80 && !port; i++) { await sleep(250); try { port = fs.readFileSync(path.join(dir, 'DevToolsActivePort'), 'utf8').split('\n')[0]; } catch { /* not yet */ } }
    for (let job = next.shift(); job; job = next.shift()) {
      const at = job.lastIndexOf('='); const file = job.slice(at + 1); const page = job.slice(0, at);
      const tab = await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json();
      const ws = new WebSocket(tab.webSocketDebuggerUrl); await new Promise((done) => { ws.onopen = done; });
      let id = 0; const wait = new Map(); const errors = new Set(); let requests = 0; let bytes = 0;
      const cmd = (method, params = {}) => new Promise((done) => { wait.set(++id, done); ws.send(JSON.stringify({ id, method, params })); });
      ws.onmessage = (e) => {
        const m = JSON.parse(e.data);
        if (m.id) { const done = wait.get(m.id); wait.delete(m.id); if (typeof done === 'function') done(m.result ?? m.error); return; }
        if (m.method === 'Runtime.exceptionThrown') errors.add(`${m.params.exceptionDetails.exception?.description ?? m.params.exceptionDetails.text}`.slice(0, 200));
        if (m.method === 'Network.responseReceived' && m.params.response.url.includes('/api/ds/query')) requests++;
        if (m.method === 'Network.loadingFinished') bytes += m.params.encodedDataLength;
      };
      await cmd('Runtime.enable'); await cmd('Network.enable'); await cmd('Page.bringToFront');
      await cmd('Emulation.setDeviceMetricsOverride', { width: +width, height: 3200, deviceScaleFactor: +scale, mobile: false });
      const started = Date.now(); let ms = 0; let v = {};
      await cmd('Page.navigate', { url: `${root}/d/${page}` });
      for (let i = 0; i < 100; i++) {
        await sleep(300);
        v = (await cmd('Runtime.evaluate', { returnByValue: true, expression: look })).result?.value ?? {};
        if (v.ready && !v.busy) { if (ms) break; ms = Date.now() - started; await sleep(900); } else ms = 0;
      }
      if (v.ready) {
        const s = await cmd('Page.captureScreenshot', { format: 'png', clip: { x: 0, y: 0, width: +width, height: Math.ceil(v.bottom) + 12, scale: 1 } });
        fs.writeFileSync(file, Buffer.from(s.data, 'base64'));
      }
      console.log(JSON.stringify({ page, file, ready: !!v.ready, ms, height: Math.ceil(v.bottom ?? 0), requests, kilobytes: Math.round(bytes / 1024), texts: v.texts ?? [], drawn: v.drawn ?? [], cut: v.cut ?? [], errors: [...errors] }));
      ws.close(); await fetch(`http://127.0.0.1:${port}/json/close/${tab.id}`);
    }
  } finally {
    await closeBrowser(browser, dir);
  }
}
await Promise.all(Array.from({ length: Math.min(jobs.length, Math.max(2, Math.floor(os.cpus().length / 3))) }, work));
