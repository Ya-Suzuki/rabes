// トップページの右側。シャード Ractor（箱）に載ったアクター（点）と、追記されていくイベントログ。
// - 作成イベント（ItemListed / AccountOpened）のときだけアクターが増える。置き場所はストリームIDのハッシュ
// - 状態はイベントを先頭から当てはめた結果（APPLY）。選んだ集約を時間軸で好きな時点に戻せる
// - 文言は data-i18n（_data/landing.yml の demo）から取る
(() => {
const demo = document.querySelector('.demo'); if (!demo) return;
const T = JSON.parse(demo.dataset.i18n);
const $ = id => document.getElementById(id);
const rowsEl = $('rows'), rEl = $('ractors');
const CORES = Math.min(8, Math.max(2, navigator.hardwareConcurrency || 4));
rEl.style.setProperty('--n', CORES);
const ractors = Array.from({ length: CORES }, (_, i) => {
  const el = document.createElement('div'); el.className = 'ractor';
  el.innerHTML = `<div class="ractor-head"><span>RACTOR ${i}</span><b>0</b></div><div class="pool"></div>`; rEl.append(el);
  return { el, pool: el.querySelector('.pool'), count: el.querySelector('b'), n: 0 };
});
const fr = x => x - Math.floor(x);
const hash = s => { let h = 2166136261; for (const ch of s) h = Math.imul(h ^ ch.charCodeAt(0), 16777619); return h >>> 0; };
const hex = () => Math.floor(Math.random() * 65536).toString(16).padStart(4, '0');
const pick = a => a[Math.floor(Math.random() * a.length)];
const between = (lo, hi, step) => Math.floor(Math.random() * (hi - lo) / step) * step + lo;
const fmt = n => n.toLocaleString('en');
const NAMES = ['aoi', 'ren', 'mio', 'sora', 'haru', 'yui', 'kai', 'rin'];

// The aggregates: state is only ever a fold of their events
const APPLY = {
  ItemListed:     (s, d) => ({ kind: 'auction', price: d.start, leader: null, status: 'open' }),
  BidPlaced:      (s, d) => ({ ...s, price: d.amount, leader: d.bidder }),
  AuctionClosed:  (s, d) => ({ ...s, status: s.leader ? 'sold' : 'unsold' }),
  AccountOpened:  (s, d) => ({ kind: 'account', owner: d.owner, balance: 0 }),
  MoneyDeposited: (s, d) => ({ ...s, balance: s.balance + d.amount }),
  MoneyWithdrawn: (s, d) => ({ ...s, balance: s.balance - d.amount }),
};
const stateAt = (st, n) => st.events.slice(0, n).reduce((s, e) => APPLY[e.type](s, e.data), {});
const show = e => `${e.type} { ${Object.entries(e.data).map(([k, v]) => `${k}: ${typeof v === 'number' ? fmt(v) : JSON.stringify(v)}`).join(', ')} }`;

const streams = [], byId = {}; let pos = 0;
function spawn(id) {
  const ri = hash(id) % CORES, r = ractors[ri], k = r.n++ + ri * 37 + 3;
  const d = document.createElement('i'); d.className = 'dot new';
  d.style.left = (4 + fr(.5 + k * .7548776662) * 92) + '%'; d.style.top = (6 + fr(.5 + k * .5698402910) * 88) + '%';
  r.pool.append(d); r.count.textContent = r.n; r.el.classList.toggle('dense', r.n > 40);
  const st = { id, events: [], state: {}, dot: d, open: true }; streams.push(st); byId[id] = st;
  d.onclick = () => select(st, true);
  return st;
}
function hit(st) { st.dot.classList.remove('new'); st.dot.classList.add('hit'); setTimeout(() => st.dot.classList.remove('hit'), 380); }

function decide() {
  if (streams.length < 3 || Math.random() < .14) {
    const auction = Math.random() < .65;
    const id = auction ? `auction-${hex()}` : `account-${between(1000, 9999, 1)}`;
    if (byId[id]) return null;
    return [spawn(id), auction ? { type: 'ItemListed', data: { start: between(500, 5000, 100) } }
                               : { type: 'AccountOpened', data: { owner: pick(NAMES) } }];
  }
  const open = streams.filter(s => s.open); if (!open.length) return null;
  // the selected auction gets a fair share of traffic so its history moves
  const st = selected && selected.open && Math.random() < .3 ? selected : open[Math.max(0, open.length - 1 - Math.floor(Math.pow(Math.random(), 2) * 30))];
  const s = st.state;
  if (s.kind === 'auction') {
    if (st.events.length > 5 && Math.random() < .05 * (st.events.length - 5)) return [st, { type: 'AuctionClosed', data: {} }];
    const bidder = pick(NAMES.filter(n => n !== s.leader));
    return [st, { type: 'BidPlaced', data: { bidder, amount: s.price + between(100, 1500, 100) } }];
  }
  if (s.balance >= 1000 && Math.random() < .5) return [st, { type: 'MoneyWithdrawn', data: { amount: between(1, Math.min(s.balance, 30000) / 1000 + 1, 1) * 1000 } }];
  return [st, { type: 'MoneyDeposited', data: { amount: between(1000, 30000, 1000) } }];
}

function append() {
  const d = decide(); if (!d) return;
  const [st, ev] = d, create = st.events.length === 0;
  st.events.push(ev); st.state = APPLY[ev.type](st.state, ev.data); pos++;
  if (ev.type === 'AuctionClosed') { st.open = false; setTimeout(() => st.dot.classList.add('closed'), 400); }
  if (!create) hit(st);
  const r = document.createElement('div'); r.className = 'row' + (create ? ' create' : '') + (st === selected ? ' sel' : '');
  r.dataset.id = st.id; r.onclick = () => select(st, true);
  r.innerHTML = `<span class="mk">${create ? '+' : ''}</span><span class="pos">#${String(pos).padStart(6, '0')}</span><span class="st">${st.id}</span><span class="ev">${show(ev)}</span><span class="v">v${st.events.length}</span>`;
  rowsEl.append(r); while (rowsEl.children.length > 40) rowsEl.firstChild.remove();
  if (st === selected) render();
  autoPick();
}
(function loop() { const burst = Math.random() < .12 ? 3 : 1; for (let i = 0; i < burst; i++) setTimeout(append, i * 70); setTimeout(loop, 300 + Math.random() * 500); })();

// --- the replay panel follows whichever aggregate is selected
let selected = null, cursor = null, userPicked = false, switchAt = 0, shown = 0;
function select(st, byUser) {
  if (byUser) userPicked = true;
  if (selected) selected.dot.classList.remove('sel');
  selected = st; cursor = null; st.dot.classList.add('sel');
  for (const r of rowsEl.children) r.classList.toggle('sel', r.dataset.id === st.id);
  render(true);
}
function autoPick() {
  if (userPicked) return;
  if (selected && selected.open) return;
  if (selected && !switchAt) { switchAt = performance.now() + 2600; return; }
  if (selected && performance.now() < switchAt) return;
  const next = streams.filter(s => s.open && s.state.kind === 'auction').pop();
  if (next) { switchAt = 0; select(next, false); }
}
const track = $('track'); let nodes = [];
function render(jump) {
  const st = selected, len = st.events.length, n = cursor ?? len, s = stateAt(st, n);
  $('ttId').textContent = st.id;
  const mode = $('ttMode'); mode.classList.toggle('live', cursor === null);
  mode.textContent = cursor === null ? T.live : T.latest;
  $('ttWhen').textContent = `v${n}`;
  if (s.kind === 'auction') {
    $('ttMeta').innerHTML = `${s.leader ? `<b>${s.leader}</b>` : `<span class="none">${T.no_bids}</span>`}<span class="chip${s.status === 'sold' ? ' done' : ''}">${T[s.status]}</span>`;
    tween(s.price, jump);
  } else {
    $('ttMeta').innerHTML = `<b>${s.owner}</b><span class="chip">${T.account}</span>`;
    tween(s.balance, jump);
  }
  const value = x => x.kind === 'auction' ? x.price : x.balance, prev = n > 1 ? stateAt(st, n - 1) : null;
  const dv = prev && value(prev) !== undefined ? value(s) - value(prev) : 0, dEl = $('ttDelta');
  dEl.textContent = dv ? (dv > 0 ? '+' : '−') + fmt(Math.abs(dv)) : ''; dEl.className = 'delta ' + (dv > 0 ? 'up' : 'down');
  $('ttFold').innerHTML = `apply_event <em>× ${n}</em>`;
  $('ttEv').innerHTML = `<span>v${n}</span>${show(st.events[n - 1])}`;
  track.classList.toggle('dense', len > track.clientWidth / 22);
  while (nodes.length < len) { const d = document.createElement('i'); d.className = 'node'; track.append(d); nodes.push(d); }
  while (nodes.length > len) nodes.pop().remove();
  nodes.forEach((d, i) => {
    d.style.left = (len === 1 ? 0 : i / (len - 1) * 100) + '%';
    d.classList.toggle('first', i === 0); d.classList.toggle('on', i < n); d.classList.toggle('now', i === n - 1);
  });
  $('ttDone').style.width = (len === 1 ? 0 : (n - 1) / (len - 1) * 100) + '%';
}
function tween(to, jump) {
  if (jump) { shown = to; $('ttPrice').textContent = '¥' + fmt(to); return; }
  const from = shown, t0 = performance.now();
  (function f(now) { const k = Math.min(1, (now - t0) / 300), e = 1 - Math.pow(1 - k, 3); shown = Math.round(from + (to - from) * e);
    $('ttPrice').textContent = '¥' + fmt(shown); if (k < 1) requestAnimationFrame(f); })(t0);
}
$('ttMode').onclick = () => { if (cursor !== null) { cursor = null; render(); } };
let dragging = false;
function scrub(x) {
  const r = track.getBoundingClientRect(), len = selected.events.length;
  const n = Math.max(1, Math.min(len, Math.round((x - r.left) / r.width * (len - 1)) + 1));
  if (n !== (cursor ?? len)) { cursor = n; userPicked = true; render(); }
}
track.addEventListener('pointerdown', e => { if (!selected) return; dragging = true; track.setPointerCapture(e.pointerId); scrub(e.clientX); });
track.addEventListener('pointermove', e => dragging && scrub(e.clientX));
track.addEventListener('pointerup', () => { dragging = false; });
})();
