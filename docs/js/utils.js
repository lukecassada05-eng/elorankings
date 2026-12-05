/* ============================================================
   EloRankings — Shared JS (utils.js)
   Load this on every page. No dependencies.
   ============================================================ */
'use strict';

// ── CSV parser ────────────────────────────────────────────────
window.parseCSV = function(text) {
  const lines = text.trim().split('\n');
  if (lines.length < 2) return [];
  const headers = lines[0].split(',').map(h => h.trim().replace(/^"|"$/g, ''));
  return lines.slice(1).filter(l => l.trim()).map(line => {
    const vals = []; let cur = '', inQ = false;
    for (let i = 0; i < line.length; i++) {
      const ch = line[i];
      if (ch === '"') { inQ = !inQ; }
      else if (ch === ',' && !inQ) { vals.push(cur.trim()); cur = ''; }
      else { cur += ch; }
    }
    vals.push(cur.trim());
    const obj = {};
    headers.forEach((h, i) => {
      const v = (vals[i] || '').replace(/^"|"$/g, '');
      obj[h] = v === '' ? null : v;
    });
    return obj;
  });
};

// ── Fetch CSV with cache-busting ──────────────────────────────
window.fetchCSV = async function(path) {
  try {
    const res = await fetch(path + '?t=' + Date.now());
    if (!res.ok) throw new Error(res.status + ' ' + path);
    return window.parseCSV(await res.text());
  } catch(e) {
    console.warn('fetchCSV:', e.message);
    return null;
  }
};

// ── Number formatters ─────────────────────────────────────────
window.fmt = {
  elo:   v => v == null ? '—' : Number(v).toFixed(1),
  pct:   v => v == null ? '—' : (Number(v) * 100).toFixed(1) + '%',
  num:   v => v == null ? '—' : Math.round(Number(v)).toLocaleString(),
  maybe: v => (v == null || v === 'NA' || v === 'null' || v === '') ? '—' : v,
  date:  v => {
    if (!v) return '—';
    try { return new Date(v).toLocaleDateString(undefined, {month:'short',day:'numeric',hour:'2-digit',minute:'2-digit'}); }
    catch(_) { return v; }
  }
};

// ── Elo math ─────────────────────────────────────────────────
window.eloWinProb = function(eloA, eloB, hca = 0) {
  return 1 / (1 + Math.pow(10, (eloB - (eloA + hca)) / 400));
};

window.eloSpread = function(eloA, eloB, hca = 0, scale = 35) {
  return ((eloA + hca - eloB) / scale).toFixed(1);
};

window.eloBarWidth = function(elo, maxElo, minElo = 1400, maxW = 90) {
  const range = (maxElo - minElo) || 1;
  return Math.max(3, Math.min(maxW, ((elo - minElo) / range) * maxW));
};

// ── Sortable table ────────────────────────────────────────────
window.makeSortable = function(tableEl) {
  if (!tableEl) return;
  const ths = tableEl.querySelectorAll('thead th');
  let sortCol = null, sortDir = -1;

  ths.forEach((th, idx) => {
    const icon = document.createElement('span');
    icon.className = 'sort-icon'; icon.textContent = ' ↕';
    th.appendChild(icon);

    th.addEventListener('click', () => {
      if (sortCol === idx) sortDir *= -1;
      else { sortCol = idx; sortDir = -1; }

      ths.forEach(t => { t.classList.remove('sorted'); t.querySelector('.sort-icon').textContent = ' ↕'; });
      th.classList.add('sorted');
      th.querySelector('.sort-icon').textContent = sortDir === -1 ? ' ↓' : ' ↑';

      const tbody = tableEl.querySelector('tbody');
      const rows  = Array.from(tbody.querySelectorAll('tr'));
      rows.sort((a, b) => {
        const av = a.cells[idx]?.dataset.val ?? a.cells[idx]?.textContent ?? '';
        const bv = b.cells[idx]?.dataset.val ?? b.cells[idx]?.textContent ?? '';
        const an = parseFloat(av), bn = parseFloat(bv);
        if (!isNaN(an) && !isNaN(bn)) return (an - bn) * sortDir;
        return av.localeCompare(bv) * sortDir;
      });
      rows.forEach(r => tbody.appendChild(r));
    });
  });
};

// ── Live table search ─────────────────────────────────────────
window.makeSearchable = function(inputEl, tableEl) {
  if (!inputEl || !tableEl) return;
  inputEl.addEventListener('input', () => {
    const q = inputEl.value.toLowerCase().trim();
    tableEl.querySelectorAll('tbody tr').forEach(row => {
      row.style.display = row.textContent.toLowerCase().includes(q) ? '' : 'none';
    });
  });
};

// ── Tab switcher ──────────────────────────────────────────────
window.initTabs = function(tabsEl, panels) {
  // tabsEl: container with .tab buttons, data-tab attr
  // panels: { tabName: domElement }
  const tabs = tabsEl.querySelectorAll('.tab');
  tabs.forEach(tab => {
    tab.addEventListener('click', () => {
      tabs.forEach(t => t.classList.remove('active'));
      tab.classList.add('active');
      Object.values(panels).forEach(p => { if (p) p.hidden = true; });
      const panel = panels[tab.dataset.tab];
      if (panel) panel.hidden = false;
      tab.dispatchEvent(new CustomEvent('tabactivated', { bubbles: true }));
    });
  });
  if (tabs[0]) tabs[0].click();
};

// ── Toast ─────────────────────────────────────────────────────
window.toast = function(msg, ms = 2400) {
  let el = document.getElementById('_toast');
  if (!el) {
    el = document.createElement('div');
    el.id = '_toast'; el.className = 'toast';
    document.body.appendChild(el);
  }
  el.textContent = msg;
  el.classList.add('show');
  clearTimeout(el._t);
  el._t = setTimeout(() => el.classList.remove('show'), ms);
};

// ── Export current data as CSV download ───────────────────────
window.downloadCSV = function(data, filename, cols) {
  if (!data || !data.length) { toast('No data to export'); return; }
  const keys = cols || Object.keys(data[0]);
  const csv  = [keys.join(','), ...data.map(r => keys.map(k => {
    const v = r[k] ?? '';
    return String(v).includes(',') ? '"' + v + '"' : v;
  }).join(','))].join('\n');
  const a = document.createElement('a');
  a.href = URL.createObjectURL(new Blob([csv], { type: 'text/csv' }));
  a.download = filename;
  a.click();
  toast('Exported ' + data.length + ' rows');
};

// ── Build rankings table HTML ─────────────────────────────────
window.buildTable = function(rows_html, headers) {
  // headers: array of { label, type }
  const ths = headers.map(h =>
    `<th data-type="${h.type || 'string'}">${h.label}</th>`
  ).join('');
  return `<div class="table-wrap">
    <table class="tbl" id="mainTable">
      <thead><tr>${ths}</tr></thead>
      <tbody>${rows_html}</tbody>
    </table>
  </div>`;
};

// ── Set active nav link ───────────────────────────────────────
window.setNavActive = function() {
  const path = window.location.pathname;
  document.querySelectorAll('.nav-links a').forEach(a => {
    const href = a.getAttribute('href') || '';
    const name = href.split('/').pop().replace('.html','');
    if (name && path.includes(name)) a.classList.add('active');
  });
};

// ── Parse numeric fields on raw CSV rows ──────────────────────
window.coerceRow = function(r) {
  const elo          = parseFloat(r.elo)          || 0;
  const resume_score = parseFloat(r.resume_score) || 0;
  const win_pct      = parseFloat(r.win_pct)      || 0;
  // Use pr from CSV if available (R computes: Elo × win_pct^0.6 + √quality_resume)
  // Fall back to computing it client-side for sports that don't have a pr column
  const pr_csv = parseFloat(r.pr);
  // Sign-preserving sqrt: CBB's resume_score can now be negative (a bad
  // resume — see R/update_cbb.R's loss-penalty term), and Math.sqrt() of a
  // negative number is NaN in JS. Math.sign(x)*Math.sqrt(Math.abs(x)) keeps
  // this fallback from silently going NaN for any sport whose resume_score
  // can dip below 0, same reasoning as R's sign(net)*abs(net)^0.25.
  const signedSqrt = (x) => Math.sign(x) * Math.sqrt(Math.abs(x));
  const pr = !isNaN(pr_csv) && pr_csv > 0
    ? pr_csv
    : elo * Math.pow(Math.max(0.01, win_pct), 0.6) + signedSqrt(resume_score);
  // Rolling-checkpoint movement columns (added by R/elo_engine.R's attach_movers()).
  // Older CSVs written before that shipped won't have these — parseFloat(undefined)
  // is NaN, so elo_change/baseline_elo come through as null and callers fall back
  // to the 1500 season-start baseline until the next scheduled run backfills them.
  const elo_change_csv   = parseFloat(r.elo_change);
  const baseline_elo_csv = parseFloat(r.baseline_elo);
  // Pre-tournament Elo/Resume Score snapshot (added by R/update_cbb.R,
  // CBB-only) — the Bracketology tab uses these instead of the live/final
  // elo/resume_score, since a completed season's final numbers include
  // the NCAA Tournament itself, which the real committee never saw when
  // setting the field. Same graceful-degradation pattern as elo_change/
  // baseline_elo above: a CSV written before this shipped just won't have
  // the column, parseFloat(undefined) is NaN, and callers fall back to
  // the live elo/resume_score until the next scheduled run backfills it.
  const pre_tourney_elo_csv = parseFloat(r.pre_tourney_elo);
  const pre_tourney_rs_csv  = parseFloat(r.pre_tourney_resume_score);
  // Momentum (added by R/update_cbb.R, CBB-only): compares actual results
  // in a team's last 12 non-tournament games to what its season-long
  // pre-tournament Elo predicted against those specific opponents —
  // positive means recent results are outrunning the season rating,
  // negative means they're falling short. NA in the CSV (parses to null
  // here) when a team has fewer than 12 non-tournament games on record.
  // Always derived from non-tournament games only (see R/update_cbb.R's
  // pre_games), so a completed season's NCAA Tournament run never feeds
  // this number. Same graceful-degradation pattern as elo_change/
  // pre_tourney_elo above: a CSV written before this shipped just won't
  // have the column, parseFloat(undefined) is NaN, and
  // callers treat it as unavailable (null) rather than a real 0.
  const momentum_csv = parseFloat(r.momentum);
  // Luck (added by R/update_cbb.R, CBB-only): raw wins-above/below-expected,
  // where "expected" comes from a SEPARATE, opponent-adjusted scoring-margin
  // rating (never win/loss-driven, unlike Elo) run through a logistic curve
  // fit to this season's own games — the same spirit as KenPom's Luck
  // rating. Positive means the team has won more games than its margin
  // profile predicted (winning close games it "shouldn't"), negative means
  // fewer. Always over pre-tournament games only (regular season +
  // conference tournaments), same cutoff as momentum/pre_tourney_* above.
  // Same graceful-degradation pattern: a CSV written before this shipped
  // just won't have the column, parseFloat(undefined) is NaN, and callers
  // treat it as unavailable (null) rather than a real 0.
  const luck_csv = parseFloat(r.luck);
  // Non-conference record (added by R/update_cbb.R and R/update_cfb.R):
  // wins/losses from games where the two teams don't share a conference —
  // used by the "By Conference" tab so a team's record there reflects how
  // it did outside its own conference, not its whole-season record. Same
  // graceful-degradation pattern as elo_change/pre_tourney_elo above: a
  // CSV written before this shipped (or any sport whose R script doesn't
  // write it) just won't have the column, parseInt(undefined) is NaN, and
  // callers fall back to the whole-season wins/losses/record instead.
  // nonconf_record itself needs no numeric coercion — it's already a
  // "W-L" string, passed through unchanged via the ...r spread below.
  const nonconf_wins_csv   = parseInt(r.nonconf_wins);
  const nonconf_losses_csv = parseInt(r.nonconf_losses);
  return {
    ...r,
    rank:         parseInt(r.rank)          || 0,
    elo,
    wins:         parseInt(r.wins)          || 0,
    losses:       parseInt(r.losses)        || 0,
    games_played: parseInt(r.games_played)  || 0,
    win_pct,
    sos:          parseFloat(r.sos)         || 0,
    best_win_elo: parseFloat(r.best_win_elo)|| 0,
    resume_score,
    pr,
    elo_change:   isNaN(elo_change_csv)   ? null : elo_change_csv,
    baseline_elo: isNaN(baseline_elo_csv) ? null : baseline_elo_csv,
    baseline_date: r.baseline_date || null,
    pre_tourney_elo:          isNaN(pre_tourney_elo_csv) ? null : pre_tourney_elo_csv,
    pre_tourney_resume_score: isNaN(pre_tourney_rs_csv)  ? null : pre_tourney_rs_csv,
    momentum:                 isNaN(momentum_csv)        ? null : momentum_csv,
    luck:                     isNaN(luck_csv)            ? null : luck_csv,
    nonconf_wins:             isNaN(nonconf_wins_csv)    ? null : nonconf_wins_csv,
    nonconf_losses:           isNaN(nonconf_losses_csv)  ? null : nonconf_losses_csv,
  };
};

// ── Season auto-detection ──────────────────────────────────────
// Mirrors the season-labeling rules baked into each R/update_*.R script
// (e.g. NFL is named by the year the season STARTS, NBA/NHL/CBB by the
// year it ENDS). Used to extend hardcoded `seasons` arrays and to flip
// homepage "Live/Off-season" badges automatically as seasons roll over,
// instead of requiring a manual yearly edit to every sport's HTML page.
window.EloSeason = (function () {
  const RULES = {
    // boundaryMonth here is when the season's TAB should appear (and, via
    // labelsBy, what label it gets) — NOT when the homepage Live badge
    // flips (see WINDOWS below for that). Set 1 month ahead of actual
    // kickoff so the tab is "ready to go" before the first real game,
    // same as CFB. The backend R scripts each guard against writing a
    // season's CSV before it has a real slate of games, so an early tab
    // just shows a graceful "no data yet" state until then — it never
    // exposes fabricated data.
    NFL:    { boundaryMonth: 8,  labelsBy: 'start' }, // preseason starts Aug, tab ready then; named by start year
    CFB:    { boundaryMonth: 8,  labelsBy: 'start' }, // Aug–Jan, named by start year
    NBA:    { boundaryMonth: 10, labelsBy: 'end'   }, // Oct–Jun, named by spring year
    NHL:    { boundaryMonth: 10, labelsBy: 'end'   }, // Oct–Jun, named by spring year
    CBB:    { boundaryMonth: 11, labelsBy: 'end'   }, // Nov–Apr, named by spring year
    MLB:    { boundaryMonth: 3,  labelsBy: 'start' }, // Mar–Oct, named by calendar year
    CBASE:  { boundaryMonth: 2,  labelsBy: 'start' }, // Feb–Jun, named by calendar year (was 1 — didn't match the comment or WINDOWS.CBASE; only ever mattered in January)
    Soccer: { boundaryMonth: 8,  labelsBy: 'end'   }, // Aug–May, named by end year
  };
  const WINDOWS = {
    NFL: [9, 2], CFB: [8, 1], NBA: [10, 6], NHL: [10, 6],
    CBB: [11, 4], MLB: [3, 10], CBASE: [2, 6], Soccer: [8, 5],
  };

  // The season label that should be "current" right now, per this sport's
  // own naming convention (matches the CURRENT_SEASON logic in the R scripts).
  function currentLabel(sport) {
    const r = RULES[sport];
    if (!r) return new Date().getFullYear();
    const now = new Date(), y = now.getFullYear(), m = now.getMonth() + 1;
    const started = m >= r.boundaryMonth;
    return r.labelsBy === 'start' ? (started ? y : y - 1) : (started ? y + 1 : y);
  }

  // Extend a hardcoded seasons array with whatever season should exist by
  // now, without removing anything already there.
  //
  // BUG FIX: this used to unconditionally add BOTH `cur` and `cur + 1` to
  // the list. currentLabel() is computed fresh from today's date on every
  // page load, so it already flips to the next season's label the moment
  // that season actually starts — there was never a need to pre-stage next
  // year's season a full year early. The extra `cur + 1` just meant every
  // sport showed a season tab a full year before it could possibly have
  // any data (e.g. CFB's 2027 tab appearing in August 2026, before the
  // 2026 season itself had even kicked off). Only `cur` belongs here.
  function withCurrent(seasons, sport) {
    const list = (seasons || []).slice();
    const cur  = currentLabel(sport);
    if (!list.includes(cur)) list.unshift(cur);
    return list.sort((a, b) => b - a);
  }

  // Rough "is this sport actively being played right now" check, for
  // homepage Live/Off-season badges.
  function isLive(sport) {
    const w = WINDOWS[sport];
    if (!w) return true;
    const m = new Date().getMonth() + 1;
    const [start, end] = w;
    return start <= end ? (m >= start && m <= end) : (m >= start || m <= end);
  }

  return { currentLabel, withCurrent, isLive };
})();

document.addEventListener('DOMContentLoaded', window.setNavActive);
