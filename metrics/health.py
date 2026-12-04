#!/usr/bin/env python3
"""Health of the loop and quality of each barrier. dashboard.py shows both; this file has no I/O except reading
the result folders of the kit.

Loop health: does the loop turn, or does it only look green?
  time to barrier   days from the incident date to the close date (closed incidents with both dates)
  open incidents    age in days; older than OVERDUE_DAYS is overdue
  Harness² steps    steps with a gate decision, accepted, adopted (h2/results, h2/adopted)
  bench freshness   days since the newest bench result folder (bench/results/<YYYY-MM-DD...>)

Barrier quality: is each barrier worth what it costs?
  blocked, asked      events of the error store
  human allowed       an "ask" with no rejection in the same session within ASK_WINDOW: the human allowed it.
                      An estimate: the transcript does not link a rejection to the hook question.
  verdict             a barrier that asks and the human always allows is a false positive: make it narrower;
                      a barrier silent for SILENT_DAYS is a candidate for review (does it cost tokens or time?)
"""
import datetime as dt
import json
import re
import statistics
from pathlib import Path

OVERDUE_DAYS = 7
SILENT_DAYS = 30
ASK_WINDOW = dt.timedelta(minutes=10)
DATE = re.compile(r"^(\d{4}-\d{2}-\d{2})")


def _day(s):
    m = DATE.match(s or "")
    return dt.datetime.strptime(m.group(1), "%Y-%m-%d") if m else None


def _pctl(vals, q):
    if not vals:
        return None
    v = sorted(vals)
    return v[min(len(v) - 1, round(q * (len(v) - 1)))]


def loop_health(incidents, now, kit: Path):
    ttb = []
    for i in incidents:
        a, b = _day(i.get("date")), _day(i.get("closed"))
        if i.get("status") == "closed" and a and b and b >= a:
            ttb.append((b - a).days)
    opened = []
    for i in incidents:
        a = _day(i.get("date"))
        if i.get("status") == "open" and a:
            opened.append({"id": i["id"], "title": i.get("title", ""), "repo": i.get("repo", ""), "age": (now - a).days})
    opened.sort(key=lambda x: -x["age"])

    steps, accepted = [], 0
    for d in sorted((kit / "h2" / "results").glob("*/decision.json")) if (kit / "h2" / "results").is_dir() else []:
        try:
            dec = json.loads(d.read_text(encoding="utf-8"))
        except ValueError:
            continue
        steps.append(d.parent.name)
        accepted += bool(dec.get("adopt"))
    adopted = sorted(p.name for p in (kit / "h2" / "adopted").iterdir() if p.is_dir()) if (kit / "h2" / "adopted").is_dir() else []
    last_step = max((_day(s) for s in steps if _day(s)), default=None)
    benches = [_day(p.name) for p in (kit / "bench" / "results").iterdir() if p.is_dir() and _day(p.name)] \
        if (kit / "bench" / "results").is_dir() else []
    last_bench = max(benches, default=None)
    return {
        "ttb_median": statistics.median(ttb) if ttb else None, "ttb_p90": _pctl(ttb, 0.9), "ttb_n": len(ttb),
        "open": opened, "overdue": sum(1 for o in opened if o["age"] > OVERDUE_DAYS),
        "h2_steps": len(steps), "h2_accepted": accepted, "h2_adopted": len(adopted),
        "h2_days_since": (now - last_step).days if last_step else None,
        "bench_days_since": (now - last_bench).days if last_bench else None,
    }


def barrier_quality(events, sessions, now, names=None):
    rej = {s["id"]: s.get("rej_ts", []) for s in sessions}
    B = {}
    for e in events:
        b = e.get("barrier") or e.get("name")
        if not b or e.get("outcome") not in ("blocked", "failed", "asked"):
            continue
        x = B.setdefault(b, {"barrier": b, "name": (names or {}).get(b, e.get("name", "")), "blocked": 0, "asked": 0,
                             "allowed": 0, "denied": 0, "unknown": 0, "last": e["_ts"]})
        x["last"] = max(x["last"], e["_ts"])
        if e["outcome"] != "asked":
            x["blocked"] += 1
            continue
        x["asked"] += 1
        sid = (e.get("session") or "").strip()
        if sid not in rej:
            x["unknown"] += 1
        elif any(e["_ts"] <= t <= e["_ts"] + ASK_WINDOW for t in rej[sid] if t):
            x["denied"] += 1
        else:
            x["allowed"] += 1
    out = []
    for x in B.values():
        known = x["allowed"] + x["denied"]
        x["allowed_share"] = round(100 * x["allowed"] / known) if known else None
        x["days_silent"] = (now - x["last"]).days
        if known >= 5 and x["allowed_share"] >= 90:
            x["verdict"], x["tone"] = "человек всегда разрешает: сузить барьер", "warning"
        elif x["days_silent"] >= SILENT_DAYS:
            x["verdict"], x["tone"] = f"молчит {x['days_silent']} дн.: проверить цену", "neutral"
        elif x["denied"]:
            x["verdict"], x["tone"] = "человек отклоняет: барьер нужен", "good"
        else:
            x["verdict"], x["tone"] = "работает", "good"
        x["last"] = x["last"].strftime("%Y-%m-%d")
        out.append(x)
    return sorted(out, key=lambda x: -(x["blocked"] + x["asked"]))


def team(events, incidents, now, days=28):
    """The team view of a shared error store (project mode --team-store): per author and per project.
    Sessions stay on each machine, so this view has events and incidents, not calls or cost."""
    since = now - dt.timedelta(days=days)
    rows = {"authors": {}, "projects": {}}
    for e in events:
        if e["_ts"] < since or e.get("outcome") not in ("blocked", "failed", "asked"):
            continue
        for kind, key in (("authors", e.get("_author") or "?"), ("projects", e.get("repo") or "?")):
            x = rows[kind].setdefault(key, {"name": key, "blocked": 0, "asked": 0, "barriers": set(), "last": e["_ts"]})
            x["blocked" if e["outcome"] != "asked" else "asked"] += 1
            x["barriers"].add(e.get("barrier") or e.get("name") or "?")
            x["last"] = max(x["last"], e["_ts"])
    for i in incidents:
        x = rows["projects"].setdefault(i.get("repo") or "?", {"name": i.get("repo") or "?", "blocked": 0, "asked": 0,
                                                                "barriers": set(), "last": None})
        x["open"] = x.get("open", 0) + (i.get("status") == "open")
    out = {}
    for kind, d in rows.items():
        out[kind] = sorted(({**x, "barriers": ", ".join(sorted(x["barriers"]))[:60], "open": x.get("open", 0),
                             "last": x["last"].strftime("%Y-%m-%d") if x["last"] else "—"} for x in d.values()),
                           key=lambda x: -(x["blocked"] + x["asked"]))
    return out
