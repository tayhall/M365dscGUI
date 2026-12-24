/* Drift report page. Part 1: selection logic (pure functions, no DOM), tested in Node by tests/driftreport/logic.test.mjs.
   Part 2 (the page) is appended below and only runs in a browser. Plain JavaScript, no libraries, no network.
   The approved list built here is exactly the format of New-PEApprovedList (Format 1); Read-PEApprovedList is the authority on it. */
(function (root) {
  'use strict';

  var ACTION_ORDER = { Create: 0, Update: 1, Remove: 2 };
  var PROPERTY_NAME = /^[A-Za-z0-9_.]+$/;
  var CONTROL = /[\u0000-\u001f\u007f-\u009f]/;

  function fail(message) {
    throw new Error('Cannot download: ' + message);
  }

  function itemIndex(data) {
    var index = Object.create(null);
    data.Items.forEach(function (item) { index[item.Id] = item; });
    return index;
  }

  function validApprover(approvedBy) {
    var name = String(approvedBy == null ? '' : approvedBy).trim();
    if (name.length < 1 || name.length > 100 || CONTROL.test(name)) {
      fail('fill in "Approved by" (1 to 100 characters).');
    }
    return name;
  }

  function validKey(item) {
    var key = String(item.Key == null ? '' : item.Key);
    if (key.length < 1 || key.length > 500 || CONTROL.test(key)) {
      fail('the item "' + item.ResourceType + '" has an invalid key (1 to 500 characters, one line).');
    }
  }

  function excludedFor(item, entry) {
    var excluded = (entry && entry.excluded) || [];
    var seen = Object.create(null);
    var names = [];
    excluded.forEach(function (name) {
      var known = item.Action === 'Update' && item.Differences.some(function (d) { return d.Property === name; });
      if (!PROPERTY_NAME.test(name) || !known) {
        fail('"' + name + '" is not an excluded property that ' + item.ResourceType + ' "' + item.Key + '" can have.');
      }
      if (!seen[name]) { seen[name] = true; names.push(name); }
    });
    return names.sort();
  }

  function countsOf(items) {
    var groups = Object.create(null);
    items.forEach(function (item) {
      var k = item.ResourceType + '|' + item.Action;
      groups[k] = groups[k] || { ResourceType: item.ResourceType, Action: item.Action, Count: 0 };
      groups[k].Count += 1;
    });
    return Object.keys(groups).map(function (k) { return groups[k]; }).sort(function (a, b) {
      if (a.ResourceType !== b.ResourceType) { return a.ResourceType < b.ResourceType ? -1 : 1; }
      return ACTION_ORDER[a.Action] - ACTION_ORDER[b.Action];
    });
  }

  function isoNoMillis(date) {
    return date.toISOString().replace(/\.\d{3}Z$/, 'Z');
  }

  // selection: { [itemId]: { excluded: [propertyName, ...] } }
  function buildApprovedList(data, selection, approvedBy, includeRemovals, now) {
    var ids = Object.keys(selection || {});
    if (ids.length === 0) { fail('nothing selected.'); }
    var approver = validApprover(approvedBy);
    var index = itemIndex(data);
    // Read-PEApprovedList compares Action, type and key case-insensitively, so two items that differ only in case would be refused at apply time.
    var seen = Object.create(null);
    ids.forEach(function (id) {
      var item = index[id];
      if (item) {
        var same = (item.Action + '|' + item.ResourceType + '|' + item.Key).toLowerCase();
        if (seen[same]) { fail('"' + item.Key + '" and "' + seen[same] + '" are the same item twice (they differ only in letter case).'); }
        seen[same] = item.Key;
      }
      if (!item) { fail('"' + id + '" is not in this report.'); }
      if (!item.Approvable) { fail(item.ResourceType + ' "' + item.Key + '" cannot be approved: ' + item.Reason); }
      if (item.Action === 'Remove' && !includeRemovals) { fail('turn on "Include removals" to approve a removal (' + item.ResourceType + ' "' + item.Key + '").'); }
      validKey(item);
    });
    var items = data.Items.filter(function (item) { return selection[item.Id]; }).map(function (item) {
      return { Action: item.Action, ResourceType: item.ResourceType, Key: item.Key, ExcludedProperties: excludedFor(item, selection[item.Id]) };
    });
    var meta = data.Meta;
    return {
      Format: 1,
      CreatedUtc: isoNoMillis(now || new Date()),
      ApprovedBy: approver,
      Tenant: meta.Tenant,
      SourceTenant: meta.SourceTenant,
      ModuleVersion: meta.ModuleVersion,
      Source: { Run: meta.Source.Run, ExportedAt: meta.Source.ExportedAt, Fingerprint: meta.Source.Fingerprint },
      Target: { Run: meta.Target.Run, ExportedAt: meta.Target.ExportedAt, Fingerprint: meta.Target.Fingerprint },
      Items: items,
      Counts: countsOf(items)
    };
  }

  // filter: { workload, type, kind, text }; state: { includeRemovals }. Returns the ids of the approvable items that match.
  function selectAll(data, filter, state) {
    var f = filter || {};
    var text = f.text ? String(f.text).toLowerCase() : '';
    return data.Items.filter(function (item) {
      if (!item.Approvable) { return false; }
      if (item.Action === 'Remove' && !(state && state.includeRemovals)) { return false; }
      if (f.type && item.ResourceType !== f.type) { return false; }
      if (f.workload && workloadOf(data, item) !== f.workload) { return false; }
      if (f.kind && item.Action !== f.kind) { return false; }
      if (text && String(item.Key).toLowerCase().indexOf(text) < 0) { return false; }
      return true;
    }).map(function (item) { return item.Id; });
  }

  // The lines Apply will print for the same list (for example "Create 10 AADGroup").
  function summarise(data, selection) {
    var index = itemIndex(data);
    var chosen = Object.keys(selection || {}).map(function (id) { return index[id]; }).filter(Boolean);
    var lines = countsOf(chosen).map(function (c) { return c.Action + ' ' + c.Count + ' ' + c.ResourceType; });
    return { lines: lines, total: chosen.length };
  }

  // '' when the list can be downloaded, otherwise the reason (shown next to the disabled Download button).
  function whyNotDownloadable(data, selection, approvedBy, includeRemovals) {
    try {
      buildApprovedList(data, selection, approvedBy, includeRemovals, new Date());
      return '';
    } catch (error) {
      return String(error.message).replace(/^Cannot download: /, '');
    }
  }

  // ---- workloads, types and totals -------------------------------------------------------------------------------------------
  var KINDS = ['', 'Create', 'Update', 'Remove', 'Other', 'Cannot', 'NotCompared', 'Suppressed', 'Information', 'Identical', 'IdenticalBuiltIn'];
  var GROUP_ORDER = { 'different': 0, 'excluded': 1, 'ignored': 2, 'only-source': 3, 'only-target': 4, 'same': 5 };
  var typeWorkloads = typeof WeakMap === 'function' ? new WeakMap() : null;

  function workloadIndex(data) {
    var cached = typeWorkloads && typeWorkloads.get(data);
    if (cached) { return cached; }
    var index = Object.create(null);
    (data.Types || []).forEach(function (t) { index[t.ResourceType] = t.Workload || 'Other'; });
    if (typeWorkloads) { typeWorkloads.set(data, index); }
    return index;
  }

  // The workload of an item: the one its resource type has in the report totals, else Other.
  function workloadOf(data, item) {
    return workloadIndex(data)[item.ResourceType] || 'Other';
  }

  // Create / Update / Remove / Other count the drift items by what they are (Other: Ambiguous, PossibleRename and the like), whether or not they can be
  // approved; Cannot counts the drift items that cannot be approved, of any kind. Identical counts the resources that match and are yours; IdenticalBuiltIn the ones\n  // that match and that every tenant has (role definitions, role settings, role policy rules: Data\DriftReportGroups.psd1).
  function emptyCounts() { return { Create: 0, Update: 0, Remove: 0, Other: 0, Cannot: 0, NotCompared: 0, Suppressed: 0, Information: 0, Drift: 0, Identical: 0, IdenticalBuiltIn: 0 }; }

  function addItem(counts, item) {
    if (item.Suppressed) { counts.Suppressed += 1; return; }
    if (item.NotCompared) { counts.NotCompared += 1; return; }
    if (item.Information) { counts.Information += 1; return; }
    if (item.Action) { counts[item.Action] += 1; } else { counts.Other += 1; }
    if (!item.Approvable) { counts.Cannot += 1; }
    counts.Drift += 1;
  }

  // A resource of the identical block as a report item: no action, nothing to approve, no differences. The block keeps only
  // { ResourceType, Key, Props } and an Id that tells apart resources sharing a key.
  function identicalItem(data, entry) {
    return {
      Id: entry.Id || ('Identical|' + entry.ResourceType + '|' + entry.Key), Action: null, Kind: 'Identical', ResourceType: entry.ResourceType, Key: entry.Key,
      Workload: entry.Workload || workloadOf(data, entry), BuiltIn: !!entry.BuiltIn, Approvable: false, NotCompared: false, Reason: '', Differences: [], Props: entry.Props || []
    };
  }

  // The properties a resource has on each side: how many were looked at and how many of those differ (different) or exist on one side only.
  function propertySummary(item) {
    var summary = { total: 0, different: 0, onlyOne: 0, same: 0, other: 0 };
    (item.Props || []).forEach(function (p) {
      summary.total += 1;
      if (p.State === 'different') { summary.different += 1; }
      else if (p.State === 'only-source' || p.State === 'only-target') { summary.onlyOne += 1; }
      else if (p.State === 'same') { summary.same += 1; }
      else { summary.other += 1; }
    });
    return summary;
  }

  // [{ name, source, target, identical, counts, types: [{ ResourceType, source, target, identical, counts, items, notCompared, identicalItems }] }] in the
  // engine's workload order. source / target are the record counts of the two exports; items are the drift items (not-compared ones are kept apart);
  // identical is how many resources match (their items are attached to identicalItems once the page has opened them).
  function workloadTree(data) {
    var byWorkload = Object.create(null);
    var typeNodes = Object.create(null);
    function typeNode(resourceType, workload, source, target, identical, builtIn) {
      if (typeNodes[resourceType]) { return typeNodes[resourceType]; }
      var node = { ResourceType: resourceType, source: source || 0, target: target || 0, identical: identical || 0, identicalBuiltIn: builtIn || 0, counts: emptyCounts(), items: [], notCompared: [], suppressed: [], information: [], identicalItems: [], builtInItems: [] };
      node.counts.Identical = node.identical;
      node.counts.IdenticalBuiltIn = node.identicalBuiltIn;
      typeNodes[resourceType] = node;
      var w = byWorkload[workload];
      if (!w) { w = byWorkload[workload] = { name: workload, source: 0, target: 0, identical: 0, counts: emptyCounts(), types: [] }; }
      w.types.push(node);
      w.source += node.source;
      w.target += node.target;
      w.identical += node.identical;
      w.counts.Identical += node.identical;
      w.counts.IdenticalBuiltIn += node.identicalBuiltIn;
      return node;
    }
    (data.Types || []).forEach(function (t) { typeNode(t.ResourceType, t.Workload || 'Other', t.Source, t.Target, t.Identical, t.IdenticalBuiltIn); });
    data.Items.forEach(function (item) {
      var node = typeNode(item.ResourceType, workloadOf(data, item), 0, 0, 0);
      var w = byWorkload[workloadOf(data, item)];
      if (item.Suppressed) { node.suppressed.push(item); } else if (item.NotCompared) { node.notCompared.push(item); } else if (item.Information) { node.information.push(item); } else { node.items.push(item); }
      addItem(node.counts, item);
      addItem(w.counts, item);
    });
    var order = (data.Meta && data.Meta.WorkloadOrder) || [];
    var names = Object.keys(byWorkload);
    names.sort(function (a, b) {
      var ia = order.indexOf(a); var ib = order.indexOf(b);
      if (ia < 0) { ia = 999; } if (ib < 0) { ib = 999; }
      return ia !== ib ? ia - ib : (a < b ? -1 : a > b ? 1 : 0);
    });
    return names.map(function (name) { return byWorkload[name]; });
  }

  // How many of the selected items are inside a workload and / or a type.
  function countSelected(data, selection, filter) {
    var f = filter || {};
    var index = itemIndex(data);
    return Object.keys(selection || {}).filter(function (id) {
      var item = index[id];
      if (!item) { return false; }
      if (f.type && item.ResourceType !== f.type) { return false; }
      if (f.workload && workloadOf(data, item) !== f.workload) { return false; }
      return true;
    }).length;
  }

  // ---- the Blueprint: what is picked, and the file it makes (the format of Save-PEBlueprintFile; Read-PEBlueprintFile is the authority) --
  function candidateIndex(candidates) {
    var index = Object.create(null);
    candidates.forEach(function (c) { index[c.Id] = c; });
    return index;
  }

  // chosen: { [id]: 'blueprint' | 'tenant' } (the version wanted). Adds what the chosen versions refer to, and says which item needs each.
  function blueprintClosure(candidates, chosen) {
    var index = candidateIndex(candidates);
    var keep = Object.create(null);
    var addedBy = Object.create(null);
    var queue = Object.keys(chosen || {}).filter(function (id) { return index[id]; });
    queue.forEach(function (id) { keep[id] = chosen[id]; });
    while (queue.length) {
      var id = queue.shift();
      var item = index[id];
      var needs = (keep[id] === 'blueprint' ? item.BlueprintNeeds : item.Needs) || [];
      needs.forEach(function (need) {
        if (keep[need] || !index[need]) { return; }
        keep[need] = index[need].InBlueprint ? 'blueprint' : 'tenant';
        addedBy[need] = id;
        queue.push(need);
      });
    }
    return { ids: Object.keys(keep), keep: keep, addedBy: addedBy };
  }

  function buildBlueprint(data, choice, savedBy, now) {
    var name = String(savedBy == null ? '' : savedBy).trim();
    if (name.length < 1 || name.length > 100 || CONTROL.test(name)) { throw new Error('Cannot save: fill in "Saved by" (1 to 100 characters).'); }
    var index = candidateIndex(data.Candidates);
    var closure = blueprintClosure(data.Candidates, choice.keep);
    var types = Object.create(null);
    var records = closure.ids.map(function (id) {
      var item = index[id];
      var version = closure.keep[id];
      var properties = version === 'blueprint' && item.Blueprint ? item.Blueprint : item.Tenant;
      if (version !== 'blueprint' || !item.Blueprint) {
        if (item.Blocked) { throw new Error('Cannot save: "' + item.Key + '" (' + item.ResourceType + ') is in this tenant more than once. Rename one and export again.'); }
        if (item.Missing && item.Missing.length) { throw new Error('Cannot save: "' + item.Key + '" needs ' + item.Missing.join(', ') + ', which this export does not hold.'); }
      }
      if (!properties) { throw new Error('Cannot save: "' + item.Key + '" has no definition to save.'); }
      types[item.ResourceType] = true;
      return { ResourceType: item.ResourceType, Key: item.Key, Workload: item.Workload, TenantId: 'blueprint.invalid', Properties: properties };
    });
    var mustBeEmpty = (choice.mustBeEmpty || []).slice().sort();
    mustBeEmpty.forEach(function (type) {
      if (types[type]) { throw new Error('Cannot save: ' + type + ' is marked "must be empty" but has a chosen item.'); }
    });
    records.sort(function (a, b) {
      var x = a.ResourceType + '\u0001' + a.Key;
      var y = b.ResourceType + '\u0001' + b.Key;
      return x < y ? -1 : x > y ? 1 : 0;
    });
    return {
      Meta: { Format: 1, TenantId: 'blueprint.invalid', ModuleVersion: data.Meta.ModuleVersion, SourceTenant: data.Meta.SourceTenant, SavedBy: name, ExportedAt: isoNoMillis(now), MustBeEmpty: mustBeEmpty },
      Records: records
    };
  }

  function blueprintText(file) { return JSON.stringify(file, null, 2) + '\n'; }

  // ---- routes (the address after # decides which screen is shown, so the back button and shared links work) --------------------
  function safeDecode(text) {
    try { return decodeURIComponent(text); } catch (error) { return ''; }
  }

  function routeToHash(route) {
    if (route.view === 'item') { return '#/item/' + encodeURIComponent(route.id); }
    if (route.view === 'blueprint') { return '#/blueprint'; }
    if (route.view === 'review') {
      var parts = [];
      [['workload', route.workload], ['type', route.type], ['kind', route.kind], ['q', route.text]].forEach(function (pair) {
        if (pair[1]) { parts.push(pair[0] + '=' + encodeURIComponent(pair[1])); }
      });
      return '#/review' + (parts.length ? '?' + parts.join('&') : '');
    }
    return '#/';
  }

  function parseRoute(hash) {
    var text = String(hash || '').replace(/^#/, '');
    if (text === '/blueprint') { return { view: 'blueprint' }; }
    if (text.indexOf('/item/') === 0) {
      var id = safeDecode(text.slice('/item/'.length));
      return id ? { view: 'item', id: id } : { view: 'overview' };
    }
    if (text === '/review' || text.indexOf('/review?') === 0) {
      var route = { view: 'review', workload: '', type: '', kind: '', text: '' };
      var query = text.indexOf('?') >= 0 ? text.slice(text.indexOf('?') + 1) : '';
      query.split('&').forEach(function (pair) {
        var at = pair.indexOf('=');
        if (at < 0) { return; }
        var name = pair.slice(0, at);
        var value = safeDecode(pair.slice(at + 1));
        if (name === 'workload') { route.workload = value; }
        else if (name === 'type') { route.type = value; }
        else if (name === 'kind') { route.kind = KINDS.indexOf(value) >= 0 ? value : ''; }
        else if (name === 'q') { route.text = value; }
      });
      return route;
    }
    return { view: 'overview' };
  }

  // ---- wording and ordering for the page -----------------------------------------------------------------------------------------
  function kindLabel(action, sourceLabel, targetLabel) {
    if (action === 'Create') { return 'Missing in ' + targetLabel; }
    if (action === 'Update') { return 'Different'; }
    if (action === 'Remove') { return 'Only in ' + targetLabel; }
    if (action === 'Identical') { return 'Identical'; }
    if (action === 'IdenticalBuiltIn') { return 'Built-in identical'; }
    return 'Cannot be approved';
  }

  // The property rows of one resource: differences first, equal ones last, names A to Z inside a group. The input is not changed.
  function orderProps(props) {
    return props.slice().sort(function (a, b) {
      var ga = GROUP_ORDER[a.State]; var gb = GROUP_ORDER[b.State];
      if (ga !== gb) { return ga - gb; }
      var na = a.Property.toLowerCase(); var nb = b.Property.toLowerCase();
      return na < nb ? -1 : na > nb ? 1 : 0;
    });
  }

  var api = {
    buildApprovedList: buildApprovedList,
    blueprintClosure: blueprintClosure,
    buildBlueprint: buildBlueprint,
    blueprintText: blueprintText,
    selectAll: selectAll,
    summarise: summarise,
    whyNotDownloadable: whyNotDownloadable,
    workloadOf: workloadOf,
    workloadTree: workloadTree,
    countSelected: countSelected,
    parseRoute: parseRoute,
    routeToHash: routeToHash,
    kindLabel: kindLabel,
    orderProps: orderProps,
    identicalItem: identicalItem,
    propertySummary: propertySummary
  };
  root.PEReport = api;
  if (typeof module !== 'undefined' && module.exports) { module.exports = api; }
}(typeof window !== 'undefined' ? window : globalThis));
