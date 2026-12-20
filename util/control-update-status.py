import json
import math
import os
import re
import stat
from datetime import datetime, timezone

UPDATE_STATUS_FILE = "update-check-status.json"
_VERSION = re.compile(r"[0-9]{1,6}(\.[0-9]{1,6}){0,3}")
_STAMP = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")
_HEX16 = re.compile(r"[0-9a-f]{16}")
_REASONS = re.compile("|".join([
    re.escape("this appliance image carries no pithead updater; nothing was checked"),
    re.escape("the image updater refused the check (exit ") + "[0-9]{1,3}" + re.escape("); its reason is in this rig's journal (journalctl -u rigforge-control-update-check); nothing was changed"),
    re.escape("the image updater did not finish within ") + "[0-9]{1,5}" + re.escape(" seconds; nothing was changed"),
    re.escape("the image updater's answer could not be read; nothing was changed"),
    re.escape("the RigForge release listing could not be read") + "(" + re.escape(" through tor_socks5 (no direct fallback)") + ")?" + re.escape("; nothing was changed"),
    re.escape("refused: the update check request expired after waiting more than 600 seconds; nothing was requested"),
    re.escape("throttled: ") + "(" + re.escape("too soon since the last update check") + "|" + re.escape("the update check cooldown state is unavailable") + ")" + re.escape("; nothing was requested"),
    re.escape("the update check ended before recording an outcome (aborted or killed); nothing was changed"),
    re.escape("could not secure staged update check (processing directory, move, or symlink)"),
    re.escape("could not secure staged update (processing directory, move, or symlink)"),
    re.escape("refused: the staged update request was malformed; nothing was changed"),
    re.escape("refused: the update request expired after waiting more than 600 seconds; nothing was requested"),
    re.escape("refused: this rig is not an appliance image; update it with the git upgrade path (control_upgrade); nothing was changed"),
    re.escape("this appliance image carries no pithead updater; nothing was updated"),
    re.escape("refused: the image updater is not root-owned or is writable by others; nothing was changed"),
    re.escape("the image updater refused the update (exit ") + "[0-9]{1,3}" + re.escape("); its reason is in this rig's journal (journalctl -u rigforge-control-update); nothing was changed"),
    re.escape("the image updater did not finish within ") + "[0-9]{1,5}" + re.escape(" seconds; check this rig's journal (journalctl -u rigforge-control-update)"),
    re.escape("the image updater finished without recording a pending update; check this rig's journal (journalctl -u rigforge-control-update)"),
    re.escape("the image updater verified the update and is rebooting this rig; the verdict is recorded after the boot"),
    re.escape("the image updater recorded a pending update but did not confirm the reboot; check this rig; the verdict is recorded after the boot"),
    re.escape("the image updater had not settled the update when the wait ended; check this rig (journalctl -u rigforge-control-update)"),
    re.escape("the updated image did not come up and the bootloader fell back; this rig runs the previous version"),
    re.escape("the image updater's record no longer matches this update; check this rig"),
    re.escape("the update run ended before recording an outcome (aborted or killed); check this rig's journal (journalctl -u rigforge-control-update)"),
]))
_NOTES = ("the release channel may have replayed an older listing", "the release channel may be stale or frozen", "standalone install: update with the git upgrade path")
_RIGFORGE_NOTES = ("RigForge ships inside the OS bundle on an appliance",)


def _known(value, allowed):
    return value if isinstance(value, str) and value in allowed else None


def _reason(value):
    return value if isinstance(value, str) and _REASONS.fullmatch(value) else None


def _scrub(value, secrets):
    if isinstance(value, dict):
        return {k: _scrub(v, secrets) for k, v in value.items()}
    if isinstance(value, str) and any(t and t.lower() in value.lower() for t in secrets):
        return None
    return value


def _version(value):
    return value if isinstance(value, str) and _VERSION.fullmatch(value) else None


def _bare_version(value):
    return value if isinstance(value, str) and re.fullmatch(r"[0-9]{1,6}(\.[0-9]{1,6}){2}", value) else None


def _stamp(value):
    if not isinstance(value, str) or not _STAMP.fullmatch(value):
        return None
    try:
        datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return None
    return value


def _release(rec):
    rec = rec if isinstance(rec, dict) else {}
    return {"running": _version(rec.get("running")), "available": _version(rec.get("available")), "newer": rec.get("newer") if isinstance(rec.get("newer"), bool) else None}


def update_status_view(rec, secrets=(), now=None):
    out = {"status": rec.get("status") if rec.get("status") in ("started", "applied", "failed", "rejected", "throttled", "rolled_back") else None,
           "change_id": rec.get("change_id") if isinstance(rec.get("change_id"), str) and _HEX16.fullmatch(rec["change_id"]) else None,
           "applied_at": _stamp(rec.get("applied_at")), "reason": _reason(rec.get("reason"))}
    when = out["applied_at"]
    if when:
        then = datetime.strptime(when, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        out["age_seconds"] = max(0, int(((now or datetime.now(timezone.utc)) - then).total_seconds()))
    check = rec.get("update_check")
    if isinstance(check, dict):
        os_rec = check.get("os")
        rf = _release(check.get("rigforge"))
        if isinstance(check.get("rigforge"), dict):
            rf["note"] = _known(check["rigforge"].get("note"), _RIGFORGE_NOTES)
        out["update_check"] = {"kind": check.get("kind") if check.get("kind") in ("appliance", "standalone") else None,
                               "listing_seen_at": _stamp(check.get("listing_seen_at")),
                               "os": _release(os_rec) if isinstance(os_rec, dict) else None,
                               "rigforge": rf, "note": _known(check.get("note"), _NOTES)}
    update = rec.get("update")
    if isinstance(update, dict):
        out["update"] = {"state": _known(update.get("state"), ("pending", "refused", "updated", "rolled_back")), "from": _bare_version(update.get("from")), "to": _bare_version(update.get("to"))}
    return _scrub(out, secrets)


def _refuse(text):
    raise ValueError("non-finite number %s" % text)


def _load_record(state_dir, name, label):
    try:
        fd = os.open(os.path.join(state_dir, name), os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None, None
    except OSError:
        return None, (500, "Internal Server Error", {"error": "the %s record could not be read" % label})
    try:
        raw = os.read(fd, 65537) if stat.S_ISREG(os.fstat(fd).st_mode) else b""
    except OSError:
        raw = b""
    finally:
        os.close(fd)
    try:
        rec = json.loads(raw, parse_constant=_refuse, parse_float=lambda t: float(t) if math.isfinite(float(t)) else _refuse(t)) if len(raw) <= 65536 else None
    except (ValueError, RecursionError):
        rec = None
    if not isinstance(rec, dict):
        return None, (500, "Internal Server Error", {"error": "the %s record is unreadable" % label})
    return rec, None


def update_status_response(state_dir, secrets=()):
    check, err = _load_record(state_dir, UPDATE_STATUS_FILE, "update check")
    if err:
        return err
    apply, err = _load_record(state_dir, UPDATE_APPLY_FILE, "update")
    if err:
        return err
    if check is None and apply is None:
        return 503, "Service Unavailable", {"status": "no update check recorded yet"}
    if check is None or apply is None:
        return 200, "OK", update_status_view(check if apply is None else apply, secrets)
    newer, other = (apply, check) if (_stamp(apply.get("applied_at")) or "") >= (_stamp(check.get("applied_at")) or "") else (check, apply)
    out = update_status_view(newer, secrets)
    for key, value in update_status_view(other, secrets).items():
        if key in ("update_check", "update") and key not in out:
            out[key] = value
    return 200, "OK", out
