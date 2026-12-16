// Applies a panel's transformations to Grafana's answer for its queries, with Grafana's own code
// (@grafana/data, pinned to the Grafana version wintelefluxana ships), as the browser does before
// drawing the panel.
//   node transform.cjs <input.json> <output.json>
// input: { "response": <body of POST /api/ds/query>, "transformations": [ <the panel's> ] }
// output: [ { "refId", "fields": [ { "name", "type", "values" } ] } ] (name: the display name)
'use strict';
const fs = require('fs');
const g = require('@grafana/data');

// Grafana's app registers its standard transformations at start-up; do the same.
globalThis.window = globalThis.window || { performance: globalThis.performance };
const standard = [...new Map(Object.values(g.standardTransformers).map(t => [t.id, t])).values()];
g.standardTransformersRegistry.setInit(() =>
  standard.map(t => ({ id: t.id, aliasIds: t.aliasIds, transformation: () => Promise.resolve(t) })));

const input = JSON.parse(fs.readFileSync(process.argv[2], 'utf8').replace(/^﻿/, ''));
const frames = [];
for (const [refId, result] of Object.entries(input.response.results)) {
  if (result.error) { throw new Error(`query ${refId}: ${result.error}`); }
  for (const f of result.frames || []) {
    const df = g.dataFrameFromJSON(f);
    df.refId = refId;
    frames.push(df);
  }
}

g.transformDataFrame(input.transformations || [], frames).subscribe({
  next: out => {
    const result = out.map(f => ({
      refId: f.refId,
      fields: f.fields.map(x => ({ name: g.getFieldDisplayName(x, f, out), type: x.type, values: Array.from(x.values) })),
    }));
    fs.writeFileSync(process.argv[3], JSON.stringify(result));
  },
  error: e => { console.error(e); process.exit(1); },
});
