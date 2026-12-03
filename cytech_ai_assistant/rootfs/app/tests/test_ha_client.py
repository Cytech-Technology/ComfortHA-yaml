import json

import pytest

import ha_client
from ha_client import HAClient, HAError, HAWSCommandError


def make_client(base_url="http://ha.test/api"):
    return HAClient(base_url, "ha-token")


# ---- websocket URL ----------------------------------------------------


def test_websocket_url_from_http_supervisor():
    client = make_client("http://supervisor/core/api")
    assert client._websocket_url() == "ws://supervisor/core/websocket"


def test_websocket_url_from_https_base():
    client = make_client("https://ha.example.com/api")
    assert client._websocket_url() == "wss://ha.example.com/websocket"


def test_websocket_url_without_api_suffix():
    client = make_client("http://ha.test:8123")
    assert client._websocket_url() == "ws://ha.test:8123/websocket"


# ---- system log formatting -------------------------------------------


def test_format_system_log_sorts_and_formats():
    entries = [
        {
            "level": "ERROR",
            "timestamp": 1700000100.0,
            "source": ["custom_components/comfort/coordinator.py", 42],
            "message": ["Zone %s value %d", "2", 5],
            "exception": None,
        },
        {
            "level": "WARNING",
            "timestamp": 1699999000.0,
            "source": ["homeassistant/core.py", 7],
            "message": ["plain text"],
            "exception": "Traceback (most recent call last):",
        },
    ]

    text = HAClient._format_system_log(entries)
    lines = text.splitlines()

    # Oldest first.
    assert lines[0].startswith("2023-11-14T")
    assert "WARNING" in lines[0]
    assert "plain text" in lines[0]
    assert "Traceback" in lines[1]

    error_line = lines[2]
    assert "ERROR" in error_line
    assert "[custom_components/comfort/coordinator.py/42]" in error_line
    assert "Zone 2 value 5" in error_line


def test_format_system_log_survives_bad_message():
    entries = [
        {
            "level": "WARNING",
            "timestamp": 1700000000.0,
            "source": None,
            "message": ["%d %d", 1],
        },
        {"level": "WARNING", "timestamp": 1700000010.0, "message": None},
        {"level": "WARNING", "timestamp": 1700000020.0, "message": ["100% done"]},
    ]

    text = HAClient._format_system_log(entries)

    assert "%d %d 1" in text
    assert "100% done" in text


def test_format_system_log_empty():
    assert HAClient._format_system_log([]) == ""


# ---- error_log fallback ----------------------------------------------


def test_error_log_uses_rest_when_available():
    client = make_client()
    client._get = lambda *args, **kwargs: "rest log"

    assert client.error_log() == "rest log"


def test_error_log_falls_back_on_404():
    client = make_client()

    def raise_404(*args, **kwargs):
        raise HAError("Home Assistant has no record for that item.", 404)

    client._get = raise_404
    client._system_log_entries = lambda: "system log"

    assert client.error_log() == "system log"


def test_error_log_reraises_other_errors():
    client = make_client()

    def raise_403(*args, **kwargs):
        raise HAError("rejected", 403)

    client._get = raise_403

    with pytest.raises(HAError) as info:
        client.error_log()
    assert info.value.status == 403


# ---- websocket log reading -------------------------------------------


class FakeWebsocket:
    def __init__(self, incoming):
        self.incoming = list(incoming)
        self.sent = []
        self.closed = False

    def recv(self):
        return json.dumps(self.incoming.pop(0))

    def send(self, payload):
        self.sent.append(json.loads(payload))

    def close(self):
        self.closed = True


def test_system_log_entries_reads_over_websocket(monkeypatch):
    entries = [
        {
            "level": "ERROR",
            "timestamp": 1700000000.0,
            "source": ["a.py", 1],
            "message": ["boom"],
        }
    ]
    fake = FakeWebsocket(
        [
            {"type": "auth_required", "ha_version": "2026.6.4"},
            {"type": "auth_ok", "ha_version": "2026.6.4"},
            {
                "id": 1,
                "type": "result",
                "success": True,
                "result": entries,
            },
        ]
    )
    monkeypatch.setattr(
        ha_client.websocket, "create_connection", lambda *a, **k: fake
    )

    text = make_client()._system_log_entries()

    assert fake.sent[0] == {"type": "auth", "access_token": "ha-token"}
    assert fake.sent[1] == {"id": 1, "type": "system_log/list"}
    assert "ERROR" in text and "boom" in text
    assert fake.closed is True


def test_system_log_entries_rejects_bad_auth(monkeypatch):
    fake = FakeWebsocket(
        [
            {"type": "auth_required"},
            {"type": "auth_invalid", "message": "bad token"},
        ]
    )
    monkeypatch.setattr(
        ha_client.websocket, "create_connection", lambda *a, **k: fake
    )

    with pytest.raises(HAError, match="rejected"):
        make_client()._system_log_entries()
    assert fake.closed is True


def test_system_log_entries_reports_api_error(monkeypatch):
    fake = FakeWebsocket(
        [
            {"type": "auth_required"},
            {"type": "auth_ok"},
            {"id": 1, "type": "result", "success": False, "error": {}},
        ]
    )
    monkeypatch.setattr(
        ha_client.websocket, "create_connection", lambda *a, **k: fake
    )

    with pytest.raises(HAError):
        make_client()._system_log_entries()


def test_system_log_entries_wraps_connection_failure(monkeypatch):
    def refuse(*args, **kwargs):
        raise OSError("connection refused")

    monkeypatch.setattr(ha_client.websocket, "create_connection", refuse)

    with pytest.raises(HAError, match="Cannot reach Home Assistant"):
        make_client()._system_log_entries()


# ---- generic websocket command helper --------------------------------


AUTH = [{"type": "auth_required"}, {"type": "auth_ok"}]


def test_ws_command_returns_result_and_sends_ids(monkeypatch):
    fake = FakeWebsocket(
        AUTH + [{"id": 1, "type": "result", "success": True, "result": {"ok": 1}}]
    )
    monkeypatch.setattr(
        ha_client.websocket, "create_connection", lambda *a, **k: fake
    )
    client = make_client()

    assert client._ws_command("lovelace/dashboards/list") == {"ok": 1}
    assert fake.sent[0] == {"type": "auth", "access_token": "ha-token"}
    assert fake.sent[1] == {"id": 1, "type": "lovelace/dashboards/list"}
    assert fake.closed is True


def test_ws_command_ignores_events_and_foreign_ids(monkeypatch):
    fake = FakeWebsocket(
        AUTH
        + [
            {"type": "event", "event": {"type": "state_changed"}},
            {"id": 99, "type": "result", "success": True, "result": "foreign"},
            {"id": 1, "type": "result", "success": True, "result": "mine"},
        ]
    )
    monkeypatch.setattr(
        ha_client.websocket, "create_connection", lambda *a, **k: fake
    )

    assert make_client()._ws_command("lovelace/config") == "mine"


def test_ws_command_raises_typed_error(monkeypatch):
    fake = FakeWebsocket(
        AUTH
        + [
            {
                "id": 1,
                "type": "result",
                "success": False,
                "error": {
                    "code": "config_not_found",
                    "message": "No config found.",
                    "translation_key": "config_not_found",
                },
            }
        ]
    )
    monkeypatch.setattr(
        ha_client.websocket, "create_connection", lambda *a, **k: fake
    )

    with pytest.raises(HAWSCommandError) as info:
        make_client()._ws_command("lovelace/config")
    assert info.value.code == "config_not_found"
    assert info.value.translation_key == "config_not_found"
    assert fake.closed is True


def test_ws_command_rejects_bad_auth(monkeypatch):
    fake = FakeWebsocket(
        [{"type": "auth_required"}, {"type": "auth_invalid", "message": "no"}]
    )
    monkeypatch.setattr(
        ha_client.websocket, "create_connection", lambda *a, **k: fake
    )

    with pytest.raises(HAError, match="rejected"):
        make_client()._ws_command("lovelace/config")
    assert fake.closed is True


def test_ws_command_connection_failure_is_friendly(monkeypatch):
    def refuse(*args, **kwargs):
        raise OSError("connection refused")

    monkeypatch.setattr(ha_client.websocket, "create_connection", refuse)
    with pytest.raises(HAError, match="Cannot reach Home Assistant"):
        make_client()._ws_command("lovelace/config")


class BadJSONWebsocket(FakeWebsocket):
    def __init__(self):
        super().__init__([])
        self._calls = 0

    def recv(self):
        self._calls += 1
        if self._calls == 1:
            return json.dumps({"type": "auth_required"})
        if self._calls == 2:
            return json.dumps({"type": "auth_ok"})
        return "not-json"


def test_ws_command_rejects_bad_json(monkeypatch):
    fake = BadJSONWebsocket()
    monkeypatch.setattr(
        ha_client.websocket, "create_connection", lambda *a, **k: fake
    )
    with pytest.raises(HAError, match="unexpected websocket"):
        make_client()._ws_command("lovelace/config")


def test_ws_command_ids_increment(monkeypatch):
    fakes = [
        FakeWebsocket(
            AUTH + [{"id": 1, "type": "result", "success": True, "result": 1}]
        ),
        FakeWebsocket(
            AUTH + [{"id": 2, "type": "result", "success": True, "result": 2}]
        ),
    ]
    iterator = iter(fakes)
    monkeypatch.setattr(
        ha_client.websocket, "create_connection", lambda *a, **k: next(iterator)
    )
    client = make_client()

    assert client._ws_command("a") == 1
    assert client._ws_command("b") == 2
    assert fakes[0].sent[1]["id"] == 1
    assert fakes[1].sent[1]["id"] == 2


# ---- typed dashboard methods ----------------------------------------


def test_list_dashboards_sanitises_entries():
    client = make_client()
    client._ws_command = lambda *a, **k: [
        {
            "url_path": "my-home",
            "title": "My Home",
            "mode": "storage",
            "id": "my-home",
            "secret": "drop",
        },
        {"title": "no path"},
        "junk",
    ]

    assert client.list_dashboards() == [
        {
            "url_path": "my-home",
            "title": "My Home",
            "mode": "storage",
            "id": "my-home",
        }
    ]


def test_list_dashboards_tolerates_wrapped_result():
    client = make_client()
    client._ws_command = lambda *a, **k: {
        "dashboards": [{"url_path": "my-home", "title": "My Home"}]
    }
    assert client.list_dashboards()[0]["url_path"] == "my-home"


def test_get_dashboard_config_sends_url_path_and_force():
    client = make_client()
    seen = []

    def fake(command, payload=None, timeout=None):
        seen.append((command, payload))
        return {"views": []}

    client._ws_command = fake
    assert client.get_dashboard_config("my-home", force=True) == {"views": []}
    assert seen == [("lovelace/config", {"url_path": "my-home", "force": True})]


def test_get_dashboard_config_parses_string_result():
    client = make_client()
    client._ws_command = lambda *a, **k: '{"views": []}'
    assert client.get_dashboard_config("my-home") == {"views": []}


def test_save_dashboard_config_sends_full_config():
    client = make_client()
    seen = []

    def fake(command, payload=None, timeout=None):
        seen.append((command, payload, timeout))
        return None

    client._ws_command = fake
    client.save_dashboard_config("my-home", {"views": []})
    assert seen[0][0] == "lovelace/config/save"
    assert seen[0][1] == {"url_path": "my-home", "config": {"views": []}}
    assert seen[0][2] == 15.0


def test_create_dashboard_sends_safe_metadata():
    client = make_client()
    seen = []

    def fake(command, payload=None, timeout=None):
        seen.append((command, payload))
        return {"url_path": "my-home", "title": "My Home", "mode": "storage"}

    client._ws_command = fake
    entry = client.create_dashboard("my-home", "My Home", "mdi:home")
    assert seen[0][0] == "lovelace/dashboards/create"
    assert seen[0][1]["url_path"] == "my-home"
    assert seen[0][1]["icon"] == "mdi:home"
    assert entry["url_path"] == "my-home"


def test_is_admin_user_accepts_owner_and_admin_group():
    users = [
        {"id": "owner", "is_owner": True, "is_active": True, "group_ids": []},
        {
            "id": "admin",
            "is_active": True,
            "group_ids": ["system-users", "system-admin"],
        },
    ]
    client = make_client()
    client._ws_command = lambda *a, **k: users
    assert client.is_admin_user("owner") is True
    assert client.is_admin_user("admin") is True


def test_is_admin_user_rejects_non_admin_inactive_system_and_missing():
    users = [
        {"id": "user", "is_active": True, "group_ids": ["system-users"]},
        {"id": "inactive", "is_active": False, "group_ids": ["system-admin"]},
        {
            "id": "system",
            "is_active": True,
            "system_generated": True,
            "group_ids": ["system-admin"],
        },
    ]
    client = make_client()
    client._ws_command = lambda *a, **k: users
    for user_id in ("user", "inactive", "system", "missing", ""):
        assert client.is_admin_user(user_id) is False


def test_is_admin_user_handles_unexpected_result():
    client = make_client()
    client._ws_command = lambda *a, **k: {"not": "a list"}
    with pytest.raises(HAError, match="unexpected user list"):
        client.is_admin_user("user")
