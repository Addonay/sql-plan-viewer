import './style.css';
import { Engine } from './engine';
import { PlanView, fmt, qError, severity } from './planView';
import { renderCatalog } from './catalogView';
import { CHAPTERS, DEFAULT_SETTINGS, EXAMPLES, type Example } from './examples';
import type { PlanNode, SelectResult, Settings, StatementResult } from './types';

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;

const sqlEl = $<HTMLTextAreaElement>('sql');
const statusEl = $('status');
const logEl = $('log');
const summaryEl = $('summary');
const inspector = $('inspector');

let engine: Engine;
let settings: Settings = { ...DEFAULT_SETTINGS };

const TOGGLES: { key: keyof Settings; label: string; hint: string }[] = [
  { key: 'join_reorder', label: 'Reorder joins', hint: 'Search join orders with dynamic programming (off: join in written order)' },
  { key: 'enable_hashjoin', label: 'Hash join', hint: 'Allow hash joins' },
  { key: 'enable_nestloop', label: 'Nested loop', hint: 'Allow plain nested loop joins' },
  { key: 'enable_indexscan', label: 'Index scans', hint: 'Allow index scans and index nested loops' },
  { key: 'extended_stats', label: 'Dependency stats', hint: 'Use CREATE STATISTICS dependencies when estimating' },
];

function renderToggles() {
  const host = $('toggles');
  host.innerHTML = '';
  for (const t of TOGGLES) {
    const label = document.createElement('label');
    label.className = 'toggle';
    label.title = t.hint;
    const input = document.createElement('input');
    input.type = 'checkbox';
    input.checked = settings[t.key];
    input.addEventListener('change', () => {
      settings[t.key] = input.checked;
    });
    label.append(input, document.createTextNode(t.label));
    host.append(label);
  }
}

function settingsPrefix(): string {
  return (Object.keys(settings) as (keyof Settings)[]).map((k) => `SET ${k} = ${settings[k] ? 'on' : 'off'};`).join(' ');
}

const planView = new PlanView($('plan'), {
  onSelect: (n, role) => showInspector(n, role),
});

function showInspector(n: PlanNode, role: string) {
  const ran = lastExecuted && n.ran;
  const q = ran ? qError(n.estRows, n.actualRows) : null;
  inspector.hidden = false;
  inspector.innerHTML = `
    <button class="close" aria-label="Close">×</button>
    <h3>${n.op}${role ? ` <small>(${role})</small>` : ''}</h3>
    ${n.detail ? `<p class="mono">${escapeHtml(n.detail)}</p>` : ''}
    ${n.filter ? `<p><span class="k">filter</span> <span class="mono">${escapeHtml(n.filter)}</span></p>` : ''}
    <table class="kv">
      <tr><th>Estimated rows</th><td>${n.estRows.toLocaleString('en-US', { maximumFractionDigits: 1 })}</td></tr>
      ${ran ? `<tr><th>Actual rows</th><td>${n.actualRows.toLocaleString('en-US')}</td></tr>` : ''}
      ${q !== null ? `<tr><th>Off by</th><td class="${severity(q)}">${q.toFixed(2)}× ${n.actualRows > n.estRows ? 'under' : n.actualRows < n.estRows ? 'over' : ''}</td></tr>` : ''}
      <tr><th>Estimated cost (this operator)</th><td>${fmt(n.estSelf)}</td></tr>
      ${ran ? `<tr><th>Work (this operator)</th><td>${n.actualWork.toLocaleString('en-US')}</td></tr>` : ''}
      <tr><th>Estimated cost (subtree)</th><td>${fmt(n.estCost)}</td></tr>
      ${ran ? `<tr><th>Work (subtree)</th><td>${n.actualTotal.toLocaleString('en-US')}</td></tr>` : ''}
      ${ran && n.loops > 1 ? `<tr><th>Loops</th><td>${n.loops.toLocaleString('en-US')}</td></tr>` : ''}
    </table>
    ${n.disabled ? '<p class="note">This method is turned off in the settings; its cost includes a 1,000,000,000 penalty.</p>' : ''}`;
  inspector.querySelector('.close')!.addEventListener('click', () => (inspector.hidden = true));
}

function escapeHtml(s: string): string {
  return s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]!);
}

let lastExecuted = false;

function worstNode(n: PlanNode): { node: PlanNode; q: number } {
  let best = { node: n, q: n.ran ? qError(n.estRows, n.actualRows) : 1 };
  for (const c of n.children) {
    const w = worstNode(c);
    if (w.q > best.q) best = w;
  }
  return best;
}

function renderSummary(r: SelectResult | null, ms: number) {
  if (!r) {
    summaryEl.innerHTML = '';
    return;
  }
  const items: string[] = [];
  if (r.executed) {
    items.push(stat('Rows returned', r.rowCount.toLocaleString('en-US')));
    const ratio = r.totalWork / Math.max(1, r.estCost);
    items.push(stat('Work vs estimated cost', `${fmt(r.totalWork)} <small>vs ${fmt(r.estCost)}</small>`, ratio > 2 || ratio < 0.5 ? 'warn' : ''));
    const w = worstNode(r.plan);
    items.push(stat('Worst estimate', w.q <= 1.05 ? 'exact' : `${w.q.toFixed(1)}× <small>${escapeHtml(w.node.op)}</small>`, severity(w.q)));
    items.push(stat('Time in engine', `${ms.toFixed(ms < 10 ? 1 : 0)} ms`));
  } else {
    items.push(stat('Estimated cost', fmt(r.estCost)));
    items.push(stat('Estimated rows', fmt(r.plan.estRows)));
  }
  items.push(stat('Plans considered', r.plansConsidered.toLocaleString('en-US'), '', r.strategy));
  summaryEl.innerHTML = items.join('') + (r.stopped ? `<div class="stopped">Stopped after ${fmt(r.workBudget)} row touches. The numbers show how far it got.</div>` : '');
}

function stat(label: string, value: string, cls = '', title = ''): string {
  return `<div class="stat ${cls}" ${title ? `title="${escapeHtml(title)}"` : ''}><span class="label">${label}</span><span class="value">${value}</span></div>`;
}

function renderResults(r: SelectResult | null) {
  const host = $('tab-results');
  if (!r) {
    host.innerHTML = '<p class="muted">No SELECT in the last run.</p>';
    return;
  }
  if (!r.executed) {
    host.innerHTML = '<p class="muted">EXPLAIN only shows the plan. Use Run to execute it.</p>';
    return;
  }
  const head = r.columns.map((c) => `<th>${escapeHtml(c)}</th>`).join('');
  const body = r.rows
    .map(
      (row) =>
        `<tr>${row
          .map((v) => (v === null ? '<td class="null">NULL</td>' : typeof v === 'number' ? `<td class="num">${Number.isInteger(v) ? v : +v.toFixed(6)}</td>` : `<td>${escapeHtml(v)}</td>`))
          .join('')}</tr>`,
    )
    .join('');
  host.innerHTML = `<div class="table-wrap"><table class="grid"><thead><tr>${head}</tr></thead><tbody>${body}</tbody></table></div>${
    r.truncated ? `<p class="muted">Showing the first ${r.rows.length.toLocaleString('en-US')} of ${r.rowCount.toLocaleString('en-US')} rows.</p>` : ''
  }`;
}

function renderSearch(r: SelectResult | null) {
  const host = $('tab-search');
  if (!r) {
    host.innerHTML = '';
    return;
  }
  const n = r.tables.length;
  const entries = [...r.search].sort((a, b) => a.tables.length - b.tables.length || a.estCost - b.estCost);
  const rows = entries
    .map(
      (e) =>
        `<tr class="${e.tables.length === n ? 'final' : ''}"><td>${e.tables.map(escapeHtml).join(' ⋈ ')}</td><td class="num">${fmt(e.estRows)}</td><td class="num">${fmt(e.estCost)}</td><td>${escapeHtml(e.op)}</td></tr>`,
    )
    .join('');
  host.innerHTML = `<p class="muted">Search strategy: ${escapeHtml(r.strategy)}. ${r.plansConsidered.toLocaleString('en-US')} candidate plans costed. Each line is the cheapest plan found for that set of tables; the planner builds bigger sets out of the best smaller ones.</p>
    <div class="table-wrap"><table class="grid"><thead><tr><th>Tables</th><th>Est. rows</th><th>Est. cost</th><th>Top operator</th></tr></thead><tbody>${rows}</tbody></table></div>`;
}

function renderLog(results: StatementResult[]) {
  const lines = results
    .filter((r) => r.kind !== 'select')
    .map((r) => (r.kind === 'error' ? `<div class="err">${escapeHtml(r.message)}</div>` : `<div class="ok">${escapeHtml(r.message)}</div>`));
  logEl.innerHTML = lines.join('');
}

function run(explainOnly = false) {
  let sql = sqlEl.value.trim();
  if (!sql) return;
  if (explainOnly) {
    // Turn the last SELECT statement into EXPLAIN SELECT.
    const re = /(^|;)(\s*(?:--[^\n]*\n\s*)*)(EXPLAIN\s+(?:ANALYZE\s+)?)?SELECT\b/gi;
    let m: RegExpExecArray | null;
    let at = -1;
    let explained = false;
    while ((m = re.exec(sql))) {
      at = m.index + m[1].length + m[2].length;
      explained = !!m[3];
    }
    if (at >= 0 && !explained) sql = sql.slice(0, at) + 'EXPLAIN ' + sql.slice(at);
  }
  statusEl.textContent = 'Running…';
  requestAnimationFrame(() =>
    setTimeout(() => {
      const { results, ms } = engine.exec(settingsPrefix() + '\n' + sql);
      const user = results.slice(Object.keys(settings).length);
      const selects = user.filter((r): r is SelectResult => r.kind === 'select');
      const last = selects[selects.length - 1] ?? null;
      renderLog(user);
      if (last) {
        settings = { ...last.settings };
        renderToggles();
        lastExecuted = last.executed;
        planView.render(last.plan, last.executed);
        inspector.hidden = true;
      }
      renderSummary(last, ms);
      renderResults(last);
      renderSearch(last);
      const err = user.find((r) => r.kind === 'error');
      statusEl.textContent = err ? 'Error' : last ? `Done` : 'Done';
      statusEl.className = 'status ' + (err ? 'err' : 'ok');
      refreshCatalog();
    }, 0),
  );
}

function refreshCatalog() {
  renderCatalog($('catalog'), engine.catalog());
}

function load(ex: Example) {
  sqlEl.value = ex.sql;
  settings = { ...DEFAULT_SETTINGS, ...(ex.settings ?? {}) };
  renderToggles();
  run();
}

function setupExamples() {
  const sel = $<HTMLSelectElement>('examples');
  sel.innerHTML = '<option value="">Examples…</option>' + EXAMPLES.map((e, i) => `<option value="${i}">${escapeHtml(e.title)}</option>`).join('');
  sel.addEventListener('change', () => {
    if (sel.value === '') return;
    load(EXAMPLES[+sel.value]);
    sel.value = '';
  });
}

function setupChapters() {
  const host = $('chapters');
  host.innerHTML = CHAPTERS.map(
    (c) => `<article class="chapter" id="${c.id}">
      <h3>${escapeHtml(c.title)}</h3>
      <p class="lede">${escapeHtml(c.lede)}</p>
      <div class="chapter-actions">
        <button data-ch="${c.id}" data-v="slow" class="slow">Load slow version</button>
        <button data-ch="${c.id}" data-v="fast" class="fast">Load fixed version</button>
      </div>
      ${c.body.map((p) => `<p>${escapeHtml(p)}</p>`).join('')}
    </article>`,
  ).join('');
  host.addEventListener('click', (ev) => {
    const b = (ev.target as HTMLElement).closest('button');
    if (!b) return;
    const c = CHAPTERS.find((x) => x.id === b.dataset.ch)!;
    load(b.dataset.v === 'slow' ? c.slow : c.fast);
    document.querySelector('.layout')!.scrollIntoView({ behavior: 'smooth' });
  });
}

function setupTabs() {
  document.querySelectorAll<HTMLButtonElement>('.tabs button').forEach((b) =>
    b.addEventListener('click', () => {
      document.querySelectorAll('.tabs button').forEach((x) => x.classList.toggle('active', x === b));
      document.querySelectorAll<HTMLElement>('.tab').forEach((t) => (t.hidden = t.id !== `tab-${b.dataset.tab}`));
    }),
  );
}

async function main() {
  statusEl.textContent = 'Loading engine…';
  engine = await Engine.load(`${import.meta.env.BASE_URL}rowtrace.wasm`);
  statusEl.textContent = 'Generating sample data…';
  await new Promise((r) => setTimeout(r, 0));
  renderCatalog($('catalog'), engine.loadSample());
  renderToggles();
  setupExamples();
  setupChapters();
  setupTabs();
  $('run').addEventListener('click', () => run(false));
  $('explain').addEventListener('click', () => run(true));
  $('fit').addEventListener('click', () => planView.fit());
  $('reset').addEventListener('click', () => {
    renderCatalog($('catalog'), engine.loadSample());
    settings = { ...DEFAULT_SETTINGS };
    renderToggles();
    statusEl.textContent = 'Sample data reloaded';
  });
  sqlEl.addEventListener('keydown', (ev) => {
    if ((ev.ctrlKey || ev.metaKey) && ev.key === 'Enter') {
      ev.preventDefault();
      run(false);
    }
  });
  const hash = location.hash.slice(1);
  const chapter = CHAPTERS.find((c) => c.id === hash);
  load(chapter ? chapter.slow : EXAMPLES[0]);
}

main().catch((err) => {
  statusEl.textContent = `Could not start: ${err.message}`;
  statusEl.className = 'status err';
});
