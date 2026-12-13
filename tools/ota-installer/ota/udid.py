"""UDIDs in one canonical form (upper case).

Devices report their UDID in upper case (00008140-001A2B3C4D5E6F70), but App Store Connect does not promise to
answer in the case a device was registered with. Every comparison goes through `canon()`, and everything this
server stores is canonical. `migrate()` rewrites rows stored before that rule, merging devices that differ only
in case (they were the same device all along).
"""
from __future__ import annotations

import logging

from .db import DB

log = logging.getLogger("ota.udid")

# which row survives when two device rows differ only in case: the most "advanced" one
_STATE_RANK = {"registered": 0, "approved": 1, "error": 2, "removed": 3}


def canon(udid: str | None) -> str:
    return (udid or "").strip().upper()


def migrate(db: DB) -> int:
    """Make every stored UDID canonical. Idempotent (a no-op once done); returns the number of changes."""
    changed = 0
    with db.tx():
        groups: dict[str, list] = {}
        for r in db.q("SELECT * FROM devices"):
            groups.setdefault(canon(r["udid"]), []).append(r)
        for c, rows in groups.items():
            if len(rows) == 1 and rows[0]["udid"] == c:
                continue
            keep = min(rows, key=lambda r: (_STATE_RANK.get(r["state"], 9), r["asc_id"] is None,
                                            -(r["updated_at"] or 0)))
            for r in rows:  # delete the duplicates first: the primary key is case-sensitive
                if r["udid"] != keep["udid"]:
                    db.x("DELETE FROM devices WHERE udid=?", (r["udid"],))
                    changed += 1
            if keep["udid"] != c:
                db.x("UPDATE devices SET udid=? WHERE udid=?", (c, keep["udid"]))
                changed += 1
        for r in db.q("SELECT id, udid FROM requests WHERE udid IS NOT NULL"):
            if r["udid"] != canon(r["udid"]):
                db.x("UPDATE requests SET udid=? WHERE id=?", (canon(r["udid"]), r["id"]))
                changed += 1
        build = db.get("current_build")
        if build and isinstance(build.get("udids"), list):
            fixed = sorted({canon(u) for u in build["udids"]})
            if fixed != build["udids"]:
                db.put("current_build", {**build, "udids": fixed})
                changed += 1
        profiles = db.get("profiles")
        if isinstance(profiles, dict):
            fixed_p = {b: ({**p, "udids": sorted({canon(u) for u in p["udids"]})}
                           if isinstance(p, dict) and isinstance(p.get("udids"), list) else p)
                       for b, p in profiles.items()}
            if fixed_p != profiles:
                db.put("profiles", fixed_p)
                changed += 1
    if changed:
        log.info("normalised %d stored UDID value(s) to upper case", changed)
    return changed
