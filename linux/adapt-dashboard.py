#!/usr/bin/env python3
"""LTFA spike: a dashboard made by New-SensorDashboard.ps1, with its Windows-only queries replaced or removed.

  adapt-dashboard.py IN OUT --host NAME --datasource-uid UID [--canvas]

What this has to do is the list of what the generator needs for Linux (docs/linux-spike.md).
"""
import argparse, json

H = '$timeFilter AND "host" =~ /^$host$/'
NET = f'"reading" = \'nic_rate\' AND {H}'


def per(reading, op):
    return f'SELECT mean("value") * 8 FROM "wtf_sensor" WHERE {NET} AND "op" = \'{op}\' GROUP BY time($__interval), "nicName" fill(null)'


def counter(reading):
    return f'SELECT non_negative_difference(max("value")) FROM "wtf_sensor" WHERE "reading" = \'{reading}\' AND {H} GROUP BY time($__interval), "nicName" fill(null)'


def aer(sev):
    return f'SELECT spread("value") FROM "wtf_sensor" WHERE "reading" = \'pcie_aer_{sev}_errors\' AND {H} GROUP BY "gpuIndex"'


# Panel id -> new queries (query, alias), and optionally a title and description.
REPLACE = {
    104: ([(aer(s), f"{s} (GPU $tag_gpuIndex)") for s in ("correctable", "nonfatal", "fatal")], "PCIe errors, GPU link",
          "Errors the kernel counted on the graphics cards' PCIe links in this time range (AER). Should be 0."),
    1101: ([(per("nic_rate", "download"), "In $tag_nicName"), (per("nic_rate", "upload"), "Out $tag_nicName")], None,
           "Bits per second per network adapter: received above the line, sent below it."),
    1102: ([(counter("nic_errors_total"), "Errors $tag_nicName"), (counter("nic_discards_total"), "Discards $tag_nicName")], None, None),
    1104: ([(f'SELECT max("value") * 8 FROM "wtf_sensor" WHERE {NET} AND "op" = \'{op}\'', label)
            for op, label in (("download", "Received"), ("upload", "Sent"))], None, None),
}
REMOVE = {103, 105, 1103, 801, 802, 803}       # event log, link speed, annotations and benchmarks: no Linux source yet


def save(d, a):
    # One fixed datasource: with a dropdown, a browser tab opened before the datasource existed falls back to another
    # one, and every panel says "No data".
    d["templating"]["list"] = [v for v in d["templating"]["list"] if v["name"] != "ds"]
    d = json.loads(json.dumps(d).replace("${ds}", a.datasource_uid))
    # Native games have no .exe in their names; ltfa-frames.py publishes games only, so nothing else needs keeping out.
    exe = json.dumps('"process" =~ /\\.exe$/ AND ')[1:-1]
    d = json.loads(json.dumps(d).replace(exe, ""))
    for p in d["panels"] + [x for row in d["panels"] for x in row.get("panels", [])]:
        if p["id"] == 203:
            p["description"] = ("GPU Busy close to the frame time = the GPU is the limit. Well below it = something else is: the CPU, "
                                "V-Sync or a frame rate limit. CPU Busy, CPU Wait and GPU Wait are not measured on Linux yet.")
        elif "PresentMon" in p.get("description", ""):
            p["description"] = (p["description"].replace("; if a non-game app shows up here, add it to PresentMon.Exclude in hardware-profile.json and regenerate", "")
                                .replace("PresentMon per-frame timings", "Per-frame timings").replace("PresentMon", "ltfa-frames")
                                .replace(", Animation Error = pacing irregularity", ""))
    with open(a.dst, "w", encoding="utf-8", newline="\n") as f:
        json.dump(d, f, indent=2)


AER_ALL = ('SELECT sum("s") FROM (SELECT spread("value") AS "s" FROM "wtf_sensor" WHERE "reading" =~ /^pcie_aer_/ AND '
           + H + ' GROUP BY "reading", "gpuIndex")')


def canvas(d):
    """The canvas overview: events stay "Not known" (nothing reads the journal yet), PCIe errors take the place of WHEA."""
    for p in d["panels"]:
        for t in (t for t in p.get("targets", []) if "query" in t):
            t["query"] = t["query"].replace('"System_Up_Time"', '"uptime"').replace('"win_system"', '"system"')
            if t["refId"] == "EVENT_WHEA":
                t["query"] = AER_ALL
    text = json.dumps(d)
    for old, new in (("Hardware errors (WHEA)", "PCIe errors (AER)"), ('"HWiNFO"', '"Linux kernel"'), ('"WTFA"', '"LTFA"')):
        text = text.replace(old, new)
    return json.loads(text)


def main():
    a = argparse.ArgumentParser()
    a.add_argument("src"), a.add_argument("dst"), a.add_argument("--host", required=True), a.add_argument("--datasource-uid", required=True), a.add_argument("--canvas", action="store_true")
    a = a.parse_args()
    with open(a.src, encoding="utf-8-sig") as f:
        d = json.load(f)
    if a.canvas:
        d = canvas(d)
        d["annotations"]["list"] = [x for x in d["annotations"]["list"] if x.get("builtIn")]
        d.update(tags=["ltfa-spike"], version=0)
        save(d, a)
        return
    removed = []

    def panel(p):
        if p["id"] in REMOVE or p["id"] == 901:
            removed.append(p["title"])
            return None
        if p["id"] in REPLACE:
            queries, title, description = REPLACE[p["id"]]
            first = p["targets"][0]
            p["targets"] = [dict(first, refId=chr(65 + i), query=q, alias=alias) for i, (q, alias) in enumerate(queries)]
            p["title"] = title or p["title"]
            p["description"] = description or p["description"]
        for t in p.get("targets", []):
            q = t["query"]
            q = q.replace('"System_Up_Time"', '"uptime"').replace('"win_system"', '"system"')
            if '"diskio"' in q:
                q = q.replace("/^(C:)$/", "/^nvme\\d+n1$/")
            t["query"] = q
        if "targets" in p:
            p["targets"] = [t for t in p["targets"] if '"win_' not in t["query"]]
        p["title"] = p["title"].replace("Windows memory", "Memory")
        if "panels" in p:
            p["panels"] = [x for x in map(panel, p["panels"]) if x]
        return p

    panels = [x for x in map(panel, d["panels"]) if x]
    # Rows left empty go; the rest is laid out again: each band of panels stretched over the 24 columns.
    groups, rows = [], []
    for p in panels:
        if p["type"] == "row":
            groups.append((p, []))
        else:
            groups[-1][1].append(p)
    y = 0
    for row, items in groups:
        if not items and not row.get("panels"):
            removed.append(row["title"])
            continue
        row["gridPos"]["y"] = y
        rows.append(row)
        y += 1
        bands = {}
        for p in items:
            bands.setdefault(p["gridPos"]["y"], []).append(p)
        for _, band in sorted(bands.items()):
            band.sort(key=lambda p: p["gridPos"]["x"])
            width, x = sum(p["gridPos"]["w"] for p in band), 0
            for i, p in enumerate(band):
                w = 24 - x if i == len(band) - 1 else round(24 * p["gridPos"]["w"] / width)
                p["gridPos"].update(x=x, y=y, w=w)
                x += w
            rows += band
            y += max(p["gridPos"]["h"] for p in band)
    d["panels"] = rows
    d["annotations"]["list"] = [x for x in d["annotations"]["list"] if x.get("builtIn")]
    d.update(title=f"LTFA spike: {a.host} (SteamOS)", uid=f"ltfa-spike-{a.host}", tags=["ltfa-spike"], links=[], version=0,
             description="Experimental: Linux kernel sensors through WTFA's 2.x data model and dashboard generator.")
    d["time"] = {"from": "now-30m", "to": "now"}
    save(d, a)
    left = [p["title"] for r in rows for p in [r] + r.get("panels", []) for t in p.get("targets", []) if '"win_' in t["query"] or "nvidia_smi" in t["query"]]
    print("removed:", "; ".join(removed), "\nstill Windows-only:", left or "none")


main()
