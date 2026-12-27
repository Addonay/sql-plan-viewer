// Tables, indexes and the statistics the planner estimates from.

import type { CatalogInfo, ColumnInfo, TableInfo } from './types';
import { fmt } from './planView';

function esc(s: string): string {
  return s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]!);
}

/** Equi-depth histogram drawn as density: narrow buckets are tall. */
function sparkline(h: number[]): string {
  if (h.length < 2) return '';
  const w = 120;
  const ht = 22;
  const lo = h[0];
  const hi = h[h.length - 1];
  if (hi <= lo) return '';
  const n = h.length - 1;
  const dens = [];
  for (let i = 0; i < n; i++) dens.push(1 / Math.max((h[i + 1] - h[i]) / (hi - lo), 1 / (n * 40)));
  const max = Math.max(...dens);
  let x = 0;
  const bars = dens
    .map((d, i) => {
      const bw = ((h[i + 1] - h[i]) / (hi - lo)) * w;
      const bh = Math.max(1, (d / max) * ht);
      const r = `<rect x="${x.toFixed(1)}" y="${(ht - bh).toFixed(1)}" width="${Math.max(0.8, bw - 0.4).toFixed(1)}" height="${bh.toFixed(1)}"/>`;
      x += bw;
      return r;
    })
    .join('');
  return `<svg class="spark" viewBox="0 0 ${w} ${ht}" width="${w}" height="${ht}" aria-label="histogram">${bars}</svg>`;
}

function columnRow(c: ColumnInfo, indexed: boolean): string {
  const mcv = (c.mcv ?? [])
    .slice(0, 3)
    .map((m) => `<span class="chip" title="${(m.freq * 100).toFixed(1)}% of rows">${esc(String(m.value))} <small>${(m.freq * 100).toFixed(0)}%</small></span>`)
    .join('');
  const range = c.min !== undefined && c.min !== null ? `${fmt(c.min)}…${fmt(c.max ?? 0)}` : '';
  return `<tr>
    <td><span class="col-name">${esc(c.name)}</span>${indexed ? ' <span class="ix" title="indexed">idx</span>' : ''}<br><small class="muted">${c.type}</small></td>
    <td class="num">${c.ndv !== undefined ? fmt(c.ndv) : '–'}</td>
    <td>${range ? `<small>${range}</small><br>${sparkline(c.histogram ?? [])}` : mcv || '<small class="muted">unique</small>'}</td>
  </tr>`;
}

function tableBlock(t: TableInfo, open: boolean): string {
  const indexed = new Set(t.indexes.map((i) => i.column));
  const deps = t.dependencies
    .filter((d) => d.degree >= 0.5)
    .sort((a, b) => b.degree - a.degree)
    .slice(0, 6)
    .map((d) => `<span class="chip">${esc(d.from)} → ${esc(d.to)} <small>${d.degree.toFixed(2)}</small></span>`)
    .join('');
  return `<details ${open ? 'open' : ''}>
    <summary><b>${esc(t.name)}</b> <span class="muted">${t.rows.toLocaleString('en-US')} rows${t.analyzed ? '' : ', not analyzed'}</span></summary>
    <table class="stats">
      <thead><tr><th>Column</th><th title="distinct values">Distinct</th><th>Range or most common values</th></tr></thead>
      <tbody>${t.columns.map((c) => columnRow(c, indexed.has(c.name))).join('')}</tbody>
    </table>
    ${deps ? `<p class="deps"><span class="muted">Dependencies:</span> ${deps}</p>` : ''}
  </details>`;
}

const openState = new Map<string, boolean>();

export function renderCatalog(host: HTMLElement, cat: CatalogInfo): void {
  host.querySelectorAll('details').forEach((d) => {
    const name = d.querySelector('summary b')?.textContent;
    if (name) openState.set(name, d.open);
  });
  if (!cat.tables.length) {
    host.innerHTML = '<p class="muted">No tables.</p>';
    return;
  }
  host.innerHTML = cat.tables.map((t) => tableBlock(t, openState.get(t.name) ?? false)).join('');
}
