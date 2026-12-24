/* Drift report page: the Edit Blueprint screen (#/blueprint). Needs DriftReport.js (PEReport) above it; DriftReport.ui.js calls it.
   Present only when the report holds candidates (the block report-blueprint). Every tenant value is set with textContent. No network.
   What may be picked and what the file looks like is decided in PEReport (blueprintClosure, buildBlueprint), tested in Node. */
(function () {
  'use strict';
  if (typeof document === 'undefined' || !window.PEReport) { return; }
  var block = document.getElementById('report-blueprint');
  var packed = block ? block.textContent.trim() : '';
  if (packed === '') { return; }

  var R = window.PEReport;
  var PAGE = 200;
  var SHOW = [['', 'All'], ['in', 'In the Blueprint'], ['changed', 'Changed'], ['out', 'Not in the Blueprint'], ['chosen', 'Ticked']];
  var h, clear, root, data, byId, storeKey;
  var S = { keep: {}, mustBeEmpty: {}, savedBy: '', workload: '', type: '', text: '', show: '', open: {}, shown: {} };
  var closure = null;
  var loading = null;

  function load() {
    if (loading) { return loading; }
    if (typeof DecompressionStream !== 'function') { return Promise.reject(new Error('This browser cannot open the Blueprint items (it needs DecompressionStream: a current Edge, Chrome, Firefox or Safari).')); }
    var binary = window.atob(packed);
    var bytes = new Uint8Array(binary.length);
    for (var i = 0; i < binary.length; i += 1) { bytes[i] = binary.charCodeAt(i); }
    loading = new Response(new Blob([bytes]).stream().pipeThrough(new DecompressionStream('gzip'))).text().then(function (json) {
      data = JSON.parse(json);
      byId = Object.create(null);
      data.Candidates.forEach(function (c) {
        c.Blueprint = c.Blueprint || null;
        c.Tenant = c.Tenant || null;
        byId[c.Id] = c;
        if (c.InBlueprint) { S.keep[c.Id] = 'blueprint'; }
      });
      (data.Meta.MustBeEmpty || []).forEach(function (type) { S.mustBeEmpty[type] = true; });
      restore();
    });
    return loading;
  }

  // Only a convenience: the page works without storage.
  function restore() {
    try {
      var saved = JSON.parse(window.localStorage.getItem(storeKey) || 'null');
      if (!saved || typeof saved.keep !== 'object') { return; }
      S.keep = {};
      Object.keys(saved.keep).forEach(function (id) { if (byId[id]) { S.keep[id] = saved.keep[id] === 'tenant' ? 'tenant' : 'blueprint'; } });
      S.mustBeEmpty = saved.mustBeEmpty || {};
      S.savedBy = String(saved.savedBy || '').slice(0, 100);
    } catch (error) { /* storage unavailable or damaged */ }
  }

  function store() {
    try { window.localStorage.setItem(storeKey, JSON.stringify({ keep: S.keep, mustBeEmpty: S.mustBeEmpty, savedBy: S.savedBy })); } catch (error) { /* ignore */ }
  }

  function canPick(c) { return c.InBlueprint || (!c.Blocked && !(c.Missing && c.Missing.length)); }

  function matches(c) {
    if (S.workload && c.Workload !== S.workload) { return false; }
    if (S.type && c.ResourceType !== S.type) { return false; }
    if (S.text && String(c.Key).toLowerCase().indexOf(S.text.toLowerCase()) < 0) { return false; }
    if (S.show === 'in') { return c.InBlueprint; }
    if (S.show === 'out') { return !c.InBlueprint; }
    if (S.show === 'changed') { return c.Changed; }
    if (S.show === 'chosen') { return !!closure.keep[c.Id]; }
    return true;
  }

  function pick(items, on) {
    items.forEach(function (c) {
      if (!on) { delete S.keep[c.Id]; }
      else if (canPick(c) && !S.keep[c.Id]) { S.keep[c.Id] = c.InBlueprint ? 'blueprint' : 'tenant'; }
    });
    store();
    draw();
  }

  function differing(c) {
    var names = {};
    Object.keys(c.Blueprint || {}).concat(Object.keys(c.Tenant || {})).forEach(function (name) {
      if (JSON.stringify((c.Blueprint || {})[name]) !== JSON.stringify((c.Tenant || {})[name])) { names[name] = true; }
    });
    var list = Object.keys(names).sort();
    return list.slice(0, 4).join(', ') + (list.length > 4 ? ', +' + (list.length - 4) : '');
  }

  function tickBox(label, checked, disabled, onChange) {
    var box = h('input', { type: 'checkbox', 'aria-label': label, checked: checked, disabled: disabled });
    box.addEventListener('change', function () { onChange(box.checked); });
    return box;
  }

  function row(c) {
    var user = closure.addedBy[c.Id];
    var chosen = !!closure.keep[c.Id];
    var badge = c.Blocked ? ['cannot', 'Name used twice'] : !c.InBlueprint ? ['create', 'Not in the Blueprint'] : !c.Tenant ? ['remove', 'Not in ' + data.Meta.SourceTenant]
      : c.Changed ? ['update', 'Changed'] : ['identical', 'In the Blueprint'];
    var line = h('div', { 'class': 'row' }, [
      h('span', { 'class': 'pick' }, [tickBox('Blueprint: ' + c.Key, chosen, !!user || (!chosen && !canPick(c)), function (on) { pick([c], on); })]),
      h('span', { 'class': 'badge ' + badge[0], text: badge[1] }),
      h('span', { 'class': 'key', text: c.Key }),
      user ? h('span', { 'class': 'muted small', text: 'needed by ' + byId[user].Key }) : null,
      c.Missing && c.Missing.length ? h('span', { 'class': 'muted small', text: 'needs ' + c.Missing.join(', ') + ', which this export does not hold' }) : null,
      c.Changed && c.InBlueprint && c.Tenant ? h('span', { 'class': 'muted small', text: 'differs: ' + differing(c) }) : null,
      c.Changed && c.InBlueprint && c.Tenant && chosen ? h('label', { 'class': 'inline' }, [
        tickBox('Take the new value of ' + c.Key, closure.keep[c.Id] === 'tenant', false, function (on) { S.keep[c.Id] = on ? 'tenant' : 'blueprint'; store(); draw(); }),
        ' take ' + data.Meta.SourceTenant + "'s value"]) : null
    ]);
    return h('div', { 'class': 'item' }, [line]);
  }

  function typeSection(type, items) {
    var open = S.open[type] !== undefined ? S.open[type] : !!(S.type || S.text);
    var chosen = items.filter(function (c) { return closure.keep[c.Id]; }).length;
    var pickable = items.filter(canPick).length;
    var all = tickBox('Tick all shown in ' + type, pickable > 0 && chosen >= pickable, pickable === 0, function (on) { pick(items, on); });
    all.indeterminate = chosen > 0 && chosen < pickable;
    var typeHasChoice = closure.ids.some(function (id) { return byId[id].ResourceType === type; });
    var head = h('div', { 'class': 'thead' }, [
      h('span', { 'class': 'pick' }, [all]),
      h('button', { type: 'button', 'class': 'toggle', 'aria-expanded': open ? 'true' : 'false', text: (open ? String.fromCharCode(0x25be) : String.fromCharCode(0x25b8)) + ' ' + type,
        on: { click: function () { S.open[type] = !open; draw(); } } }),
      h('span', { 'class': 'totals', text: chosen + ' ticked of ' + items.length }),
      h('label', { 'class': 'inline', title: 'Any ' + type + ' in a tenant counts as drift' }, [
        tickBox('Must be empty: ' + type, !!S.mustBeEmpty[type] && !typeHasChoice, typeHasChoice, function (on) { if (on) { S.mustBeEmpty[type] = true; } else { delete S.mustBeEmpty[type]; } store(); draw(); }),
        ' must be empty'])
    ]);
    var section = h('div', { 'class': 'type' }, [head]);
    if (open) {
      var limit = S.shown[type] || PAGE;
      var body = h('div', { 'class': 'tbody' }, items.slice(0, limit).map(row));
      if (items.length > limit) {
        body.appendChild(h('button', { type: 'button', 'class': 'btn more', text: 'Show more (' + (items.length - limit) + ' left)', on: { click: function () { S.shown[type] = limit + PAGE; draw(); } } }));
      }
      section.appendChild(body);
    }
    return section;
  }

  function choice() {
    var chosenTypes = {};
    closure.ids.forEach(function (id) { chosenTypes[byId[id].ResourceType] = true; });
    return { keep: S.keep, mustBeEmpty: Object.keys(S.mustBeEmpty).filter(function (t) { return !chosenTypes[t]; }) };
  }

  function summary() {
    var added = 0; var updated = 0;
    closure.ids.forEach(function (id) { if (!byId[id].InBlueprint) { added += 1; } else if (closure.keep[id] === 'tenant') { updated += 1; } });
    var removed = data.Candidates.filter(function (c) { return c.InBlueprint && !closure.keep[c.Id]; }).length;
    return closure.ids.length + ' items in the new Blueprint: ' + added + ' added, ' + updated + ' updated, ' + removed + ' removed';
  }

  function saveBar() {
    var why = h('span', { 'class': 'why' });
    var by = h('input', { type: 'text', maxlength: '100', value: S.savedBy, placeholder: 'Your name', 'aria-label': 'Saved by' });
    var button = h('button', { type: 'button', 'class': 'btn primary', text: 'Save Blueprint.json' });
    function check() {
      try { R.buildBlueprint(data, choice(), S.savedBy, new Date()); why.textContent = ''; button.disabled = false; }
      catch (error) { why.textContent = String(error.message).replace(/^Cannot save: /, ''); button.disabled = true; }
    }
    by.addEventListener('input', function () { S.savedBy = by.value; store(); check(); });
    button.addEventListener('click', function () {
      var file = R.buildBlueprint(data, choice(), S.savedBy, new Date());
      var url = URL.createObjectURL(new Blob([R.blueprintText(file)], { type: 'application/json' }));
      var anchor = h('a', { href: url, download: 'Blueprint.json' });
      document.body.appendChild(anchor);
      anchor.click();
      document.body.removeChild(anchor);
      window.setTimeout(function () { URL.revokeObjectURL(url); }, 1000);
    });
    check();
    return h('div', { 'class': 'row-controls' }, [h('strong', { text: summary() }), h('label', { 'class': 'inline' }, ['Saved by ', by]), button, why]);
  }

  function select(label, values, current, onChange) {
    var node = h('select', { 'aria-label': label }, values.map(function (v) { return h('option', { value: v[0], text: v[1] }); }));
    node.value = current;
    node.addEventListener('change', function () { onChange(node.value); });
    return node;
  }

  function controls() {
    var workloads = []; var types = [];
    data.Candidates.concat(data.Meta.EmptyTypes || []).forEach(function (c) {
      if (workloads.indexOf(c.Workload) < 0) { workloads.push(c.Workload); }
      if ((!S.workload || c.Workload === S.workload) && types.indexOf(c.ResourceType) < 0) { types.push(c.ResourceType); }
    });
    var search = h('input', { type: 'search', placeholder: 'Search names, for example Global-', 'aria-label': 'Search names', value: S.text });
    search.addEventListener('change', function () { S.text = search.value; draw(); });
    var chips = SHOW.map(function (s) {
      return h('button', { type: 'button', 'class': 'chip', 'aria-pressed': S.show === s[0] ? 'true' : 'false', text: s[1], on: { click: function () { S.show = s[0]; draw(); } } });
    });
    return h('div', { 'class': 'controls' }, [
      h('div', { 'class': 'row-controls' }, [
        select('Workload', [['', 'All workloads']].concat(workloads.sort().map(function (w) { return [w, w]; })), S.workload, function (v) { S.workload = v; S.type = ''; draw(); }),
        select('Resource type', [['', 'All resource types']].concat(types.sort().map(function (t) { return [t, t]; })), S.type, function (v) { S.type = v; draw(); }),
        search].concat(chips)),
      h('div', { 'class': 'row-controls' }, [
        h('button', { type: 'button', 'class': 'btn', text: 'Tick all shown', on: { click: function () { pick(data.Candidates.filter(matches), true); } } }),
        h('button', { type: 'button', 'class': 'btn', text: 'Untick all shown', on: { click: function () { pick(data.Candidates.filter(matches), false); } } })
      ])
    ]);
  }

  function draw() {
    closure = R.blueprintClosure(data.Candidates, S.keep);
    var y = window.scrollY;
    clear(root);
    root.appendChild(h('h1', { text: 'Edit Blueprint' }));
    root.appendChild(h('p', { 'class': 'muted', text: 'Tick what the Blueprint holds, then save the file and raise a pull request with it. Ticking an item also takes what it needs. Tenant values are written as {{names}}.' }));
    root.appendChild(saveBar());
    root.appendChild(controls());
    var groups = Object.create(null);
    var order = [];
    data.Candidates.filter(matches).forEach(function (c) {
      if (!groups[c.ResourceType]) { groups[c.ResourceType] = []; order.push(c.ResourceType); }
      groups[c.ResourceType].push(c);
    });
    // Types with nothing to tick, so they can still be marked "must be empty".
    if (!S.text && !S.show) {
      (data.Meta.EmptyTypes || []).forEach(function (t) {
        if ((S.workload && t.Workload !== S.workload) || (S.type && t.ResourceType !== S.type) || groups[t.ResourceType]) { return; }
        groups[t.ResourceType] = [];
        order.push(t.ResourceType);
      });
    }
    var tree = h('div', { 'class': 'tree' }, order.sort().map(function (type) { return typeSection(type, groups[type]); }));
    root.appendChild(tree);
    if (order.length === 0) { tree.appendChild(h('p', { 'class': 'empty', text: 'Nothing matches the filters.' })); }
    window.scrollTo(0, y);
  }

  // helpers: the page's own DOM helpers, so tenant values are only ever text.
  window.PEBlueprintEdit = {
    open: function (container, helpers, reportId) {
      h = helpers.h;
      clear = helpers.clear;
      storeKey = 'pe-blueprint:' + reportId;
      root = container;
      root.appendChild(h('p', { 'class': 'empty', text: 'Opening the Blueprint items...' }));
      load().then(function () { if (root === container && container.isConnected) { draw(); } },
        function (error) { clear(container); container.appendChild(h('p', { 'class': 'empty', text: 'The Blueprint items could not be opened: ' + error.message })); });
    }
  };
}());
