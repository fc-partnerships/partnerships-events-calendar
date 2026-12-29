/**
 * Partnerships Events Calendar: web app and Partnerships Ops sync (CR-12, UC 22).
 *
 * Partnerships Ops is a Claude artifact, which an Apps Script cannot open. So the work is split in two, with a private
 * Google Sheet in between:
 *   - This script runs every 5 minutes. It compares the web app with the last copy of Partnerships Ops, decides what should
 *     change where, saves simple changes in the web app, and lists the updates for Ops on the "To Ops" tab.
 *   - A scheduled Claude task runs three times on workdays. It applies those updates in Partnerships Ops, writes the results,
 *     and copies the Ops events back to the Sheet. It only moves values; every rule is in this file.
 *
 * Rules (FR-80 to FR-86): each detail is compared with what both sides last agreed on, so it is clear which side changed.
 * If both changed, the web app wins. A new team, a status change and anything unclear from Ops waits for an admin.
 * The sync never deletes an event, never assigns a team and never sends an email.
 *
 * Its only secret, OPS_TOKEN, is in Script Properties: never share it or put it in the repository.
 * Run in this order: setUp, then the Claude task once, then preview (changes nothing), then turnOn. See README.md.
 */

const SUPABASE_URL = 'https://xwsyopnrlkojrhkntens.supabase.co';
const SUPABASE_KEY = 'sb_publishable_hu3t8a9ZXUn5H2W5gOcoBw_C74CkdlS'; // public, the same one the web app uses
const SHEET_NAME = 'Partnerships Ops sync (admins only)';
const RUN_MINUTES = 30;   // a Claude run that started this long ago and never finished has stopped
const KEEP_DAYS = 30;     // finished rows are cleared after this
const OTHER = '(other text)';          // the task writes this instead of team text that is not a team name (NFR-45)
const SKIPPED = 'Skipped: cancelled';
const VISAYAS = ['Western Visayas (Iloilo, Bacolod)', 'Cebu', 'Other Visayas'];
const REGIONS = ['Metro Manila', 'North Luzon', 'Central Luzon', 'South Luzon', 'Mindanao', 'Online'].concat(VISAYAS);
const FIELDS = ['name', 'dates', 'region', 'type', 'status', 'team', 'assign_by'];

const TABS = {
  'To Ops':   ['id', 'state', 'action', 'ops_id', 'event_id', 'expect', 'set', 'old_brackets', 'what', 'made_at', 'done_at', 'note', 'agreed'],
  'Results':  ['id', 'result', 'note', 'at'],
  'Ops copy': ['ops_id', 'event', 'start', 'end', 'region', 'type', 'status', 'team', 'assign_by', 'source'],
  'Runs':     ['run_id', 'started_at', 'finished_at', 'outcome', 'applied', 'skipped', 'errors', 'copied', 'highest_id', 'note'],
  'Last copy': ['ops_id', 'event', 'start', 'end', 'region', 'type', 'status', 'team', 'assign_by', 'source'],
  'Teams':    ['team'], // the names the Claude task may copy from the team field of Ops
};

// ---------------------------------------------------------------- run these by hand

/** Makes the private Sheet, or repairs its tabs. Safe to run again. Changes nothing in the web app or in Ops. */
function setUp() {
  const data = rpc_('ops_export', { p_token: token_() }); // checks the token first
  let id = prop_('SHEET_ID');
  if (!id) {
    id = Drive.Files.create({ name: SHEET_NAME, mimeType: 'application/vnd.google-apps.spreadsheet' }, null, { fields: 'id', ignoreDefaultVisibility: true }).id;
    PropertiesService.getScriptProperties().setProperty('SHEET_ID', id);
  }
  const book = SpreadsheetApp.openById(id);
  Object.keys(TABS).forEach(function (name) {
    const tab = book.getSheetByName(name) || book.insertSheet(name), cols = TABS[name].length;
    tab.getRange(1, 1, tab.getMaxRows(), Math.max(cols, 1)).setNumberFormat('@'); // plain text: no date or formula is made of a name
    tab.getRange(1, 1, 1, cols).setValues([TABS[name]]).setFontWeight('bold');
    tab.setFrozenRows(1);
  });
  book.getSheets().forEach(function (s) { if (!TABS[s.getName()] && book.getSheets().length > 1 && s.getLastRow() === 0) book.deleteSheet(s); });
  saveTeams_(book, data.teams);
  checkPrivate_(id);
  console.log('The Sheet is ready: https://docs.google.com/spreadsheets/d/' + id + '\nShare it only with the other admin. Next: run the Claude task once, then preview.');
}

/** Shows what the next runs would do. Writes nothing anywhere. */
function preview() {
  const s = read_(), p = plan_(s);
  const title = {}; s.data.events.forEach(function (e) { title[e.event_id] = e.title; });
  const line = function (h, l) { return h + ' (' + l.length + ')' + (l.length ? ':\n  - ' + l.join('\n  - ') : ''); };
  console.log([
    (s.fresh || s.copy).length ? 'Last copy of Partnerships Ops: ' + (s.fresh || s.copy).length + ' events.' : 'There is no copy of Partnerships Ops yet. Run the Claude task once first.',
    line('Sent to Partnerships Ops', p.rows.map(function (r) { return r.what; })),
    line('Changed in the web app', p.changes.map(function (c) { return title[c.event_id] + ', ' + c.field + ': ' + c.was + ' → ' + c.value; })),
    line('For an admin on the Approvals page', p.asks.map(function (a) { return title[a.event_id] + ', ' + a.kind + ': Ops says ' + (a.ops_value || '(nothing)') + ' (' + a.ops_id + ')'; })),
    line('New finds', p.finds.map(function (f) { return f.ops_id + ' ' + f.title; })),
    'Nothing was changed. If this looks right, run turnOn.'].join('\n'));
}

/** Starts the sync: every 5 minutes. */
function turnOn() {
  if (!read_().copy.length && !lastRun_(book_())) throw new Error('Run the Claude task once first, so there is a copy of Partnerships Ops to compare with.');
  if (!triggers_().length) ScriptApp.newTrigger('syncOps').timeBased().everyMinutes(5).create();
  console.log('The sync is on and runs every 5 minutes. The Claude task carries the updates to Partnerships Ops.');
}

/** Stops the sync, and takes back the updates that were not sent yet. Run turnOn to start again: nothing is lost. */
function turnOff() {
  triggers_().forEach(function (t) { ScriptApp.deleteTrigger(t); });
  const tab = book_().getSheetByName('To Ops'), rows = table_(tab);
  rows.forEach(function (r) { if (r.state === 'waiting') r.state = 'replaced'; });
  save_(tab, 'To Ops', rows);
  console.log('The sync is off. Switch the Claude task off too, so that it does not use your plan.');
}

/** Shows if the sync is on, the last Claude run, and what is waiting. Changes nothing. */
function checkStatus() {
  const b = book_(), r = lastRun_(b), n = table_(b.getSheetByName('To Ops')).filter(function (x) { return x.state === 'waiting'; }).length;
  console.log('The sync is ' + (triggers_().length ? 'ON' : 'OFF') + '. Updates waiting for the Claude task: ' + n + '. '
    + (r ? 'Last Claude run: started ' + r.started_at + ', ' + r.outcome + ', ' + (r.applied || 0) + ' applied, ' + (r.skipped || 0) + ' skipped, ' + (r.errors || 0) + ' failed. ' + r.note : 'The Claude task has not run yet.'));
}

// ---------------------------------------------------------------- the 5-minute trigger calls this

function syncOps() {
  const lock = LockService.getScriptLock();
  if (!lock.tryLock(1000)) return; // a run is still going
  try {
    const s = read_();
    if (s.busy) return; // the Claude task is working on the Sheet
    const p = plan_(s);
    const out = rpc_('ops_apply', { p_token: token_(), p: { seen: p.seen, links: p.links, changes: p.changes, clear: p.clear, asks: p.asks, finds: p.finds, finds_gone: p.finds_gone, log: p.log, run: p.run } });
    // Only now the Sheet: if saving in the database failed, everything is worked out again in 5 minutes.
    const now = stamp_();
    s.rows.forEach(function (r) { const d = p.done[r.id]; if (d) { r.state = d.result; r.note = d.note; r.done_at = now; } });
    const keep = {}; p.rows.forEach(function (r) { keep[r.key] = r; });
    s.rows.forEach(function (r) {
      if (r.state !== 'waiting') return;
      const k = key_(r); if (keep[k]) delete keep[k]; else { r.state = 'replaced'; r.done_at = now; }
    });
    let n = s.rows.reduce(function (m, r) { return Math.max(m, Number(String(r.id).replace(/\D/g, '')) || 0); }, Number(prop_('LAST_ROW') || 0));
    p.rows.forEach(function (r) {
      if (!keep[r.key]) return;
      s.rows.push({ id: 'U' + (++n), state: 'waiting', action: r.action, ops_id: r.ops_id, event_id: r.event_id, expect: JSON.stringify(r.expect), set: JSON.stringify(r.set),
        old_brackets: r.old_brackets.length ? JSON.stringify(r.old_brackets) : '', what: r.what, made_at: now, done_at: '', note: '', agreed: JSON.stringify(r.agreed) });
    });
    PropertiesService.getScriptProperties().setProperty('LAST_ROW', String(n));
    const old = Utilities.formatDate(new Date(Date.now() - KEEP_DAYS * 864e5), 'Asia/Manila', 'yyyy-MM-dd');
    save_(s.book.getSheetByName('To Ops'), 'To Ops', s.rows.filter(function (r) { return r.state === 'waiting' || r.made_at >= old; }));
    saveTeams_(s.book, s.data.teams);
    if (p.copyChanged) save_(s.book.getSheetByName('Last copy'), 'Last copy', p.copy);
    if (Object.keys(p.done).length) save_(s.book.getSheetByName('Results'), 'Results', []);
    if (p.run) PropertiesService.getScriptProperties().setProperty('LAST_RUN', p.run.run_id);
    if (p.run || out.changes || out.asks || out.finds || out.errors) console.log(JSON.stringify(out) + (p.run ? ' Claude run ' + p.run.run_id + ': ' + p.run.outcome : ''));
  } finally {
    lock.releaseLock();
  }
}

// ---------------------------------------------------------------- reading

function read_() {
  const book = book_(), data = rpc_('ops_export', { p_token: token_() });
  const run = lastRun_(book), age = run ? (Date.now() - when_(run.started_at)) / 6e4 : 0;
  const s = { book: book, data: data, busy: !!run && run.outcome === 'running' && age < RUN_MINUTES, run: null,
    rows: table_(book.getSheetByName('To Ops')), results: table_(book.getSheetByName('Results')), copy: table_(book.getSheetByName('Last copy')), fresh: null,
    highest: 0 };
  if (run && !s.busy && run.run_id !== prop_('LAST_RUN')) {
    const fresh = table_(book.getSheetByName('Ops copy')).filter(function (r) { return /^E\d+$/.test(r.ops_id); });
    const complete = run.outcome === 'ok' && Number(run.copied) === fresh.length && fresh.length > 0;
    s.run = { run_id: run.run_id, ok: complete || run.outcome === 'waited', outcome: run.outcome === 'running' ? 'stopped' : run.outcome === 'ok' && !complete ? 'problem' : run.outcome,
      finished: run.finished_at || run.started_at, applied: Number(run.applied) || 0, skipped: Number(run.skipped) || 0, errors: Number(run.errors) || 0,
      note: run.outcome === 'ok' && !complete ? 'The copy of Partnerships Ops was not complete (' + fresh.length + ' of ' + run.copied + ').' : run.outcome === 'running' ? 'The Claude task stopped halfway.' : run.note };
    if (complete) s.fresh = fresh;
    if (complete && /^E\d+$/.test(run.highest_id)) PropertiesService.getScriptProperties().setProperty('HIGHEST', run.highest_id.slice(1));
  }
  s.highest = Number(prop_('HIGHEST') || 0);
  return s;
}

// ---------------------------------------------------------------- the rules. From here to "Google" nothing is read or written.

/** Works out everything for one run. s: data from the database, rows and results of the Sheet, the last copy, and a fresh one if there is. */
function plan_(s) {
  const d = s.data, out = { seen: [], links: [], changes: [], clear: [], asks: [], finds: [], finds_gone: [], log: [], run: s.run, rows: [], done: {}, copyChanged: !!s.fresh };
  const byId = {}; (s.fresh || s.copy).forEach(function (o) { byId[o.ops_id] = Object.assign({}, o); });
  const ev = {}; d.events.forEach(function (e) { ev[e.event_id] = e; e.link = e.link ? { ops_id: e.link.ops_id, web: Object.assign({}, e.link.web), ops: Object.assign({}, e.link.ops), sig: e.link.sig } : null; });
  const patch = {}, linked = {}; d.linked.forEach(function (id) { linked[id] = true; });
  const agree = function (e, web, ops, opsId) { // both sides agree on these details now
    const x = patch[e.event_id] || (patch[e.event_id] = { event_id: e.event_id, ops_id: null, web: {}, ops: {} });
    Object.assign(x.web, web); Object.assign(x.ops, ops); if (opsId) x.ops_id = opsId;
    Object.assign(e.link.web, web); Object.assign(e.link.ops, ops);
  };

  // 1. What the Claude task did with the updates it was given.
  const results = {}; s.results.forEach(function (r) { results[r.id] = r; });
  s.rows.forEach(function (r) {
    const x = results[r.id]; if (!x || (r.state !== 'waiting' && r.state !== 'replaced')) return;
    const res = /^(done|already|skipped)$/.test(x.result) ? x.result : 'error', e = ev[r.event_id], good = res === 'done' || res === 'already';
    out.done[r.id] = { result: res, note: x.note };
    if (res === 'done') out.log.push({ action: r.action === 'add' ? 'add' : 'send', event_id: r.event_id, ops_id: r.ops_id, what: r.what });
    if (res === 'error') out.log.push({ action: 'send', event_id: r.event_id, ops_id: r.ops_id, what: r.what, ok: false, error: x.note });
    if (!good) return;
    const set = parse_(r.set), a = parse_(r.agreed);
    (a.lost || []).forEach(function (l) { out.log.push({ action: 'kept', event_id: r.event_id, ops_id: r.ops_id, what: l }); });
    if (!s.fresh) { // the copy is older than this update: bring it up to date
      const o = byId[r.ops_id] || (byId[r.ops_id] = { ops_id: r.ops_id, event: '', start: '', end: '', region: '', type: '', status: '', team: '', assign_by: '', source: '' });
      Object.keys(set).forEach(function (k) { o[k] = k === 'event' ? main_(set[k]) : set[k]; }); out.copyChanged = true;
    }
    if (!e || (e.link && e.link.ops_id && e.link.ops_id !== r.ops_id)) return;
    if (!e.link || !e.link.ops_id) { if (r.action !== 'add') return; e.link = { ops_id: r.ops_id, web: {}, ops: {}, sig: e.link ? e.link.sig : null }; linked[r.ops_id] = true; }
    agree(e, a.web || {}, a.ops || {}, r.action === 'add' ? r.ops_id : null);
  });

  // 2. Linked events, one detail at a time.
  const waiting = {}; d.waiting.forEach(function (w) { waiting[w.event_id + '|' + w.kind] = w; });
  const clear = function (e, kind) { if (waiting[e.event_id + '|' + kind]) { out.clear.push({ event_id: e.event_id, kind: kind }); delete waiting[e.event_id + '|' + kind]; } };
  const ask = function (e, opsId, kind, web, ops) { out.asks.push({ event_id: e.event_id, ops_id: opsId, kind: kind, web_value: web, ops_value: ops }); waiting[e.event_id + '|' + kind] = { ops_id: opsId }; };
  const haveCopy = Object.keys(byId).length > 0;
  d.events.forEach(function (e) {
    if (!e.link || !e.link.ops_id || !haveCopy) return;
    clear(e, 'same_event');
    const o = byId[e.link.ops_id];
    if (!o) { if (!waiting[e.event_id + '|missing']) ask(e, e.link.ops_id, 'missing', e.title, ''); return; }
    clear(e, 'missing');
    const m = compare_(webVal_(e), opsVal_(o), e.link, e.invites, d.teams, d.today);
    if (Object.keys(m.web).length || Object.keys(m.ops).length) agree(e, m.web, m.ops);
    m.clear.forEach(function (k) { clear(e, k); });
    m.changes.forEach(function (c) { out.changes.push({ event_id: e.event_id, field: c.field, was: c.was, value: c.value, ops_value: c.ops_value }); });
    m.asks.forEach(function (a) { ask(e, o.ops_id, a.kind, a.web, a.ops); });
    if (o.source !== 'webapp') m.set.source = 'webapp';
    if (Object.keys(m.set).length) out.rows.push(row_('update', o.ops_id, e, m));
  });

  // 3. The same event that is not linked yet: an admin confirms it first (FR-85).
  const notSame = {}; d.not_same.forEach(function (k) { notSame[k] = true; });
  const loose = Object.keys(byId).map(function (id) { return byId[id]; }).filter(function (o) { return !linked[o.ops_id] && (o.end || o.start) >= d.today; });
  const best = function (e) {
    return loose.filter(function (o) { return !notSame[e.event_id + '|' + o.ops_id]; }).map(function (o) { return { o: o, n: same_(e, o) }; })
      .filter(function (x) { return x.n > 0; }).sort(function (a, b) { return b.n - a.n; })[0];
  };
  const taken = {}, blocked = {};
  d.events.forEach(function (e) {
    if (e.link && (e.link.ops_id || e.link.web.left_out)) return;
    const b = haveCopy && !e.cancelled ? best(e) : null, w = waiting[e.event_id + '|same_event'];
    // An event that no team has yet matters only once Ops says Go. Before that, both sides are still thinking about it.
    if (!b || !(e.send || b.o.status === 'Go')) { if (w) clear(e, 'same_event'); return; }
    taken[b.o.ops_id] = true; blocked[e.event_id] = true;
    const says = b.o.event + ' (' + b.o.start + (b.o.end && b.o.end !== b.o.start ? ' to ' + b.o.end : '') + ')';
    if (!w || w.ops_id !== b.o.ops_id || w.ops_value !== says) ask(e, b.o.ops_id, 'same_event', e.title, says);
  });

  // 4. Events that Ops does not have yet (FR-80). The number is given here, so a repeated run cannot add one twice.
  let next = Object.keys(byId).reduce(function (m, id) { return Math.max(m, Number(id.slice(1))); }, s.highest);
  const before = {}; s.rows.forEach(function (r) { if (r.action === 'add' && r.state === 'waiting' && !out.done[r.id]) before[r.event_id] = r.ops_id; });
  const used = {}; Object.keys(before).forEach(function (k) { if (byId[before[k]] || Number(before[k].slice(1)) <= next) delete before[k]; else used[before[k]] = true; });
  d.events.forEach(function (e) {
    if (!haveCopy || !e.send || blocked[e.event_id] || (e.link && (e.link.ops_id || e.link.web.left_out))) return;
    const w = webVal_(e), se = w.dates.split('|'); let id = before[e.event_id];
    if (!id) { do { next++; } while (used['E' + next]); id = 'E' + next; used[id] = true; }
    const set = { event: e.title, start: se[0], end: se[1], region: opsRegion_(w.region), type: w.type === 'Member' ? 'Member' : 'Public', status: 'Go', team: w.team, assign_by: w.assign_by, source: 'webapp' };
    const o = { name: main_(e.title), dates: w.dates, region: set.region, type: set.type, status: 'Go', team: w.team, assign_by: w.assign_by };
    out.rows.push(row_('add', id, e, { set: set, expect: {}, brackets: [], lost: [], agreedWeb: w, agreedOps: o }));
  });

  // 5. New Go events in Ops become finds (FR-83).
  const go = {}; loose.forEach(function (o) { if (o.status === 'Go' && !taken[o.ops_id] && /^\d{4}-\d\d-\d\d$/.test(o.start)) go[o.ops_id] = o; });
  const have = {}; d.finds.forEach(function (f) { have[f.ops_id] = f; });
  Object.keys(go).forEach(function (id) {
    const o = go[id], f = { ops_id: id, title: o.event || id, start: o.start, end: o.end || o.start, region: REGIONS.indexOf(o.region) >= 0 ? o.region : '', type: o.type === 'Member' ? 'Member' : 'Public' }, h = have[id];
    if (!h || (h.status === 'new' && (h.title !== f.title || h.start !== f.start || h.end !== f.end || (h.region || '') !== f.region || h.type !== f.type))) out.finds.push(f);
  });
  if (haveCopy) d.finds.forEach(function (f) { if (f.status === 'new' && !go[f.ops_id]) out.finds_gone.push(f.ops_id); });

  out.links = Object.keys(patch).map(function (k) { return patch[k]; });
  const touched = {}; [out.links, out.changes, out.clear, out.asks].forEach(function (l) { l.forEach(function (x) { touched[x.event_id] = true; }); });
  const sig = {}; d.events.forEach(function (e) { sig[e.event_id] = e.link ? e.link.sig : null; });
  out.seen = Object.keys(touched).map(function (k) { return { event_id: k, sig: sig[k] || null }; });
  out.copy = Object.keys(byId).map(function (k) { return byId[k]; });
  return out;
}

/** One linked event: which side changed each detail since both last agreed, and what to do about it. */
function compare_(w, o, link, invites, teams, today) {
  const m = { set: {}, expect: {}, brackets: [], lost: [], agreedWeb: {}, agreedOps: {}, web: {}, ops: {}, changes: [], asks: [], clear: [] };
  const push = function (f, want, lost) {
    if (f === 'name') { m.set.event = w.name; m.expect.event = o.name; m.brackets = brackets_(link.web.name).filter(function (b) { return brackets_(w.name).indexOf(b) < 0; }); }
    else if (f === 'dates') { const n = want.split('|'), p = o.dates.split('|'); m.set.start = n[0]; m.set.end = n[1]; m.expect.start = p[0]; m.expect.end = p[1]; }
    else { m.set[f] = want; m.expect[f] = o[f]; }
    if (lost && o[f]) m.lost.push(f + ': ours ' + (want || '(empty)') + ', Partnerships Ops had ' + o[f].replace('|', ' to '));
    m.agreedWeb[f] = w[f]; m.agreedOps[f] = want;
  };
  FIELDS.forEach(function (f) {
    const kind = f === 'type' || f === 'assign_by' ? null : f, want = toOps_(f, w, o);
    const first = !(f in link.web) && !(f in link.ops), wc = w[f] !== link.web[f], oc = o[f] !== link.ops[f];
    if (!first && !wc && !oc) return;
    const agreed = function () { m.web[f] = w[f]; m.ops[f] = o[f]; if (kind) m.clear.push(kind); };
    // The Sheet has no bracketed text, so a change in the web app's own brackets is sent even when the rest is the same.
    const own = f === 'name' && (first || wc) && brackets_(w.name).join() !== brackets_(link.web.name).join();
    if (want === o[f] && !own) return agreed();
    // Just linked: the web app wins, but an empty team is not an answer yet, so a team in Ops counts as a change from Ops.
    if (first ? !(f === 'team' && w.team === '') : wc) { push(f, want, first || oc); if (kind) m.clear.push(kind); return; }
    const r = toWeb_(f, w, o, teams, today);
    if (r.value !== undefined && !(invites && kind)) { m.changes.push({ field: f, was: w[f], value: r.value, ops_value: o[f] }); if (kind) m.clear.push(kind); }
    else if (r.value !== undefined || r.ask) { m.asks.push({ kind: kind, web: f === 'status' ? w.team : w[f], ops: r.value !== undefined ? r.value : o[f] }); if (first) m.web[f] = w[f]; m.ops[f] = o[f]; }
    else if (r.back) push(f, want, true);
    else { if (first) m.web[f] = w[f]; m.ops[f] = o[f]; if (kind) m.clear.push(kind); }
  });
  return m;
}

/** What Ops should say for a detail, given the web app and what Ops says now. */
function toOps_(f, w, o) {
  if (f === 'name') return main_(w.name);
  if (f === 'region') return opsRegion_(w.region);
  if (f === 'type') return o.type === 'Government' ? 'Government' : w.type === 'Member' ? 'Member' : 'Public';
  if (f === 'status') return w.status === 'Go' ? 'Go' : o.status;
  return w[f];
}

/** A detail that changed in Ops: {value} to save it, {ask} for an admin, {back} to send ours again, or nothing to do. */
function toWeb_(f, w, o, teams, today) {
  if (f === 'name') return o.name ? { value: [o.name].concat(brackets_(w.name)).join(' ').slice(0, 200) } : { back: true };
  if (f === 'dates') {
    const p = o.dates.split('|');
    return date_(p[0]) && date_(p[1]) && p[1] >= p[0] && p[0] >= today ? { value: o.dates } : { ask: true };
  }
  if (f === 'region') return REGIONS.indexOf(o.region) >= 0 ? { value: o.region } : { ask: true };
  if (f === 'type') return o.type === 'Member' || o.type === 'Public' ? { value: o.type } : { back: true };
  if (f === 'status') return w.status === 'Go' ? { ask: true } : {};
  if (f === 'team') {
    if (/^Skipped/i.test(o.team) || o.team === '') return w.team && w.team !== SKIPPED ? { ask: true } : {};
    return { ask: true }; // another team, Partnerships, or text that is not a team name
  }
  return { back: true }; // only the web app works out the assign-by date
}

function webVal_(e) {
  return { name: e.title, dates: e.start + '|' + e.end, region: e.region, type: e.type, status: e.team && !e.cancelled ? 'Go' : 'any', team: e.team, assign_by: e.assign_by };
}
function opsVal_(o) {
  return { name: o.event, dates: o.start + '|' + (o.end || o.start), region: o.region, type: o.type, status: o.status, team: o.team, assign_by: o.assign_by };
}
function opsRegion_(r) { return VISAYAS.indexOf(r) >= 0 ? 'Visayas' : r === 'Online' ? 'Metro Manila' : r; }
/** The text in round brackets. In Ops it can hold amounts and notes, so it never leaves Ops (NFR-45). */
function brackets_(s) { return (String(s || '').match(/\([^()]*\)/g) || []).map(function (x) { return x.trim(); }); }
function main_(s) { return String(s || '').replace(/\([^()]*\)/g, ' ').replace(/\s+/g, ' ').trim(); }
function date_(s) { const t = /^\d{4}-\d\d-\d\d$/.test(s) ? new Date(s + 'T00:00:00Z') : null; return !!t && !isNaN(t) && t.toISOString().slice(0, 10) === s; }
function words_(t) { return main_(t).toLowerCase().replace(/\[[^\]]*\]/g, ' ').replace(/\b20\d\d\b/g, ' ').split(/[^a-z0-9]+/).filter(function (w) { return w.length > 2 && ['the', 'and', 'for', 'with'].indexOf(w) < 0; }); }
/** How sure it is that two events are the same: 0 for no. A similar name, and start dates within 3 days. */
function same_(e, o) {
  if (!date_(o.start)) return 0;
  const days = Math.abs(new Date(e.start) - new Date(o.start)) / 864e5; if (days > 3) return 0;
  const a = words_(e.title), b = words_(o.event); if (!a.length || !b.length) return 0;
  const n = a.filter(function (w, i) { return b.indexOf(w) >= 0 && a.indexOf(w) === i; }).length / Math.min(a.length, b.length);
  return n >= 0.5 ? n - days / 100 : 0;
}

function row_(action, opsId, e, m) {
  const show = function (v) { return v === '' || v === undefined ? '(empty)' : v; };
  const what = action === 'add' ? opsId + ' added: ' + m.set.event + ', ' + m.set.start + ', ' + show(m.set.team)
    : opsId + ' ' + Object.keys(m.set).map(function (k) { return k + ': ' + (k in m.expect ? show(m.expect[k]) + ' → ' : '') + show(m.set[k]); }).join('; ');
  const r = { action: action, ops_id: opsId, event_id: e.event_id, expect: m.expect, set: m.set, old_brackets: m.brackets || [], what: what.slice(0, 500), agreed: { web: m.agreedWeb, ops: m.agreedOps, lost: m.lost } };
  r.key = key_({ action: action, ops_id: opsId, event_id: e.event_id, expect: JSON.stringify(m.expect), set: JSON.stringify(m.set) });
  return r;
}
function key_(r) { return [r.action, r.ops_id, r.event_id, r.expect, r.set].join('|'); }
function parse_(s) { try { return JSON.parse(s || '{}') || {}; } catch (err) { return {}; } }

// ---------------------------------------------------------------- Google

function book_() {
  const id = prop_('SHEET_ID');
  if (!id) throw new Error('There is no Sheet yet. Run setUp first.');
  checkPrivate_(id);
  return SpreadsheetApp.openById(id);
}

/** Stops if the Sheet is open to a whole company, a group or anyone with the link, instead of to named people (NFR-45). */
function checkPrivate_(id) {
  const open = (Drive.Permissions.list(id, { fields: 'permissions(type)' }).permissions || []).filter(function (p) { return p.type !== 'user'; });
  if (open.length) throw new Error('The sync Sheet is shared more widely than named people. Open it, click Share, and set General access to Restricted.');
}

/** A tab as a list of objects, everything as text. */
function table_(tab) {
  if (!tab) throw new Error('A tab of the sync Sheet is missing. Run setUp.');
  const v = tab.getDataRange().getDisplayValues(), head = v[0] || [];
  return v.slice(1).filter(function (r) { return r[0] !== ''; }).map(function (r) { const o = {}; head.forEach(function (h, i) { if (h) o[h] = String(r[i]).trim(); }); return o; });
}

function save_(tab, name, rows) {
  const cols = TABS[name], n = tab.getLastRow();
  if (rows.length + 1 > tab.getMaxRows()) tab.insertRowsAfter(tab.getMaxRows(), rows.length + 1 - tab.getMaxRows());
  if (rows.length) tab.getRange(2, 1, rows.length, cols.length).setNumberFormat('@').setValues(rows.map(function (r) { return cols.map(function (c) { return r[c] === undefined || r[c] === null ? '' : String(r[c]); }); }));
  if (n > rows.length + 1) tab.getRange(rows.length + 2, 1, n - rows.length - 1, cols.length).clearContent();
}

function saveTeams_(book, teams) {
  const tab = book.getSheetByName('Teams'), now = table_(tab).map(function (r) { return r.team; });
  if (now.join('|') !== teams.join('|')) save_(tab, 'Teams', teams.map(function (t) { return { team: t }; }));
}

function lastRun_(book) { const r = table_(book.getSheetByName('Runs')); return r[r.length - 1] || null; }
/** "2027-01-12 12:20" in Manila time. */
function when_(s) { const m = String(s).match(/^(\d{4}-\d\d-\d\d)[ T](\d\d:\d\d)/); return m ? new Date(m[1] + 'T' + m[2] + ':00+08:00').getTime() : 0; }
function stamp_() { return Utilities.formatDate(new Date(), 'Asia/Manila', 'yyyy-MM-dd HH:mm'); }
function triggers_() { return ScriptApp.getProjectTriggers().filter(function (t) { return t.getHandlerFunction() === 'syncOps'; }); }
function prop_(k) { return PropertiesService.getScriptProperties().getProperty(k); }

function token_() {
  const t = (prop_('OPS_TOKEN') || '').trim();
  if (!t) throw new Error('OPS_TOKEN is missing in Script Properties.');
  return t;
}

function rpc_(fn, body) {
  const r = UrlFetchApp.fetch(SUPABASE_URL + '/rest/v1/rpc/' + fn, {
    method: 'post', contentType: 'application/json', headers: { apikey: SUPABASE_KEY, Authorization: 'Bearer ' + SUPABASE_KEY },
    payload: JSON.stringify(body), muteHttpExceptions: true,
  });
  const status = r.getResponseCode(), text = r.getContentText();
  if (status >= 300) {
    let m = ''; try { m = JSON.parse(text).message; } catch (err) { /* not JSON */ }
    if (m === 'Not allowed.') m = 'The sync token is wrong. Run select public.new_ops_token(); in Supabase and update OPS_TOKEN.';
    throw new Error('Supabase answered ' + status + ': ' + (m || 'no details'));
  }
  return text ? JSON.parse(text) : null;
}
