# wintelefluxana: GPU PCIe link-recovery classifier (Telegraf processors.starlark).
#
# HWiNFO's "Recovery Count" on a GPU counts PCIe link retrains. Some are expected (the link
# drops to a lower speed at idle to save power and retrains when load returns, or the driver
# resets the GPU); a recovery while the GPU is busy and the link is steady at its full speed
# is suspicious. This processor turns each increase of the counter into a gpu_pcie_health
# point and classifies it conservatively, using only evidence observed close in time:
#
#   recoveries                   every counted recovery (always = sum of the four below)
#   recoveries_under_load        GPU load >= LOAD_THRESHOLD and the link steady at its reference
#                                speed before and at the recovery: SUSPECTED abnormal
#   recoveries_link_transition   the link speed changed, or sat below its reference speed,
#                                around the recovery (power saving or a reset)
#   recoveries_low_load          link steady at the reference speed, GPU load below the threshold
#   recoveries_unclassified      not enough fresh evidence (missing/stale load or link speed,
#                                unknown reference speed, or a gap/restart since the last count)
#   recoveries_other             legacy field: recoveries - recoveries_under_load
#
# None of these categories proves or rules out a hardware fault; they say what was observed.
#
# Reference speed: the highest link speed seen since Telegraf started, trusted only after
# MIN_LINK_SAMPLES link readings. (A negotiated-capability reference would be better, but neither
# HWiNFO's readings nor Telegraf's nvidia_smi input report the maximum link generation.)
#
# Robustness: state is kept per GPU sensor and per timestamp. Out-of-order readings never replace
# newer ones. A counter that goes down (driver reset, HWiNFO restart) re-baselines and emits
# counter_reset=1. After Telegraf starts, the first count only sets the baseline.
#
# Constants (required) come from [processors.starlark.constants]:
#   WINDOW_NS, MAX_GAP_NS (nanoseconds), LOAD_THRESHOLD (percent), MIN_LINK_SAMPLES.

state = {"gpus": {}}

def _gpu(name):
    g = state["gpus"].get(name)
    if g == None:
        g = {"load": None, "load_t": 0, "link": None, "link_t": 0, "prev_link": None, "prev_link_t": 0,
             "max_link": 0.0, "link_n": 0, "rc": None, "rc_t": 0}
        state["gpus"][name] = g
    return g

def _fresh(t_obs, t_ref, window):
    d = t_ref - t_obs
    if d < 0:
        d = -d
    return t_obs > 0 and d <= window

def apply(metric):
    sensor = metric.tags.get("sensorName", "")
    rn = metric.tags.get("readingName", "")
    if rn not in ("Recovery Count", "GPU Core Load", "PCIe Link Speed"):
        return metric
    if not (sensor.startswith("GPU [#") or sensor.startswith("dGPU [#")):
        return metric
    g = _gpu(sensor)
    t = metric.time

    if rn == "GPU Core Load":
        v = metric.fields.get("usage")
        if v != None and t >= g["load_t"]:
            g["load"] = float(v)
            g["load_t"] = t
        return metric

    if rn == "PCIe Link Speed":
        v = metric.fields.get("other")
        if v != None and t >= g["link_t"]:
            g["prev_link"] = g["link"]
            g["prev_link_t"] = g["link_t"]
            g["link"] = float(v)
            g["link_t"] = t
            g["link_n"] = g["link_n"] + 1
            if float(v) > g["max_link"]:
                g["max_link"] = float(v)
        return metric

    cur = metric.fields.get("other")
    if cur == None:
        return metric
    if t < g["rc_t"]:
        return metric                      # out of order: an older count, ignore
    prev = g["rc"]
    prev_t = g["rc_t"]
    g["rc"] = cur
    g["rc_t"] = t
    if prev == None:
        return metric                      # first count since Telegraf started: baseline only
    if cur < prev:
        m = Metric("gpu_pcie_health")
        m.tags["host"] = metric.tags.get("host", "")
        m.tags["gpu"] = sensor
        m.fields["counter_reset"] = 1
        m.fields["recoveries"] = 0
        m.time = t
        return [metric, m]
    if cur == prev:
        return metric

    window = int(WINDOW_NS)
    max_gap = int(MAX_GAP_NS)
    threshold = float(LOAD_THRESHOLD)
    min_samples = int(MIN_LINK_SAMPLES)

    delta = int(cur - prev)
    ref = None
    if g["link_n"] >= min_samples and g["max_link"] > 0:
        ref = g["max_link"]

    load_ok = g["load"] != None and _fresh(g["load_t"], t, window)
    link_ok = g["link"] != None and _fresh(g["link_t"], t, window)
    prev_ok = g["prev_link"] != None and _fresh(g["prev_link_t"], t, window * 2)

    cat = "unclassified"
    if t - prev_t > max_gap:
        cat = "unclassified"               # the increase happened somewhere in a gap: no evidence
    elif link_ok and ref != None and (g["link"] < ref or (prev_ok and g["prev_link"] != g["link"])):
        cat = "link_transition"
    elif link_ok and prev_ok and ref != None and load_ok:
        cat = "under_load" if g["load"] >= threshold else "low_load"

    m = Metric("gpu_pcie_health")
    m.tags["host"] = metric.tags.get("host", "")
    m.tags["gpu"] = sensor
    m.fields["recoveries"] = delta
    m.fields["recoveries_under_load"] = delta if cat == "under_load" else 0
    m.fields["recoveries_link_transition"] = delta if cat == "link_transition" else 0
    m.fields["recoveries_low_load"] = delta if cat == "low_load" else 0
    m.fields["recoveries_unclassified"] = delta if cat == "unclassified" else 0
    m.fields["recoveries_other"] = 0 if cat == "under_load" else delta
    m.fields["classification"] = cat
    if load_ok:
        m.fields["gpu_load"] = float(g["load"])
    if link_ok:
        m.fields["link_speed_gts"] = float(g["link"])
    if ref != None:
        m.fields["link_reference_gts"] = float(ref)
    m.time = t
    return [metric, m]
