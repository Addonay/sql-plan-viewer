// A textarea with a highlighted copy underneath and line numbers beside it.
// The textarea keeps native editing (undo, selection, IME); the layer below only paints.

const KEYWORDS = new Set(
  `select from where join inner left on using and or not as group by order having limit offset distinct
  exists in is null like between asc desc case when then else end insert into values create table index
  statistics drop analyze explain set primary key integer text real true false union all`.split(/\s+/),
);
const AFTER_TABLE = new Set(['from', 'join', 'into', 'table', 'analyze', 'update']);
const TOKEN = /(--[^\n]*)|('(?:[^']|'')*'?)|(\b\d+(?:\.\d+)?\b)|([A-Za-z_][A-Za-z0-9_]*)|(\s+)|([^\sA-Za-z0-9_']+)/g;

function esc(s: string): string {
  return s.replace(/[&<>]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' })[c]!);
}

export function highlight(sql: string): string {
  let out = '';
  let prevWord = '';
  for (const m of sql.matchAll(TOKEN)) {
    const [t, comment, str, num, word] = m;
    if (comment) out += `<span class="tk-c">${esc(t)}</span>`;
    else if (str) out += `<span class="tk-s">${esc(t)}</span>`;
    else if (num) out += `<span class="tk-n">${t}</span>`;
    else if (word) {
      const lw = word.toLowerCase();
      const next = sql.slice(m.index! + t.length).trimStart();
      if (KEYWORDS.has(lw)) out += `<span class="tk-k">${t}</span>`;
      else if (AFTER_TABLE.has(prevWord)) out += `<span class="tk-t">${t}</span>`;
      else if (next.startsWith('(')) out += `<span class="tk-f">${t}</span>`;
      else out += t;
      prevWord = lw;
    } else out += esc(t);
    if (!word && !/^\s+$/.test(t)) prevWord = '';
  }
  return out + '\n';
}

export class Editor {
  readonly textarea: HTMLTextAreaElement;
  private paint: HTMLElement;
  private gutter: HTMLElement;

  constructor(host: HTMLElement, onChange: () => void) {
    host.classList.add('editor');
    host.innerHTML = `<div class="gutter" aria-hidden="true"></div>
      <div class="code"><pre class="paint" aria-hidden="true"></pre>
      <textarea spellcheck="false" autocapitalize="off" autocomplete="off" aria-label="SQL"></textarea></div>`;
    this.textarea = host.querySelector('textarea')!;
    this.paint = host.querySelector('.paint')!;
    this.gutter = host.querySelector('.gutter')!;
    this.textarea.addEventListener('input', () => {
      this.refresh();
      onChange();
    });
    this.textarea.addEventListener('scroll', () => this.sync());
    this.textarea.addEventListener('keydown', (ev) => {
      if (ev.key === 'Tab' && !ev.ctrlKey && !ev.metaKey) {
        ev.preventDefault();
        document.execCommand('insertText', false, '  ');
      }
    });
  }

  get value(): string {
    return this.textarea.value;
  }

  set value(v: string) {
    this.textarea.value = v;
    this.textarea.scrollTop = 0;
    this.refresh();
  }

  private refresh(): void {
    const v = this.textarea.value;
    this.paint.innerHTML = highlight(v);
    const lines = v.split('\n').length;
    let g = '';
    for (let i = 1; i <= lines; i++) g += `<span>${i}</span>`;
    this.gutter.innerHTML = g;
    this.sync();
  }

  private sync(): void {
    this.paint.style.transform = `translate(${-this.textarea.scrollLeft}px, ${-this.textarea.scrollTop}px)`;
    this.gutter.style.transform = `translateY(${-this.textarea.scrollTop}px)`;
  }
}
