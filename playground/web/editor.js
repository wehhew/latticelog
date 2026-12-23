// Zero-dependency line-number gutter + syntax-highlighted overlay for the Datalog textarea.
// Strictly zero innerHTML: every highlighted token is built with createElement + textContent.

const KEYWORDS = new Set(['rel', 'lat', 'not', 'let', 'agg', 'over', 'in', 'true', 'false']);
const TYPES = new Set([
  'Str',
  'Int',
  'Float',
  'Bool',
  'Any',
  'Min',
  'Max',
  'Flat',
  'SetUnion',
  'Interval',
  'BoolOr',
  'BoolAnd',
  'Product',
  'Top',
]);

// Combined tokenizer regex (comments | strings | numbers | operators | identifiers | whitespace/other)
const TOKEN_RE =
  /(\/\/[^\n]*)|("(?:\\.|[^"\\])*")|(\b\d+(?:\.\d+)?\b)|(:-|->|==|!=|<=|>=|&&|\|\||[;,.()[\]{}])|([A-Za-z_][A-Za-z0-9_]*)|([^\S\n]+|\n|.)/g;

function makeSpan(cls, text) {
  const s = document.createElement('span');
  s.className = cls;
  s.textContent = text;
  return s;
}

export class DslCodeEditor {
  constructor(textareaEl, gutterEl, highlightEl, errorBandEl) {
    this.textarea = textareaEl;
    this.gutter = gutterEl;
    this.highlight = highlightEl;
    this.errorBand = errorBandEl;
    this.errorLine = null;
    this.lineHeight = 20; // synced via getComputedStyle on sync()
    this.padTop = 12;

    this.textarea.addEventListener('input', () => this.sync());
    this.textarea.addEventListener('scroll', () => this.syncScroll());
    window.addEventListener('resize', () => this.updateMetrics());
    this.updateMetrics();
    this.sync();
  }

  updateMetrics() {
    const cs = getComputedStyle(this.textarea);
    const lh = parseFloat(cs.lineHeight);
    if (Number.isFinite(lh) && lh > 0) this.lineHeight = lh;
    const pt = parseFloat(cs.paddingTop);
    if (Number.isFinite(pt) && pt >= 0) this.padTop = pt;
    this.syncErrorBand();
  }

  setValue(text) {
    this.textarea.value = String(text ?? '');
    this.sync();
  }

  setErrorLine(lineNum) {
    const n = Number(lineNum);
    this.errorLine = Number.isInteger(n) && n > 0 ? n : null;
    this.renderGutter();
    this.syncErrorBand();
  }

  scrollToLine(lineNum) {
    const n = Number(lineNum);
    if (!Number.isInteger(n) || n <= 0) return;
    this.updateMetrics();
    const targetTop = Math.max(0, (n - 3) * this.lineHeight);
    this.textarea.scrollTop = targetTop;
    this.syncScroll();
    // Move caret to start of the offending line for immediate editing
    const lines = this.textarea.value.split('\n');
    let offset = 0;
    for (let i = 0; i < Math.min(n - 1, lines.length); i++) {
      offset += lines[i].length + 1;
    }
    this.textarea.focus({ preventScroll: true });
    try {
      this.textarea.setSelectionRange(offset, offset + (lines[n - 1]?.length || 0));
    } catch {
      // Ignore selection range errors
    }
  }

  sync() {
    this.renderHighlight();
    this.renderGutter();
    this.syncScroll();
    this.syncErrorBand();
  }

  renderGutter() {
    const lineCount = Math.max(1, this.textarea.value.split('\n').length);
    const frag = document.createDocumentFragment();
    for (let i = 1; i <= lineCount; i++) {
      const div = document.createElement('div');
      div.className = i === this.errorLine ? 'gutter-line is-error' : 'gutter-line';
      div.textContent = String(i);
      frag.appendChild(div);
    }
    this.gutter.replaceChildren(frag);
  }

  renderHighlight() {
    const src = this.textarea.value;
    const frag = document.createDocumentFragment();
    TOKEN_RE.lastIndex = 0;
    let m;
    while ((m = TOKEN_RE.exec(src)) !== null) {
      const [full, comment, str, num, op, ident] = m;
      if (comment) {
        frag.appendChild(makeSpan('tok-com', comment));
      } else if (str) {
        frag.appendChild(makeSpan('tok-str', str));
      } else if (num) {
        frag.appendChild(makeSpan('tok-num', num));
      } else if (op) {
        frag.appendChild(makeSpan(op === ':-' || op === '->' || op === ';' ? 'tok-op-hi' : 'tok-op', op));
      } else if (ident) {
        const nextChar = src[TOKEN_RE.lastIndex];
        if (KEYWORDS.has(ident)) {
          frag.appendChild(makeSpan('tok-kw', ident));
        } else if (TYPES.has(ident)) {
          frag.appendChild(makeSpan('tok-type', ident));
        } else if (nextChar === '(' && ident[0] >= 'A' && ident[0] <= 'Z') {
          frag.appendChild(makeSpan('tok-rel', ident));
        } else if (nextChar === '(') {
          frag.appendChild(makeSpan('tok-fn', ident));
        } else {
          frag.appendChild(document.createTextNode(ident));
        }
      } else {
        frag.appendChild(document.createTextNode(full));
      }
    }
    // Trailing newline keeps highlight height aligned with textarea when last line is empty
    if (src.endsWith('\n') || src.length === 0) {
      frag.appendChild(document.createTextNode('\n'));
    }
    this.highlight.replaceChildren(frag);
  }

  syncScroll() {
    const top = this.textarea.scrollTop;
    const left = this.textarea.scrollLeft;
    this.gutter.style.transform = `translateY(${-top}px)`;
    this.highlight.style.transform = `translate(${-left}px, ${-top}px)`;
    this.syncErrorBand();
  }

  syncErrorBand() {
    if (!this.errorBand) return;
    if (!this.errorLine) {
      this.errorBand.classList.remove('visible');
      return;
    }
    const y = this.padTop + (this.errorLine - 1) * this.lineHeight - this.textarea.scrollTop;
    this.errorBand.style.top = `${y}px`;
    this.errorBand.style.height = `${this.lineHeight}px`;
    this.errorBand.classList.add('visible');
  }
}
