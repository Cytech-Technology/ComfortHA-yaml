"""Runtime dashboard permission and Home Assistant ingress identity.

The dashboard-change opt-in is device-wide and stored under /data. The actor
identity comes from the Supervisor ingress headers; the add-on's own websocket
token is a Core admin, so the actor check is what keeps non-admin users from
using that power through the panel.
"""

from __future__ import annotations

import json
import logging
import os
import re
import threading
from dataclasses import dataclass
from enum import Enum
from pathlib import Path

from ha_client import HAError, HAClient

log = logging.getLogger(__name__)

SETTINGS_VERSION = 1
_USER_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")


class DashboardSettings:
    """Device-wide ``allow_dashboard_changes`` flag, persisted under /data."""

    def __init__(self, data_dir: Path | str) -> None:
        self._path = Path(data_dir) / "settings.json"
        self._lock = threading.Lock()
        self._allow = False
        self._load()

    def _load(self) -> None:
        try:
            with open(self._path, encoding="utf-8") as handle:
                data = json.load(handle)
        except FileNotFoundError:
            return
        except (OSError, ValueError):
            log.warning("dashboard settings file is unreadable; changes are off")
            return
        if not isinstance(data, dict):
            log.warning("dashboard settings file has an unexpected shape")
            return
        self._allow = data.get("allow_dashboard_changes") is True

    @property
    def allow_dashboard_changes(self) -> bool:
        with self._lock:
            return self._allow

    def set_allow_dashboard_changes(self, value: bool) -> None:
        value = bool(value)
        with self._lock:
            self._path.parent.mkdir(parents=True, exist_ok=True)
            temporary = self._path.with_name(self._path.name + ".tmp")
            payload = {
                "version": SETTINGS_VERSION,
                "allow_dashboard_changes": value,
            }
            with open(temporary, "w", encoding="utf-8") as handle:
                json.dump(payload, handle)
                handle.write("\n")
            try:
                os.chmod(temporary, 0o600)
            except OSError:
                pass
            os.replace(temporary, self._path)
            self._allow = value


@dataclass(frozen=True)
class IngressIdentity:
    user_id: str = ""
    group_ids: tuple[str, ...] = ()

    @property
    def is_admin_hint(self) -> bool:
        return bool(self.user_id) and "system-admin" in self.group_ids

    @classmethod
    def from_headers(cls, headers) -> "IngressIdentity":
        raw_id = str(headers.get("X-Remote-User-Id") or "").strip()
        user_id = raw_id if _USER_ID_RE.fullmatch(raw_id) else ""
        raw_groups = str(headers.get("X-Remote-User-Groups") or "")
        groups = tuple(
            part.strip() for part in raw_groups.split(",") if part.strip()
        )
        return cls(user_id=user_id, group_ids=groups)


class AdminCheck(Enum):
    OK = "ok"
    MISSING_IDENTITY = "missing_identity"
    NOT_ADMIN = "not_admin"
    UNAVAILABLE = "unavailable"


def resolve_admin(ha: HAClient | None, identity: IngressIdentity) -> bool:
    """Fast per-request check for the UI and chat actor.

    The ingress headers are set by the Supervisor and stripped from client
    requests. When the groups header is present we trust its admin hint;
    otherwise ask Home Assistant. Any failure is a no (fail closed).
    """
    if ha is None or not identity.user_id:
        return False
    if identity.group_ids:
        return identity.is_admin_hint
    try:
        return ha.is_admin_user(identity.user_id)
    except HAError:
        log.warning("could not verify the ingress user's admin status")
        return False


def verify_admin(ha: HAClient | None, identity: IngressIdentity) -> AdminCheck:
    """Stricter check for the security-sensitive settings POST."""
    if not identity.user_id:
        return AdminCheck.MISSING_IDENTITY
    if identity.group_ids and not identity.is_admin_hint:
        return AdminCheck.NOT_ADMIN
    if ha is None:
        return AdminCheck.UNAVAILABLE
    try:
        return AdminCheck.OK if ha.is_admin_user(identity.user_id) else AdminCheck.NOT_ADMIN
    except HAError:
        log.warning("could not verify the ingress user's admin status")
        return AdminCheck.UNAVAILABLE
