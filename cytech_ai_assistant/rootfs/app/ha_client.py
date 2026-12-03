"""Home Assistant Core client.

REST reads are GET-only. The only writes are the typed Lovelace websocket
operations used for owner-approved dashboard changes; there is deliberately
no generic websocket-command method and no service-call method exposed to the
model.
"""

from __future__ import annotations

import itertools
import json
import logging
import time
from datetime import datetime, timedelta, timezone
from urllib.parse import quote

import requests
import websocket

log = logging.getLogger(__name__)


class HAError(RuntimeError):
    def __init__(self, message: str, status: int | None = None) -> None:
        super().__init__(message)
        self.status = status


class HAWSCommandError(HAError):
    """A Home Assistant websocket command returned success=false."""

    def __init__(
        self,
        message: str,
        code: str = "error",
        translation_key: str = "",
    ) -> None:
        super().__init__(message)
        self.code = code
        self.translation_key = translation_key


class HAClient:
    def __init__(
        self,
        base_url: str,
        token: str,
        timeout: float = 10.0,
        max_json_bytes: int = 5_000_000,
        max_text_bytes: int = 2_000_000,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.timeout = timeout
        self.max_json_bytes = max_json_bytes
        self.max_text_bytes = max_text_bytes
        self._token = token
        self._ws_ids = itertools.count(1)
        self._session = requests.Session()
        self._session.headers.update(
            {
                "Authorization": f"Bearer {token}",
                "Accept": "application/json",
            }
        )

    def _get(self, path: str, params: dict | None = None, raw: bool = False):
        url = f"{self.base_url}/{path.lstrip('/')}"
        limit = self.max_text_bytes if raw else self.max_json_bytes
        try:
            response = self._session.get(
                url, params=params, timeout=self.timeout, stream=True
            )
        except requests.RequestException as exc:
            log.warning("Home Assistant request failed: %s", type(exc).__name__)
            raise HAError(
                "Cannot reach Home Assistant right now. Check that Home "
                "Assistant is running and try again."
            ) from exc

        with response:
            status = response.status_code
            if status in (401, 403):
                raise HAError(
                    "Home Assistant rejected the add-on's access. Restart the "
                    "add-on, or reinstall it so it receives a fresh token.",
                    status,
                )
            if status == 404:
                raise HAError("Home Assistant has no record for that item.", 404)
            if status >= 400:
                raise HAError(
                    f"Home Assistant returned an error (HTTP {status}).", status
                )

            chunks = bytearray()
            truncated = False
            for chunk in response.iter_content(64 * 1024):
                if not chunk:
                    continue
                chunks.extend(chunk)
                if len(chunks) >= limit:
                    truncated = True
                    break

        if raw:
            text = chunks.decode("utf-8", errors="replace")
            if truncated:
                text += "\n[output truncated]"
            return text

        try:
            return json.loads(chunks.decode("utf-8", errors="replace"))
        except ValueError as exc:
            raise HAError("Home Assistant returned an unexpected response.") from exc

    # ---- read-only endpoints used by the tools -------------------------

    def api_status(self) -> dict:
        return self._get("")

    def config(self) -> dict:
        return self._get("config")

    def states(self) -> list:
        return self._get("states")

    def state(self, entity_id: str) -> dict:
        return self._get(f"states/{quote(entity_id, safe='._')}")

    def history(self, entity_id: str, hours: int) -> list:
        start = datetime.now(timezone.utc) - timedelta(hours=hours)
        start_text = start.strftime("%Y-%m-%dT%H:%M:%SZ")
        return self._get(
            f"history/period/{quote(start_text, safe='')}",
            params={
                "filter_entity_id": entity_id,
                "minimal_response": 1,
                "no_attributes": 1,
            },
        )

    def error_log(self) -> str:
        """Return recent warnings and errors recorded by Home Assistant.

        Home Assistant OS (Supervisor) stopped writing home-assistant.log by
        default, so /api/error_log returns 404 there. Fall back to the
        system_log integration's in-memory entries over the websocket API;
        those are the same recent WARNING/ERROR records the UI shows.
        """
        try:
            return self._get("error_log", raw=True)
        except HAError as exc:
            if exc.status != 404:
                raise
        return self._system_log_entries()

    def _websocket_url(self) -> str:
        base = self.base_url.rstrip("/")
        if base.endswith("/api"):
            base = base[:-4]
        if base.startswith("https://"):
            base = "wss://" + base[len("https://") :]
        elif base.startswith("http://"):
            base = "ws://" + base[len("http://") :]
        return base.rstrip("/") + "/websocket"

    def _ws_command(
        self,
        command_type: str,
        payload: dict | None = None,
        timeout: float | None = None,
    ):
        """Run one Home Assistant websocket command and return its result.

        Private on purpose: the model may only reach the typed Lovelace
        methods below, never an arbitrary command.
        """
        wait = timeout or self.timeout
        deadline = time.monotonic() + wait
        try:
            ws = websocket.create_connection(
                self._websocket_url(), timeout=wait
            )
        except Exception as exc:
            log.warning("Home Assistant websocket failed: %s", type(exc).__name__)
            raise HAError(
                "Cannot reach Home Assistant right now. Check that Home "
                "Assistant is running and try again."
            ) from exc

        try:
            first = json.loads(ws.recv())
            if isinstance(first, dict) and first.get("type") == "auth_required":
                ws.send(
                    json.dumps(
                        {"type": "auth", "access_token": self._token}
                    )
                )
                auth = json.loads(ws.recv())
                if not isinstance(auth, dict) or auth.get("type") != "auth_ok":
                    raise HAError(
                        "Home Assistant rejected the add-on's access. Restart "
                        "the add-on, or reinstall it so it receives a fresh "
                        "token.",
                        401,
                    )
            elif not (
                isinstance(first, dict) and first.get("type") == "auth_ok"
            ):
                raise HAError(
                    "Home Assistant returned an unexpected websocket response."
                )

            message_id = next(self._ws_ids)
            message = dict(payload or {})
            message["id"] = message_id
            message["type"] = command_type
            ws.send(json.dumps(message))

            ignored = 0
            while True:
                if time.monotonic() > deadline:
                    raise HAError(
                        "Home Assistant did not answer in time. Please try "
                        "again."
                    )
                raw = ws.recv()
                if not raw:
                    continue
                try:
                    response = json.loads(raw)
                except ValueError as exc:
                    raise HAError(
                        "Home Assistant returned an unexpected websocket "
                        "response."
                    ) from exc
                if not isinstance(response, dict):
                    continue
                if response.get("type") == "event":
                    continue
                if response.get("id") != message_id:
                    ignored += 1
                    if ignored > 100:
                        raise HAError(
                            "Home Assistant returned an unexpected websocket "
                            "response."
                        )
                    continue
                if response.get("success"):
                    return response.get("result")
                error = (
                    response.get("error")
                    if isinstance(response.get("error"), dict)
                    else {}
                )
                text = str(
                    error.get("message")
                    or "Home Assistant returned an error while running the "
                    "command."
                ).strip()
                text = text.splitlines()[0][:300]
                raise HAWSCommandError(
                    text,
                    code=str(error.get("code") or "error"),
                    translation_key=str(error.get("translation_key") or ""),
                )
        except HAError:
            raise
        except Exception as exc:
            log.warning(
                "Home Assistant websocket command failed: %s",
                type(exc).__name__,
            )
            raise HAError(
                "Cannot reach Home Assistant right now. Check that Home "
                "Assistant is running and try again."
            ) from exc
        finally:
            try:
                ws.close()
            except Exception:  # a failed close must not hide the result
                pass

    def _system_log_entries(self) -> str:
        entries = self._ws_command("system_log/list")
        if not isinstance(entries, list):
            raise HAError("Home Assistant returned an unexpected log.")
        return self._format_system_log(entries)

    # ---- dashboard reads/writes (typed; owner-approved writes only) ---

    _DASHBOARD_KEYS = (
        "url_path",
        "id",
        "mode",
        "title",
        "icon",
        "filename",
        "show_in_sidebar",
        "require_admin",
    )

    @classmethod
    def _dashboard_entry(cls, item: dict) -> dict:
        entry = {}
        for key in cls._DASHBOARD_KEYS:
            if key in item:
                entry[key] = item[key]
        return entry

    def list_dashboards(self) -> list:
        result = self._ws_command("lovelace/dashboards/list")
        if isinstance(result, dict):
            result = result.get("dashboards")
        if not isinstance(result, list):
            raise HAError("Home Assistant returned an unexpected dashboard list.")
        entries = []
        for item in result:
            if not isinstance(item, dict):
                continue
            url_path = item.get("url_path")
            if not isinstance(url_path, str) or not url_path.strip():
                continue
            entries.append(self._dashboard_entry(item))
        return entries

    def get_dashboard_config(self, url_path: str, force: bool = False) -> dict:
        payload = {"url_path": url_path}
        if force:
            payload["force"] = True
        result = self._ws_command("lovelace/config", payload)
        if isinstance(result, str):
            try:
                result = json.loads(result)
            except ValueError as exc:
                raise HAError(
                    "Home Assistant returned an unexpected dashboard "
                    "configuration."
                ) from exc
        if not isinstance(result, dict):
            raise HAError(
                "Home Assistant returned an unexpected dashboard configuration."
            )
        return result

    def save_dashboard_config(self, url_path: str, config: dict) -> None:
        self._ws_command(
            "lovelace/config/save",
            {"url_path": url_path, "config": config},
            timeout=15.0,
        )

    def create_dashboard(
        self,
        url_path: str,
        title: str,
        icon: str | None = None,
        show_in_sidebar: bool = True,
        require_admin: bool = False,
    ) -> dict:
        payload = {
            "url_path": url_path,
            "title": title,
            "show_in_sidebar": show_in_sidebar,
            "require_admin": require_admin,
        }
        if icon:
            payload["icon"] = icon
        result = self._ws_command("lovelace/dashboards/create", payload)
        if not isinstance(result, dict):
            raise HAError("Home Assistant returned an unexpected dashboard record.")
        return self._dashboard_entry(result)

    def is_admin_user(self, user_id: str) -> bool:
        """True when the ingress user is an active Home Assistant admin."""
        if not user_id:
            return False
        result = self._ws_command("config/auth/list")
        if not isinstance(result, list):
            raise HAError("Home Assistant returned an unexpected user list.")
        for user in result:
            if not isinstance(user, dict) or user.get("id") != user_id:
                continue
            if user.get("is_active") is not True:
                return False
            if user.get("system_generated") is True:
                return False
            groups = user.get("group_ids") or []
            return bool(user.get("is_owner")) or (
                isinstance(groups, list) and "system-admin" in groups
            )
        return False

    @staticmethod
    def _format_system_log(entries: list) -> str:
        def order(entry: dict) -> float:
            stamp = entry.get("timestamp")
            return stamp if isinstance(stamp, (int, float)) else 0.0

        lines = []
        for entry in sorted(
            (item for item in entries if isinstance(item, dict)), key=order
        ):
            parts = entry.get("message")
            if isinstance(parts, (list, tuple)) and parts:
                text = str(parts[0])
                args = parts[1:]
                if args:
                    try:
                        text = text % tuple(args)
                    except (TypeError, ValueError):
                        text = " ".join(str(part) for part in parts)
            else:
                text = str(parts or "")

            source = entry.get("source")
            if isinstance(source, (list, tuple)):
                source_text = "/".join(str(part) for part in source)
            else:
                source_text = str(source or "")

            stamp = entry.get("timestamp")
            if isinstance(stamp, (int, float)):
                timestamp = datetime.fromtimestamp(
                    stamp, tz=timezone.utc
                ).isoformat(timespec="seconds")
            else:
                timestamp = str(stamp or "")

            line = (
                f"{timestamp} {entry.get('level') or ''} "
                f"[{source_text}] {text}"
            ).strip()
            exception = entry.get("exception")
            if exception:
                if isinstance(exception, (list, tuple)):
                    exception = "".join(str(part) for part in exception)
                line += "\n" + str(exception)
            lines.append(line)
        return "\n".join(lines)
