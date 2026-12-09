"""AI usage, packaged for the iPhone (read-only, Mac to phone).

Two payloads, each published by the Mac as its own CloudKit record:

- limits: the usage-limit windows behind the board's dials. Small, and
  republished whenever a reading changes.
- summary: what the AI usage panel shows: spend per project per day (for the
  chart) and the 30/90/360-day tables ending today. Larger and slower to
  compute, so the Mac refreshes it at most every few minutes.

Each payload carries a ``content_hash`` over everything but its generation
time, so the Mac republishes only when something a phone shows has changed.
Time-dependent fields (elapsed share, pace, staleness) are recomputed on the
phone from the window's start and reset times, as the board's page does.
"""
from __future__ import annotations

import hashlib
import json
from datetime import date, timedelta
from typing import Any, Callable

SCHEMA_VERSION = 1
WINDOW_SPANS = (30, 90, 360)
HISTORY_DAYS = 400

# Window fields that don't depend on the time of the request.
_LIMIT_FIELDS = (
    "provider", "provider_label", "window", "label", "short", "window_seconds",
    "status", "used_pct", "window_start", "resets_at", "seen_at",
    "last_reset_at", "last_seen_at", "projection",
)


def content_hash(payload: dict[str, Any]) -> str:
    body = {k: v for k, v in payload.items() if k not in ("generated_at", "content_hash")}
    raw = json.dumps(body, sort_keys=True, separators=(",", ":"), default=str)
    return hashlib.sha256(raw.encode()).hexdigest()


def _finish(payload: dict[str, Any]) -> dict[str, Any]:
    payload["content_hash"] = content_hash(payload)
    return payload


def limits_payload(state: dict[str, Any], generated_at: str) -> dict[str, Any]:
    """The usage-limit windows (``usage_quota.state()``) without the fields
    that change with every request."""
    providers: dict[str, list[dict[str, Any]]] = {}
    for provider, windows in state.get("providers", {}).items():
        out = []
        for w in windows:
            row = {k: w[k] for k in _LIMIT_FIELDS if k in w and w[k] is not None}
            if "seen_at" not in row and w.get("age_seconds") is not None:
                row["seen_at"] = round(state["now"] - w["age_seconds"], 1)
            if isinstance(row.get("projection"), dict):
                # The basis grows every second; the phone doesn't show it.
                row["projection"] = {
                    k: v for k, v in row["projection"].items() if k != "basis_seconds"
                }
            out.append(row)
        providers[provider] = out
    return _finish({
        "schema_version": SCHEMA_VERSION,
        "generated_at": generated_at,
        "config": state.get("config", {}),
        "providers": providers,
    })


def _window_row(r: dict[str, Any]) -> dict[str, Any]:
    return {
        "project_id": r.get("project_id"),
        "name": r.get("name"),
        "share_bp": r.get("share_bp", 0),
        "estimate_micros": r.get("estimate_micros", 0),
        "allocated_micros": r.get("allocated_micros", 0),
        "output_tokens": r.get("output_tokens", 0),
        "unpriced_events": r.get("unpriced_events", 0),
        "by_source": {
            src: {"share_bp": v.get("share_bp", 0)}
            for src, v in (r.get("by_source") or {}).items()
        },
    }


def _window(result: dict[str, Any], since: str, until: str) -> dict[str, Any]:
    totals = result.get("totals", {})
    billing = result.get("billing") or {}
    return {
        "since": since,
        "until": until,
        "totals": {
            "estimate_micros": totals.get("estimate_micros", 0),
            "events": totals.get("events", 0),
            "unpriced_events": totals.get("unpriced_events", 0),
            "output_tokens": totals.get("output_tokens", 0),
        },
        "by_source": {
            src: {"share_bp": v.get("share_bp", 0)}
            for src, v in (result.get("by_source") or {}).items()
        },
        "billing": {
            "configured": bool(billing.get("configured")),
            "billed_micros": billing.get("billed_micros", 0),
            "by_source": {
                src: {
                    "billed_micros": v.get("billed_micros", 0),
                    "unallocated_micros": v.get("unallocated_micros", 0),
                }
                for src, v in (billing.get("by_source") or {}).items()
            },
        },
        "by_method": {
            m: {"estimate_micros": v.get("estimate_micros", 0)}
            for m, v in (result.get("by_method") or {}).items()
        },
        "projects": [
            _window_row(r) for r in result.get("projects", [])
            if r.get("estimate_micros", 0) > 0 or r.get("unpriced_events", 0) > 0
        ],
    }


def summary_payload(
    *,
    config: dict[str, Any],
    by_project: Callable[[str | None, str | None], dict[str, Any]],
    colors: dict[int, str],
    today: date,
    generated_at: str,
) -> dict[str, Any]:
    """The AI usage panel's data. ``by_project(since, until)`` is
    ``usage_ledger.by_project`` with the Mac's time zone bound."""
    base = {
        "schema_version": SCHEMA_VERSION,
        "generated_at": generated_at,
        "enabled": bool(config.get("enabled")),
        "last_scan_at": config.get("last_scan_at"),
        "today": today.isoformat(),
    }
    if not base["enabled"]:
        return _finish(base)
    first = (today - timedelta(days=HISTORY_DAYS - 1)).isoformat()
    history = by_project(first, today.isoformat())
    projects = [
        {
            "project_id": p.get("project_id"),
            "name": p.get("name"),
            "by_day": {d: m for d, m in (p.get("by_day") or {}).items() if m},
        }
        for p in history.get("projects", [])
    ]
    windows = {}
    for days in WINDOW_SPANS:
        since = (today - timedelta(days=days - 1)).isoformat()
        windows[str(days)] = _window(by_project(since, today.isoformat()), since, today.isoformat())
    return _finish({
        **base,
        "history": [p for p in projects if p["by_day"]],
        "windows": windows,
        "colors": {str(pid): c for pid, c in colors.items()},
    })
