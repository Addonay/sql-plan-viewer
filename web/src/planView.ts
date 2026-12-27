// Draws a plan tree with D3: one card per operator, edges sized by the rows that
// actually flowed through them, and a badge where the estimate was far off.

import * as d3 from 'd3';
import type { PlanNode } from './types';

const CARD_W = 268;
const CARD_H = 124;
const GAP_X = 36;
const GAP_Y = 46;

export function fmt(n: number): string {
  if (!isFinite(n)) return '–';
  if (n >= 1e9) return (n / 1e9).toFixed(1).replace(/\.0$/, '') + 'B';
  if (n >= 1e6) return (n / 1e6).toFixed(1).replace(/\.0$/, '') + 'M';
  if (n >= 1e4) return Math.round(n / 1e3) + 'k';
  if (n >= 100) return Math.round(n).toLocaleString('en-US');
  if (n >= 10) return n.toFixed(0);
  return n.toFixed(n % 1 === 0 ? 0 : 1);
}

/** q-error: how many times the estimate was off, in either direction. */
export function qError(est: number, actual: number): number {
  const e = Math.max(1, est);
  const a = Math.max(1, actual);
  return Math.max(e / a, a / e);
}

export function severity(q: number): 'good' | 'warn' | 'bad' {
  if (q <= 2) return 'good';
  if (q <= 10) return 'warn';
  return 'bad';
}

function childRole(parent: PlanNode | undefined, index: number): string {
  if (!parent) return '';
  switch (parent.op) {
    case 'Hash Join':
      return index === 0 ? 'probe' : 'build';
    case 'Nested Loop':
      return index === 0 ? 'outer' : 'inner';
    case 'Index Nested Loop':
      return index === 0 ? 'outer' : 'per outer row';
    default:
      return '';
  }
}

function escapeHtml(s: string): string {
  return s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]!);
}

function bar(est: number, actual: number | null, max: number): string {
  const scale = (v: number) => (max <= 1 ? 0 : (Math.log10(Math.max(1, v) + 1) / Math.log10(max + 1)) * 100);
  const e = scale(est);
  const a = actual === null ? null : scale(actual);
  return `<div class="bars"><div class="bar est" style="width:${e.toFixed(1)}%"></div>${
    a === null ? '' : `<div class="bar act" style="width:${a.toFixed(1)}%"></div>`
  }</div>`;
}

export interface PlanViewOptions {
  onSelect?: (node: PlanNode, role: string) => void;
}

export class PlanView {
  private svg: d3.Selection<SVGSVGElement, unknown, null, undefined>;
  private g: d3.Selection<SVGGElement, unknown, null, undefined>;
  private zoom: d3.ZoomBehavior<SVGSVGElement, unknown>;
  private bounds = { x0: 0, y0: 0, x1: 1, y1: 1 };

  constructor(private host: HTMLElement, private opts: PlanViewOptions = {}) {
    this.svg = d3.select(host).append('svg').attr('class', 'plan-svg');
    const defs = this.svg.append('defs');
    defs
      .append('marker')
      .attr('id', 'arrow')
      .attr('viewBox', '0 0 10 10')
      .attr('refX', 5)
      .attr('refY', 5)
      .attr('markerUnits', 'userSpaceOnUse')
      .attr('markerWidth', 11)
      .attr('markerHeight', 11)
      .attr('orient', 'auto-start-reverse')
      .append('path')
      .attr('d', 'M 0 0 L 10 5 L 0 10 z')
      .attr('class', 'arrowhead');
    this.g = this.svg.append('g');
    this.zoom = d3
      .zoom<SVGSVGElement, unknown>()
      .scaleExtent([0.2, 2.5])
      .on('zoom', (ev) => this.g.attr('transform', ev.transform.toString()));
    this.svg.call(this.zoom).on('dblclick.zoom', null);
    new ResizeObserver(() => this.fit()).observe(host);
  }

  render(plan: PlanNode, executed: boolean): void {
    this.g.selectAll('*').remove();
    const root = d3.tree<PlanNode>().nodeSize([CARD_W + GAP_X, CARD_H + GAP_Y])(d3.hierarchy(plan, (d) => d.children));

    let maxRows = 1;
    root.each((n) => {
      maxRows = Math.max(maxRows, n.data.estRows, executed ? n.data.actualRows : 0);
    });
    const width = d3.scaleLog().domain([1, maxRows + 1]).range([1.5, 14]).clamp(true);

    // Edges: rows flow upward from child to parent.
    const links = root.links();
    const linkGen = d3
      .linkVertical<d3.HierarchyPointLink<PlanNode>, d3.HierarchyPointNode<PlanNode>>()
      .x((d) => d.x)
      .y((d) => d.y);
    const edge = this.g.append('g').attr('class', 'edges').selectAll('g').data(links).join('g');
    edge
      .append('path')
      .attr('class', (d) => {
        const n = d.target.data;
        const q = executed && n.ran ? qError(n.estRows, n.actualRows) : 1;
        return `edge ${executed ? severity(q) : 'plain'}`;
      })
      .attr('d', (d) =>
        linkGen({
          source: { ...d.source, y: d.source.y + CARD_H / 2 } as d3.HierarchyPointNode<PlanNode>,
          target: { ...d.target, y: d.target.y - CARD_H / 2 } as d3.HierarchyPointNode<PlanNode>,
        } as d3.HierarchyPointLink<PlanNode>),
      )
      .attr('stroke-width', (d) => width((executed ? d.target.data.actualRows : d.target.data.estRows) + 1))
      .attr('marker-start', 'url(#arrow)');
    edge
      .append('text')
      .attr('class', 'edge-label')
      .attr('x', (d) => (d.source.x + d.target.x) / 2 + 8)
      .attr('y', (d) => (d.source.y + CARD_H / 2 + d.target.y - CARD_H / 2) / 2 + 4)
      .text((d) => {
        const n = d.target.data;
        return executed && n.ran ? `${fmt(n.actualRows)} rows` : `~${fmt(n.estRows)} rows`;
      });

    // Cards.
    const onSelect = this.opts.onSelect;
    const node = this.g
      .append('g')
      .attr('class', 'nodes')
      .selectAll('foreignObject')
      .data(root.descendants())
      .join('foreignObject')
      .attr('x', (d) => d.x - CARD_W / 2)
      .attr('y', (d) => d.y - CARD_H / 2)
      .attr('width', CARD_W)
      .attr('height', CARD_H);

    node.each(function (d) {
      const host = this as SVGForeignObjectElement;
      const n = d.data;
      const role = childRole(d.parent?.data, d.parent ? d.parent.children!.indexOf(d) : 0);
      const ran = executed && n.ran;
      const q = ran ? qError(n.estRows, n.actualRows) : 1;
      const sev = ran ? severity(q) : 'none';
      const dir = n.actualRows > n.estRows ? 'under' : 'over';
      const badge = ran && q > 2 ? `<span class="badge ${sev}" title="estimate was ${q.toFixed(1)}x ${dir}">${q >= 10 ? Math.round(q) : q.toFixed(1)}× ${dir}</span>` : '';
      const loops = n.op === 'Index Scan' && n.loops > 1 ? `<span class="loops">${fmt(n.loops)} probes</span>` : '';
      const el = document.createElement('div');
      el.className = `card sev-${sev}${n.disabled ? ' disabled' : ''}${executed && !n.ran ? ' not-run' : ''}`;
      el.tabIndex = 0;
      el.innerHTML = `
        <div class="card-head">
          <span class="op">${escapeHtml(n.op)}</span>
          ${role ? `<span class="role">${escapeHtml(role)}</span>` : ''}
          ${n.disabled ? '<span class="role off">disabled</span>' : ''}
          ${badge}
        </div>
        <div class="detail" title="${escapeHtml(n.detail)}">${escapeHtml(n.detail) || '&nbsp;'}</div>
        <div class="filter" title="${escapeHtml(n.filter)}">${n.filter ? 'filter: ' + escapeHtml(n.filter) : '&nbsp;'}</div>
        <div class="metric"><span class="k">rows</span>
          <span class="v">est <b>${fmt(n.estRows)}</b>${ran ? ` · actual <b>${fmt(n.actualRows)}</b>` : ''}</span>${loops}</div>
        ${bar(n.estRows, ran ? n.actualRows : null, maxRows)}
        <div class="metric"><span class="k">cost</span>
          <span class="v">est <b>${fmt(n.estCost)}</b>${ran ? ` · work <b>${fmt(n.actualTotal)}</b>` : ''}</span></div>`;
      el.addEventListener('click', () => onSelect?.(n, role));
      el.addEventListener('keydown', (ev) => {
        if (ev.key === 'Enter') onSelect?.(n, role);
      });
      host.appendChild(el);
    });

    let x0 = Infinity,
      x1 = -Infinity,
      y0 = Infinity,
      y1 = -Infinity;
    root.each((n) => {
      x0 = Math.min(x0, n.x - CARD_W / 2);
      x1 = Math.max(x1, n.x + CARD_W / 2);
      y0 = Math.min(y0, n.y - CARD_H / 2);
      y1 = Math.max(y1, n.y + CARD_H / 2);
    });
    this.bounds = { x0, y0, x1, y1 };
    this.fit();
  }

  fit(): void {
    const w = this.host.clientWidth;
    const h = this.host.clientHeight;
    if (!w || !h) return;
    const { x0, y0, x1, y1 } = this.bounds;
    const pad = 24;
    // Shrink to fit, but not below a readable size: big plans can be panned.
    const k = Math.max(0.62, Math.min(1, (w - pad * 2) / (x1 - x0), (h - pad * 2) / (y1 - y0)));
    const tx = w / 2 - ((x0 + x1) / 2) * k;
    const ty = pad - y0 * k;
    this.svg.call(this.zoom.transform, d3.zoomIdentity.translate(tx, ty).scale(k));
  }

  clear(): void {
    this.g.selectAll('*').remove();
  }
}
