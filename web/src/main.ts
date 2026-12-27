import './style.css';
import { Engine } from './engine';
import { Editor } from './editor';
import { icon, LOGO } from './icons';
import { DATABASES, GUIDED, MORE, dbFile } from './examples';
import { PlanView, badEstimates, countSteps, escapeHtml, num, qError, toSteps, type Step } from './planView';
import type { CatalogInfo, DatabaseName, SelectResult, StatementResult } from './types';

type Mode = 'slow' | 'fixed';

interface Outcome {
  results: StatementResult[];
  ms: number;
}

const $ = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T;

let engine: Engine;
let catalog: CatalogInfo | null = null;
let db: DatabaseName = 'northwind';
let guided = 0;
let mode: Mode | null = 'slow';
let current: Outcome | null = null;
/** SQL that the shown guided run executed; replayed on a fresh database before the
 * next query of your own, so the database matches the plan on screen. */
let pending: string | null = null;
const cache = new Map<number, Record<Mode, Outcome>>();

const editor = new Editor($('editor'), () => {
  const g = GUIDED[guided];
  const v = editor.value.trim();
  const m: Mode | null = v === g.slow.trim() ? 'slow' : v === g.fixed.trim() ? 'fixed' : null;
  if (m !== mode) {
    mode = m;
    renderMode();
    renderGuided();
  }
});

const plan = new PlanView($('plan'), {
  onSelect: (s) => renderInspector(s),
  onZoom: (k) => ($('zoom-level').textContent = `${Math.round(k * 100)}%`),
});

// ---------- static chrome ----------

$('brand').innerHTML = `${LOGO}<span>Rowtrace</span>`;
$('schema-btn').innerHTML = `${icon('table')}<span>Schema</span>`;
$('examples-btn').innerHTML = `${icon('book')}<span>Examples</span>${icon('chevronDown', 'chev')}`;
$('source').innerHTML = icon('github');
$('editor-title').innerHTML = `${icon('code')}<span>SQL editor</span>`;
$('copy').innerHTML = icon('copy');
$('run').innerHTML = `${icon('play')}<span>Run query</span><span class="kbd">Ctrl ↵</span>`;
$('plan-title').innerHTML = `${icon('plan')}<span>Query plan</span>`;
$('zoom-out').innerHTML = icon('minus');
$('zoom-in').innerHTML = icon('plus');
$('zoom-fit').innerHTML = icon('fit');
$('fullscreen').innerHTML = icon('expand');
$('drawer-close').innerHTML = icon('close');

// ---------- popovers ----------

const pops: [string, string][] = [
  ['db-btn', 'db-pop'],
  ['schema-btn', 'schema-pop'],
  ['examples-btn', 'examples-pop'],
];

function closePops(except?: string): void {
  for (const [b, p] of pops) {
    if (p === except) continue;
    $(p).hidden = true;
    $(b).setAttribute('aria-expanded', 'false');
  }
}

for (const [b, p] of pops) {
  $(b).addEventListener('click', (ev) => {
    ev.stopPropagation();
    const open = $(p).hidden;
    if (open && p === 'schema-pop') ensureState();
    closePops(p);
    $(p).hidden = !open;
    $(b).setAttribute('aria-expanded', String(open));
  });
  $(p).addEventListener('click', (ev) => ev.stopPropagation());
}
document.addEventListener('click', () => closePops());
document.addEventListener('keydown', (ev) => {
  if (ev.key === 'Escape') {
    closePops();
    $('drawer').hidden = true;
  }
});

function renderDbMenu(): void {
  $('db-btn').innerHTML = `${icon('database')}<span>${dbFile(db)}</span>${icon('chevronDown', 'chev')}`;
  $('db-pop').innerHTML =
    `<div class="pop-title">Demo database</div>` +
    DATABASES.map(
      (d) => `<button class="pop-item${d.name === db ? ' active' : ''}" data-db="${d.name}">
        <span class="pop-icon">${icon('database')}</span>
        <span class="pop-text"><b class="mono">${d.file}</b><small>${d.blurb}</small></span>
      </button>`,
    ).join('');
  $('db-pop')
    .querySelectorAll<HTMLButtonElement>('[data-db]')
    .forEach((b) =>
      b.addEventListener('click', () => {
        closePops();
        const next = b.dataset.db as DatabaseName;
        if (next === db) return;
        showGuided(GUIDED.findIndex((g) => g.db === next), 'slow');
      }),
    );
}

function renderExamplesMenu(): void {
  const guidedHtml = GUIDED.map(
    (g, i) => `<button class="pop-item${mode && i === guided ? ' active' : ''}" data-guided="${i}">
      <span class="pop-num mono">${String(i + 1).padStart(2, '0')}</span>
      <span class="pop-text"><b>${g.title}</b><small>${dbFile(g.db)}</small></span>
    </button>`,
  ).join('');
  const moreHtml = MORE.map(
    (q, i) => `<button class="pop-item compact" data-more="${i}">
      <span class="pop-text"><b>${escapeHtml(q.title)}</b><small>${dbFile(q.db)}</small></span>
    </button>`,
  ).join('');
  $('examples-pop').innerHTML = `<div class="pop-title">Guided examples</div>${guidedHtml}
    <div class="pop-title second">More queries</div><div class="pop-scroll">${moreHtml}</div>`;
  $('examples-pop')
    .querySelectorAll<HTMLButtonElement>('[data-guided]')
    .forEach((b) =>
      b.addEventListener('click', () => {
        closePops();
        showGuided(Number(b.dataset.guided), 'slow');
      }),
    );
  $('examples-pop')
    .querySelectorAll<HTMLButtonElement>('[data-more]')
    .forEach((b) =>
      b.addEventListener('click', () => {
        closePops();
        const q = MORE[Number(b.dataset.more)];
        if (q.db !== db) switchDb(q.db);
        editor.value = q.sql;
        mode = null;
        renderMode();
        renderGuided();
        renderExamplesMenu();
        run();
      }),
    );
}

function renderSchema(): void {
  if (!catalog) return;
  const tables = catalog.tables
    .map((t) => {
      const indexed = new Set(t.indexes.map((ix) => ix.column));
      const cols = t.columns
        .map((c) => (indexed.has(c.name) ? `<u title="indexed">${c.name}</u>` : c.name))
        .join(', ');
      const stale = t.analyzed && t.statsRows !== t.rows;
      const note = !t.analyzed
        ? '<span class="tag warn">no statistics</span>'
        : stale
          ? `<span class="tag warn" title="ANALYZE ${t.name} refreshes them">stats from ${num(t.statsRows)} rows</span>`
          : '';
      return `<div class="schema-table">
        <div class="schema-name">${icon('table')}<b class="mono">${t.name}</b>${note}<span class="rows">${num(t.rows)} rows</span></div>
        <div class="schema-cols mono">${cols}</div>
      </div>`;
    })
    .join('');
  $('schema-pop').innerHTML = `
    <div class="schema-head"><h3 class="mono">${dbFile(db)}</h3><button class="icon-btn" id="schema-close" aria-label="Close">${icon('close')}</button></div>
    <p class="schema-sub">Tables and columns. Underlined columns have an index.</p>
    ${tables}
    <div class="schema-foot"><button class="ghost" id="reload">${icon('reload')}<span>Reload fresh data</span></button></div>`;
  $('schema-close').addEventListener('click', () => closePops());
  $('reload').addEventListener('click', () => {
    loadDb(db);
    setStatus('ok', `Fresh ${dbFile(db)} loaded`);
  });
}

// ---------- engine ----------

function loadDb(name: DatabaseName): void {
  db = name;
  pending = null;
  catalog = engine.loadSample(name);
  renderDbMenu();
  renderSchema();
}

function switchDb(name: DatabaseName): void {
  if (name !== db) loadDb(name);
}

function ensureState(): void {
  if (pending === null) return;
  const sql = pending;
  loadDb(db);
  engine.exec(sql);
  refreshCatalog();
}

function refreshCatalog(): void {
  catalog = engine.catalog();
  renderSchema();
}

/** Runs on a fresh copy of the database, so the numbers don't depend on what ran before. */
function runFresh(sql: string): Outcome {
  loadDb(db);
  return engine.exec(sql);
}

function outcomes(i: number): Record<Mode, Outcome> {
  let o = cache.get(i);
  if (!o) {
    o = { slow: runFresh(GUIDED[i].slow), fixed: runFresh(GUIDED[i].fixed) };
    cache.set(i, o);
  }
  return o;
}

function lastSelect(o: Outcome): SelectResult | null {
  for (let i = o.results.length - 1; i >= 0; i--) {
    const r = o.results[i];
    if (r.kind === 'select') return r;
  }
  return null;
}

function totalWork(o: Outcome): number {
  return lastSelect(o)?.totalWork ?? 0;
}

// ---------- guided examples ----------

function showGuided(i: number, m: Mode): void {
  guided = (i + GUIDED.length) % GUIDED.length;
  mode = m;
  const g = GUIDED[guided];
  switchDb(g.db);
  editor.value = g[m];
  const o = outcomes(guided);
  pending = g[m];
  show(o[m]);
  renderMode();
  renderGuided();
  renderExamplesMenu();
}

function renderMode(): void {
  $('mode')
    .querySelectorAll<HTMLButtonElement>('button')
    .forEach((b) => {
      const on = b.dataset.mode === mode;
      b.classList.toggle('on', on);
      b.setAttribute('aria-selected', String(on));
    });
}

function renderGuided(): void {
  const g = GUIDED[guided];
  const o = cache.get(guided);
  const slow = o ? totalWork(o.slow) : 0;
  const fixed = o ? totalWork(o.fixed) : 0;
  const max = Math.max(slow, fixed, 1);
  const fewer = slow > 0 ? ((slow - fixed) / slow) * 100 : 0;
  const text =
    mode === 'slow'
      ? g.slowText
      : mode === 'fixed'
        ? g.fixedText
        : 'You\u2019re running your own query now. Pick Slow or Fixed above the plan to go back to this example.';
  const bar = (label: string, v: number, m: Mode) =>
    `<div class="bar-row ${m}${mode === m ? ' current' : ''}">
      <span>${label}</span>
      <div class="track"><div class="fill" style="width:${((v / max) * 100).toFixed(1)}%"></div></div>
      <b class="mono">${num(v)}</b>
    </div>`;
  $('guided').innerHTML = `
    <div class="guided-head">
      <span class="guided-label">${icon('book')}Guided example</span>
      <span class="pager"><span>${guided + 1} of ${GUIDED.length}</span>
        <button class="icon-btn" id="prev" aria-label="Previous example">${icon('chevronLeft')}</button>
        <button class="icon-btn" id="next" aria-label="Next example">${icon('chevronRight')}</button>
      </span>
    </div>
    <h3>${g.title}</h3>
    <p>${text}</p>
    <div class="touches">
      <div class="touches-head">
        <span>Row touches <span class="tip" tabindex="0" aria-label="About row touches">${icon('info')}<span class="tip-text">Every row read, pair compared, row hashed or probed, and sort comparison while the query ran. A row fetched through an index counts 4, like a random page read.</span></span></span>
        <span class="fewer">${icon('arrowDown')}${fewer.toFixed(1)}% fewer</span>
      </div>
      ${bar('Slow', slow, 'slow')}
      ${bar('Fixed', fixed, 'fixed')}
    </div>`;
  $('prev').addEventListener('click', () => showGuided(guided - 1, 'slow'));
  $('next').addEventListener('click', () => showGuided(guided + 1, 'slow'));
}

$('mode')
  .querySelectorAll<HTMLButtonElement>('button')
  .forEach((b) => b.addEventListener('click', () => showGuided(guided, b.dataset.mode as Mode)));

// ---------- running ----------

function setStatus(kind: 'ok' | 'error' | 'warn' | 'plain', text: string, clickable = false): void {
  const s = $<HTMLButtonElement>('status');
  const ic = kind === 'ok' ? icon('check') : kind === 'error' ? icon('error') : kind === 'warn' ? icon('alert') : '';
  s.className = `status ${kind}${clickable ? ' link' : ''}`;
  s.disabled = !clickable;
  s.innerHTML = `${ic}<span>${escapeHtml(text)}</span>`;
}

function run(): void {
  const sql = editor.value;
  if (!sql.trim()) return;
  if (mode) {
    // A guided query: show the cached run, which used a fresh database.
    show(outcomes(guided)[mode]);
    pending = GUIDED[guided][mode];
    return;
  }
  ensureState();
  const out = engine.exec(sql);
  refreshCatalog();
  show(out);
}

function show(o: Outcome): void {
  current = o;
  $('drawer').hidden = true;
  renderInspector(null);
  const err = o.results.find((r) => r.kind === 'error');
  const sel = lastSelect(o);
  if (sel) {
    const steps = toSteps(sel.plan, indexColumn);
    plan.render(steps, sel.executed);
    const n = countSteps(steps);
    $('steps').textContent = `${n} ${n === 1 ? 'step' : 'steps'}`;
    renderEstimates(steps, sel);
  } else {
    plan.clear();
    $('steps').textContent = '';
    $('estimates').innerHTML = '';
  }
  $('empty').hidden = !!sel;
  $('empty').textContent = err ? 'No plan to show: the script stopped at an error.' : 'No SELECT in this script, so there is no plan to show.';
  if (err && err.kind === 'error') {
    setStatus('error', `${err.message}`, true);
  } else if (sel && sel.stopped) {
    setStatus('warn', `Stopped at ${num(sel.workBudget)} row touches`, true);
  } else if (sel && !sel.executed) {
    setStatus('plain', 'Plan only, not run');
  } else if (sel) {
    setStatus('ok', `${num(sel.rowCount)} ${sel.rowCount === 1 ? 'row' : 'rows'} returned`, true);
  } else {
    const last = o.results[o.results.length - 1];
    setStatus('ok', last && last.kind === 'ok' ? last.message : 'Done', o.results.length > 0);
  }
}

function indexColumn(name: string): string {
  for (const t of catalog?.tables ?? []) for (const ix of t.indexes) if (ix.name === name) return ix.column;
  return '';
}

function renderEstimates(steps: Step, sel: SelectResult): void {
  if (!sel.executed) {
    $('estimates').innerHTML = `${icon('info')}<span>Plan only, not run · estimated ${num(sel.estCost)} row touches</span>`;
    $('estimates').className = 'estimates';
    return;
  }
  const bad = badEstimates(steps, true);
  $('estimates').className = `estimates ${bad ? 'bad' : 'good'}`;
  $('estimates').innerHTML = bad
    ? `${icon('alert')}<span>${bad} ${bad === 1 ? 'estimate' : 'estimates'} off by 10× or more · ${num(sel.totalWork)} row touches</span>`
    : `${icon('check')}<span>All estimates within 10× · ${num(sel.totalWork)} row touches</span>`;
}

function renderInspector(s: Step | null): void {
  const box = $('inspector');
  if (!s) {
    box.hidden = true;
    return;
  }
  const n = s.node;
  const ran = n.ran && (lastSelect(current!)?.executed ?? false);
  const q = ran ? qError(n.estRows, n.actualRows) : 1;
  const method = n.method ? `<span class="tag">${escapeHtml(n.method)}</span>` : '';
  const row = (k: string, v: string) => `<div class="kv"><span>${k}</span><b class="mono">${v}</b></div>`;
  box.innerHTML = `
    <div class="insp-head"><b>${escapeHtml(s.name)}</b>${method}<button class="icon-btn" id="insp-close" aria-label="Close">${icon('close')}</button></div>
    ${s.role ? `<div class="insp-role">${escapeHtml(s.role)}</div>` : ''}
    <div class="insp-detail mono">${escapeHtml(n.detail)}${n.filter ? `<br><span class="muted">filter</span> ${escapeHtml(n.filter)}` : ''}</div>
    ${row('Estimated rows', num(n.estRows))}
    ${row('Actual rows', ran ? num(n.actualRows) : '–')}
    ${ran && q > 1.05 ? row('Off by', `${q >= 100 ? num(q) : q.toFixed(1)}×`) : ''}
    ${n.loops > 1 ? row('Times run', num(n.loops)) : ''}
    <div class="insp-sep"></div>
    ${row('Estimated cost', num(n.estCost))}
    ${row('Row touches', ran ? num(n.actualTotal) : '–')}
    ${row('In this step alone', ran ? num(n.actualWork) : '–')}
    <p class="insp-note">Cost and row touches include every step below this one.${n.disabled ? ' This method is switched off, so it carries a huge cost penalty.' : ''}</p>`;
  box.hidden = false;
  $('insp-close').addEventListener('click', () => (box.hidden = true));
}

function renderResults(): void {
  if (!current) return;
  const parts: string[] = [];
  for (const r of current.results) {
    if (r.kind === 'ok') parts.push(`<div class="msg ok">${icon('check')}${escapeHtml(r.message)}</div>`);
    else if (r.kind === 'error')
      parts.push(`<div class="msg error">${icon('error')}<span><b>${escapeHtml(r.errorKind)}:</b> ${escapeHtml(r.message)}</span></div>`);
  }
  const sel = lastSelect(current);
  let title = 'Results';
  if (sel && sel.executed) {
    const shown = sel.rows.slice(0, 500);
    title = `Results · ${num(sel.rowCount)} ${sel.rowCount === 1 ? 'row' : 'rows'}`;
    const head = sel.columns.map((c) => `<th>${escapeHtml(c)}</th>`).join('');
    const body = shown
      .map(
        (row) =>
          `<tr>${row
            .map((v) =>
              v === null
                ? '<td class="null">NULL</td>'
                : typeof v === 'number'
                  ? `<td class="n">${Number.isInteger(v) ? v : +v.toFixed(6)}</td>`
                  : `<td>${escapeHtml(v)}</td>`,
            )
            .join('')}</tr>`,
      )
      .join('');
    parts.push(`<div class="table-wrap"><table><thead><tr>${head}</tr></thead><tbody>${body}</tbody></table></div>`);
    if (sel.rowCount > shown.length)
      parts.push(`<p class="muted small">Showing the first ${num(shown.length)} of ${num(sel.rowCount)} rows.</p>`);
    parts.push(
      `<p class="muted small">Ran in ${current.ms.toFixed(0)} ms in your browser · ${sel.plansConsidered} plans considered (${escapeHtml(sel.strategy)}).</p>`,
    );
  }
  $('drawer-title').textContent = title;
  $('results').innerHTML = parts.join('');
}

$('run').addEventListener('click', run);
editor.textarea.addEventListener('keydown', (ev) => {
  if (ev.key === 'Enter' && (ev.ctrlKey || ev.metaKey)) {
    ev.preventDefault();
    run();
  }
});
$('status').addEventListener('click', () => {
  renderResults();
  $('drawer').hidden = false;
});
$('drawer-close').addEventListener('click', () => ($('drawer').hidden = true));
$('copy').addEventListener('click', async () => {
  try {
    await navigator.clipboard.writeText(editor.value);
    $('copy').innerHTML = icon('check');
    setTimeout(() => ($('copy').innerHTML = icon('copy')), 1200);
  } catch {
    editor.textarea.select();
  }
});
$('zoom-in').addEventListener('click', () => plan.zoomBy(1.2));
$('zoom-out').addEventListener('click', () => plan.zoomBy(1 / 1.2));
$('zoom-fit').addEventListener('click', () => plan.fit());
$('fullscreen').addEventListener('click', () => {
  if (document.fullscreenElement) void document.exitFullscreen();
  else void $('plan-panel').requestFullscreen?.();
});

// ---------- start ----------

async function start(): Promise<void> {
  try {
    engine = await Engine.load(`${import.meta.env.BASE_URL}rowtrace.wasm`);
  } catch (e) {
    $('loading').textContent = `The engine failed to load: ${(e as Error).message}`;
    return;
  }
  const params = new URLSearchParams(location.search);
  const start = Math.max(0, Math.min(GUIDED.length - 1, Number(params.get('example') ?? 1) - 1 || 0));
  showGuided(start, params.get('mode') === 'fixed' ? 'fixed' : 'slow');
  $('loading').remove();
}

void start();
