// Applies panels' transformations to Grafana's answers for their queries, with Grafana's own code
// (@grafana/data, pinned to the Grafana version wintelefluxana ships), as the browser does before
// drawing a panel.
//   node transform.cjs <list.json>
// list: [ { "in": <file>, "out": <file>, "error": <file> } ], a panel each
// in: { "response": <body of POST /api/ds/query>, "transformations": [ <the panel's> ] }
// out: [ { "refId", "fields": [ { "name", "type", "values" } ] } ] (name: the display name)
// error: written instead of out when that panel fails; the exit code is then 1, after the others.
'use strict';
const fs = require('fs');
const g = require('@grafana/data');

// Grafana's app registers its standard transformations at start-up; do the same.
globalThis.window = globalThis.window || { performance: globalThis.performance };
const standard = [...new Map(Object.values(g.standardTransformers).map(t => [t.id, t])).values()];
g.standardTransformersRegistry.setInit(() =>
  standard.map(t => ({ id: t.id, aliasIds: t.aliasIds, transformation: () => Promise.resolve(t) })));

const read = file => JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));

function transform(panel) {
  const input = read(panel.in);
  const frames = [];
  for (const [refId, result] of Object.entries(input.response.results)) {
    if (result.error) { throw new Error(`query ${refId}: ${result.error}`); }
    for (const f of result.frames || []) {
      const df = g.dataFrameFromJSON(f);
      df.refId = refId;
      frames.push(df);
    }
  }
  return new Promise((resolve, reject) => {
    g.transformDataFrame(input.transformations || [], frames).subscribe({
      next: out => {
        try {
          const result = out.map(f => ({
            refId: f.refId,
            fields: f.fields.map(x => ({ name: g.getFieldDisplayName(x, f, out), type: x.type, values: Array.from(x.values) })),
          }));
          fs.writeFileSync(panel.out, JSON.stringify(result));
          resolve();
        } catch (e) { reject(e); }
      },
      error: reject,
      complete: () => reject(new Error('no result')),    // after next this changes nothing
    });
  });
}

(async () => {
  for (const panel of read(process.argv[2])) {
    try { await transform(panel); }
    catch (e) { fs.writeFileSync(panel.error, String((e && e.stack) || e)); process.exitCode = 1; }
  }
})();
