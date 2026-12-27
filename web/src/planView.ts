// Draws a plan tree with D3: one card per step, elbow connectors between them,
// and a badge wherever the planner's row estimate was 10x or more off.

import * as d3 from 'd3';
import type { PlanNode } from './types';
import { icon } from './icons';

export const CARD_W = 284;
export const CARD_H = 142;
const GAP_X = 56;
const GAP_Y = 84;
const OFF_BY = 10;

export function num(n: number): string {
  if (!isFinite(n)) return '–';
  return Math.round(n).toLocaleString('en-US');
}

/** q-error: how many times the estimate was off, in either direction. */
export function qError(est: number, actual: number): number {
  const e = Math.max(1, est);
  const a = Math.max(1, actual);
  return Math.max(e / a, a / e);
}

function times(q: number): string {
  return q >= 100 ? Math.round(q).toLocaleString('en-US') : q.toFixed(1).replace(/\.0$/, '');
}

export function escapeHtml(s: string): string {
  return s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]!);
}

/** A step as the page shows it: the engine's node plus a friendlier name. */
export interface Step {
  node: PlanNode;
  name: string;
  kind: 'join' | 'scan' | 'index' | 'sum' | 'sort' | 'step';
  line: string;
  role: string;
  children: Step[];
}

/** Drops table aliases (c.country → country), leaving quoted strings alone. */
const stripAlias = (s: string) =>
  s
    .split(/('(?:[^']|'')*')/)
    .map((part, i) => (i % 2 ? part : part.replace(/\b[a-z_][a-z0-9_]*\.([a-z_])/gi, '$1')))
    .join('');

/** A filter as the card shows it: "Germany" for country = 'Germany', the rest as written. */
function shortFilter(f: string): string {
  const s = stripAlias(f).replace(/\b(STRFTIME|LOWER|UPPER|LENGTH|SUBSTR|COALESCE|ROUND|ABS)\(/g, (m) => m.toLowerCase());
  const eq = /^\(?\w+ = '([^']*)'\)?$/.exec(s);
  return eq ? eq[1] : s;
}

function childRole(parent: PlanNode | undefined, index: number): string {
  if (!parent) return '';
  if (parent.op === 'Hash Join' || (parent.method === 'hash' && /Semi|Anti/.test(parent.op)))
    return index === 0 ? 'probe side' : 'build side (hashed)';
  if (parent.op.includes('Nested Loop') || parent.method === 'nested loop') return index === 0 ? 'outer' : 'inner';
  if (parent.method === 'index') return index === 0 ? 'outer' : 'looked up per outer row';
  return '';
}

/** Turns the engine's tree into steps. Project nodes are folded away: they only pick
 * columns, and the design counts the steps that do real work. */
export function toSteps(n: PlanNode, indexColumn: (index: string) => string, parent?: PlanNode, i = 0): Step {
  if (n.op === 'Project' && n.children.length === 1) {
    return toSteps(n.children[0], indexColumn, parent, i);
  }
  const role = childRole(parent, i);
  const kids = n.children.map((c, j) => toSteps(c, indexColumn, n, j));
  const step: Step = { node: n, name: n.op, kind: 'step', line: n.detail, role, children: kids };
  const table = n.table ?? '';
  switch (n.op) {
    case 'Seq Scan':
      step.name = 'Table scan';
      step.kind = 'scan';
      step.line = n.filter ? `${table} · ${shortFilter(n.filter)}` : table;
      break;
    case 'Index Scan': {
      step.name = n.method === 'range' ? 'Index range scan' : 'Index lookup';
      step.kind = 'index';
      const ix = /using (\S+)/.exec(n.detail)?.[1] ?? '';
      const col = indexColumn(ix) || ix;
      step.line = `${table} · ${col}`;
      break;
    }
    case 'Hash Join':
    case 'Nested Loop':
    case 'Index Nested Loop':
      step.name = 'Join';
      step.kind = 'join';
      break;
    case 'Semi Join':
      step.name = 'Semi join';
      step.kind = 'join';
      break;
    case 'Anti Join':
      step.name = 'Anti join';
      step.kind = 'join';
      break;
    case 'Distinct':
      step.kind = 'sum';
      if (!step.line && n.children[0]?.op === 'Project') step.line = n.children[0].detail;
      break;
    case 'Aggregate':
      step.kind = 'sum';
      break;
    case 'Sort':
      step.kind = 'sort';
      break;
    case 'Project':
      step.name = 'Result';
      break;
  }
  if (step.kind === 'join' || step.kind === 'sum' || step.kind === 'sort' || step.kind === 'step') {
    step.line = step.line || (n.filter ? stripAlias(n.filter) : '');
  }
  return step;
}

/** Steps whose estimate was off by 10x or more. Only counted when the query ran. */
export function badEstimates(root: Step, executed: boolean): number {
  if (!executed) return 0;
  let n = 0;
  const walk = (s: Step) => {
    if (s.node.ran && qError(s.node.estRows, s.node.actualRows) >= OFF_BY) n++;
    s.children.forEach(walk);
  };
  walk(root);
  return n;
}

export function countSteps(root: Step): number {
  let n = 0;
  const walk = (s: Step) => {
    n++;
    s.children.forEach(walk);
  };
  walk(root);
  return n;
}

const KIND_ICON: Record<Step['kind'], string> = {
  join: 'join',
  scan: 'scan',
  index: 'index',
  sum: 'sigma',
  sort: 'sort',
  step: 'step',
};

export interface PlanViewOptions {
  onSelect?: (step: Step | null) => void;
  onZoom?: (k: number) => void;
}

export class PlanView {
  private svg: d3.Selection<SVGSVGElement, unknown, null, undefined>;
  private g: d3.Selection<SVGGElement, unknown, null, undefined>;
  private zoom: d3.ZoomBehavior<SVGSVGElement, unknown>;
  private bounds = { x0: 0, y0: 0, x1: 1, y1: 1 };
  private selected: HTMLElement | null = null;

  constructor(private host: HTMLElement, private opts: PlanViewOptions = {}) {
    this.svg = d3.select(host).append('svg').attr('class', 'plan-svg');
    this.g = this.svg.append('g');
    this.zoom = d3
      .zoom<SVGSVGElement, unknown>()
      .scaleExtent([0.25, 2])
      .on('zoom', (ev) => {
        this.g.attr('transform', ev.transform.toString());
        this.host.style.backgroundPosition = `${ev.transform.x}px ${ev.transform.y}px`;
        this.host.style.backgroundSize = `${20 * ev.transform.k}px ${20 * ev.transform.k}px`;
        this.opts.onZoom?.(ev.transform.k);
      });
    this.svg.call(this.zoom).on('dblclick.zoom', null);
    this.svg.on('click', (ev) => {
      if (ev.target === this.svg.node()) this.select(null, null);
    });
    new ResizeObserver(() => this.fit()).observe(host);
  }

  private select(el: HTMLElement | null, step: Step | null): void {
    this.selected?.classList.remove('selected');
    this.selected = el;
    el?.classList.add('selected');
    this.opts.onSelect?.(step);
  }

  render(root: Step, executed: boolean): void {
    this.g.selectAll('*').remove();
    this.selected = null;
    const tree = d3.tree<Step>().nodeSize([CARD_W + GAP_X, CARD_H + GAP_Y])(d3.hierarchy(root, (d) => d.children));

    // Elbow connectors: down from the parent, across, down into the child.
    const edges = this.g.append('g').attr('class', 'edges');
    for (const l of tree.links()) {
      const sx = l.source.x;
      const sy = l.source.y + CARD_H / 2;
      const tx = l.target.x;
      const ty = l.target.y - CARD_H / 2;
      const my = (sy + ty) / 2;
      const r = Math.min(10, Math.abs(tx - sx) / 2);
      const dir = Math.sign(tx - sx);
      const d =
        dir === 0
          ? `M${sx},${sy} V${ty}`
          : `M${sx},${sy} V${my - r} Q${sx},${my} ${sx + dir * r},${my} H${tx - dir * r} Q${tx},${my} ${tx},${my + r} V${ty}`;
      edges.append('path').attr('class', 'edge').attr('d', d);
      edges.append('circle').attr('class', 'edge-dot').attr('cx', sx).attr('cy', sy).attr('r', 2.5);
      edges.append('circle').attr('class', 'edge-dot').attr('cx', tx).attr('cy', ty).attr('r', 2.5);
    }

    const self = this;
    this.g
      .append('g')
      .attr('class', 'nodes')
      .selectAll('foreignObject')
      .data(tree.descendants())
      .join('foreignObject')
      .attr('x', (d) => d.x - CARD_W / 2)
      .attr('y', (d) => d.y - CARD_H / 2)
      .attr('width', CARD_W)
      .attr('height', CARD_H)
      .each(function (d) {
        const s = d.data;
        const n = s.node;
        const ran = executed && n.ran;
        const q = ran ? qError(n.estRows, n.actualRows) : 1;
        const dir = n.estRows > n.actualRows ? 'high' : 'low';
        const badge = ran && q >= OFF_BY ? `<span class="badge" title="The estimate was ${times(q)} times too ${dir}">${times(q)}× ${dir}</span>` : '';
        const el = document.createElement('div');
        el.className = `card kind-${s.kind}${n.disabled ? ' disabled' : ''}${executed && !n.ran ? ' not-run' : ''}`;
        el.tabIndex = 0;
        el.setAttribute('role', 'button');
        el.innerHTML = `
          <div class="card-top">
            <div class="card-head">
              <span class="card-icon">${icon(KIND_ICON[s.kind])}</span>
              <span class="card-name">${escapeHtml(s.name)}</span>
              ${badge}
            </div>
            <div class="card-line" title="${escapeHtml(s.line)}">${escapeHtml(s.line) || '&nbsp;'}</div>
          </div>
          <div class="card-nums">
            <div><span>Estimated</span><b>${num(n.estRows)}</b></div>
            <div><span>Actual</span><b>${ran ? num(n.actualRows) : '–'}</b></div>
          </div>`;
        el.addEventListener('click', () => self.select(el, s));
        el.addEventListener('keydown', (ev) => {
          if (ev.key === 'Enter' || ev.key === ' ') {
            ev.preventDefault();
            self.select(el, s);
          }
        });
        (this as SVGForeignObjectElement).appendChild(el);
      });

    let x0 = Infinity,
      x1 = -Infinity,
      y0 = Infinity,
      y1 = -Infinity;
    tree.each((n) => {
      x0 = Math.min(x0, n.x - CARD_W / 2);
      x1 = Math.max(x1, n.x + CARD_W / 2);
      y0 = Math.min(y0, n.y - CARD_H / 2);
      y1 = Math.max(y1, n.y + CARD_H / 2);
    });
    this.bounds = { x0, y0, x1, y1 };
    this.fit();
  }

  /** Centres the plan at 100%, or smaller if that's what it takes to fit. */
  fit(): void {
    const w = this.host.clientWidth;
    const h = this.host.clientHeight;
    if (!w || !h) return;
    const { x0, y0, x1, y1 } = this.bounds;
    const padX = 32;
    const padTop = 48;
    const padBottom = 72;
    const k = Math.max(0.4, Math.min(1, (w - padX * 2) / (x1 - x0), (h - padTop - padBottom) / (y1 - y0)));
    const tx = w / 2 - ((x0 + x1) / 2) * k;
    const free = h - padTop - padBottom - (y1 - y0) * k;
    const ty = padTop + Math.max(0, free / 2) - y0 * k;
    this.svg.call(this.zoom.transform, d3.zoomIdentity.translate(tx, ty).scale(k));
  }

  zoomBy(factor: number): void {
    this.svg.transition().duration(160).call(this.zoom.scaleBy, factor);
  }

  clear(): void {
    this.g.selectAll('*').remove();
  }
}
