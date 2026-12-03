import json
import time

import pytest

import server
from config import Settings


def make_settings(tmp_path, **overrides):
    values = dict(
        proxy_url="http://proxy.test",
        installation_token="cyc_testtoken1234567890",
        model="claude-sonnet-5-5",
        ha_base_url="http://ha.test/api",
        ha_token="ha-token",
        port=8099,
        data_dir=tmp_path,
        log_level="INFO",
    )
    values.update(overrides)
    return Settings(**values)


class FakeResp:
    status_code = 200

    def __init__(self, payload):
        self._payload = payload

    def json(self):
        return self._payload


@pytest.fixture
def settings(tmp_path):
    return make_settings(tmp_path)


@pytest.fixture
def app(settings):
    return server.create_app(settings, ha=object())


@pytest.fixture
def client(app):
    return app.test_client()


def test_index_injects_ingress_prefix(client):
    response = client.get("/", headers={"X-Ingress-Path": "/api/hassio_ingress/abc"})
    html = response.get_data(as_text=True)

    assert response.status_code == 200
    assert "/api/hassio_ingress/abc/static/app.js" in html
    assert "/api/hassio_ingress/abc/static/styles.css" in html
    assert "Sonnet 5.5" in html

    cookie = response.headers.get("Set-Cookie", "")
    assert "cytech_sid=" in cookie
    assert "path=/api/hassio_ingress/abc" in cookie.lower()
    assert "httponly" in cookie.lower()
    assert "samesite=lax" in cookie.lower()


def test_index_without_prefix(client):
    response = client.get("/")
    html = response.get_data(as_text=True)

    assert 'src="/static/app.js"' in html
    assert "path=/" in response.headers.get("Set-Cookie", "").lower()


def test_index_shows_app_version(client, monkeypatch):
    monkeypatch.setattr(server, "addon_version", lambda: "0.1.2")

    html = client.get("/").get_data(as_text=True)

    assert "v0.1.2" in html


def test_addon_version_from_supervisor(monkeypatch):
    class FakeInfo:
        def json(self):
            return {"data": {"version": "9.9.9"}}

    monkeypatch.setenv("SUPERVISOR_TOKEN", "token")
    monkeypatch.setattr(server.requests, "get", lambda *a, **k: FakeInfo())
    server.addon_version.cache_clear()
    try:
        assert server.addon_version() == "9.9.9"
    finally:
        server.addon_version.cache_clear()


def test_addon_version_blank_without_token(monkeypatch):
    monkeypatch.delenv("SUPERVISOR_TOKEN", raising=False)
    server.addon_version.cache_clear()
    try:
        assert server.addon_version() == ""
    finally:
        server.addon_version.cache_clear()


def test_addon_version_blank_when_supervisor_fails(monkeypatch):
    def fail(*_args, **_kwargs):
        raise server.requests.ConnectionError("down")

    monkeypatch.setenv("SUPERVISOR_TOKEN", "token")
    monkeypatch.setattr(server.requests, "get", fail)
    server.addon_version.cache_clear()
    try:
        assert server.addon_version() == ""
    finally:
        server.addon_version.cache_clear()


def test_security_headers(client):
    response = client.get("/")

    assert response.headers["X-Content-Type-Options"] == "nosniff"
    assert response.headers["Referrer-Policy"] == "no-referrer"
    csp = response.headers["Content-Security-Policy"]
    assert "default-src 'self'" in csp
    assert "frame-ancestors 'self'" in csp


def test_chat_streams_events(client, app):
    def fake_run(session, text, emit, **kwargs):
        emit({"type": "status", "message": "Thinking…"})
        emit(
            {
                "type": "tool",
                "status": "start",
                "name": "get_entity",
                "summary": "sensor.comfort_system_status",
            }
        )
        emit({"type": "tool", "status": "end", "name": "get_entity"})
        emit({"type": "text", "text": "Your system shows **Trouble**."})

    app.extensions["cytech_agent"].run = fake_run

    response = client.post("/api/chat", json={"message": "Is my alarm ok?"})
    body = response.get_data(as_text=True)

    assert response.status_code == 200
    assert response.mimetype == "text/event-stream"
    assert "event: text" in body
    assert "Your system shows **Trouble**." in body
    assert "event: tool" in body
    assert response.headers["Cache-Control"] == "no-cache"
    assert response.headers["X-Accel-Buffering"] == "no"


def test_chat_rejects_cross_origin(client):
    response = client.post(
        "/api/chat",
        json={"message": "hi"},
        headers={"Origin": "https://evil.example"},
    )
    assert response.status_code == 403


def test_chat_rejects_cross_site_fetch(client):
    response = client.post(
        "/api/chat",
        json={"message": "hi"},
        headers={"Sec-Fetch-Site": "cross-site"},
    )
    assert response.status_code == 403


def test_chat_accepts_matching_origin(client, app):
    app.extensions["cytech_agent"].run = lambda session, text, emit: None
    response = client.post(
        "/api/chat",
        json={"message": "hi"},
        headers={"Origin": "http://localhost"},
    )
    assert response.status_code == 200


def test_chat_accepts_panel_header_behind_proxy(client, app):
    app.extensions["cytech_agent"].run = lambda session, text, emit: None
    response = client.post(
        "/api/chat",
        json={"message": "hi"},
        headers={
            "Origin": "https://homeassistant.local",
            "X-Cytech-Client": "1",
        },
    )
    assert response.status_code == 200


def test_chat_rejects_empty_message(client):
    response = client.post("/api/chat", json={"message": "   "})
    assert response.status_code == 400
    assert "question" in response.get_json()["error"].lower()


def test_chat_rejects_long_message(client):
    response = client.post("/api/chat", json={"message": "x" * 4001})
    assert response.status_code == 400


def test_chat_requires_installation_token(tmp_path):
    app = server.create_app(make_settings(tmp_path, installation_token=""), ha=object())
    response = app.test_client().post("/api/chat", json={"message": "hi"})

    assert response.status_code == 400
    assert "not set up" in response.get_json()["error"]


def test_chat_requires_home_assistant(tmp_path):
    app = server.create_app(make_settings(tmp_path, ha_token=""), ha=object())
    response = app.test_client().post("/api/chat", json={"message": "hi"})

    assert response.status_code == 400
    assert "Home Assistant" in response.get_json()["error"]


def test_reset_rotates_session(client, app):
    client.get("/")
    store = app.extensions["cytech_sessions"]
    before = len(store._items)

    response = client.post("/api/reset")

    assert response.status_code == 200
    assert response.get_json() == {"ok": True}
    assert "cytech_sid=" in response.headers.get("Set-Cookie", "")
    assert len(store._items) <= before + 1


def test_usage_relays_installation_token(client, monkeypatch):
    calls = {}

    def fake_get(url, headers=None, timeout=None):
        calls["url"] = url
        calls["headers"] = headers
        calls["timeout"] = timeout
        return FakeResp({"limits": {"requests": 300}, "used": {"requests": 1}})

    monkeypatch.setattr(server.requests, "get", fake_get)

    response = client.get("/api/usage")

    assert response.status_code == 200
    assert response.get_json()["used"]["requests"] == 1
    assert calls["url"] == "http://proxy.test/api/usage"
    assert calls["headers"]["x-api-key"] == "cyc_testtoken1234567890"


def test_usage_unreachable(client, monkeypatch):
    def fake_get(url, headers=None, timeout=None):
        raise server.requests.RequestException("boom")

    monkeypatch.setattr(server.requests, "get", fake_get)

    response = client.get("/api/usage")

    assert response.status_code == 502
    assert "cannot be reached" in response.get_json()["error"]


def test_usage_not_configured(tmp_path):
    app = server.create_app(make_settings(tmp_path, installation_token=""), ha=object())
    response = app.test_client().get("/api/usage")
    assert response.status_code == 400


class FakeBlock:
    def model_dump(self):
        return {"type": "text", "text": "hi"}


def test_session_store_round_trips_to_disk(tmp_path):
    path = str(tmp_path / "sessions.json")
    store = server.SessionStore(path=path)
    sid, session = store.create()
    session.messages.append({"role": "user", "content": "hello"})
    session.messages.append({"role": "assistant", "content": [FakeBlock()]})
    session.turns = 1
    store.save()

    restored = server.SessionStore(path=path)
    saved = restored.get(sid)

    assert saved is not None
    assert saved.messages[0] == {"role": "user", "content": "hello"}
    assert saved.messages[1]["content"] == [{"type": "text", "text": "hi"}]
    assert saved.turns == 1


def test_session_store_remove_is_persisted(tmp_path):
    path = str(tmp_path / "sessions.json")
    store = server.SessionStore(path=path)
    sid, _session = store.create()
    store.save()
    store.remove(sid)
    store.save()

    assert server.SessionStore(path=path).get(sid) is None


def test_session_store_prunes_expired_conversations(tmp_path):
    path = tmp_path / "sessions.json"
    stale = time.time() - server.COOKIE_MAX_AGE - 60
    path.write_text(
        json.dumps(
            {"gone": {"messages": [], "turns": 0, "last_used": stale}}
        ),
        encoding="utf-8",
    )

    store = server.SessionStore(path=str(path))

    assert store.get("gone") is None


def test_session_store_drops_stale_thinking_blocks(tmp_path):
    path = tmp_path / "sessions.json"
    now = time.time()
    path.write_text(
        json.dumps(
            {
                "sid": {
                    "messages": [
                        {"role": "user", "content": "hello"},
                        {
                            "role": "assistant",
                            "content": [
                                {
                                    "type": "thinking",
                                    "thinking": "",
                                    "signature": "old-signature",
                                },
                                {"type": "redacted_thinking", "data": "secret"},
                                {"type": "text", "text": "hi"},
                            ],
                        },
                    ],
                    "turns": 1,
                    "last_used": now,
                }
            }
        ),
        encoding="utf-8",
    )

    restored = server.SessionStore(path=str(path)).get("sid")

    assert restored is not None
    assert restored.messages[0] == {"role": "user", "content": "hello"}
    assert restored.messages[1]["content"] == [{"type": "text", "text": "hi"}]


def test_session_store_repairs_legacy_tool_use_fields(tmp_path):
    path = tmp_path / "sessions.json"
    now = time.time()
    path.write_text(
        json.dumps(
            {
                "sid": {
                    "messages": [
                        {"role": "user", "content": "hello"},
                        {
                            "role": "assistant",
                            "content": [
                                {
                                    "type": "tool_use",
                                    "id": "old",
                                    "name": "get_entity",
                                    "input": {"entity_id": "sensor.x"},
                                    "caller": None,
                                    "toolset_name": None,
                                },
                                {
                                    "type": "tool_use",
                                    "id": "new",
                                    "name": "get_entity",
                                    "input": {"entity_id": "sensor.y"},
                                    "caller": {"type": "direct"},
                                },
                            ],
                        },
                    ],
                    "turns": 1,
                    "last_used": now,
                }
            }
        ),
        encoding="utf-8",
    )

    restored = server.SessionStore(path=str(path)).get("sid")
    old, new = restored.messages[1]["content"]

    assert "caller" not in old
    assert "toolset_name" not in old
    assert new["caller"] == {"type": "direct"}


def test_session_store_merges_messages_left_adjacent(tmp_path):
    path = tmp_path / "sessions.json"
    now = time.time()
    path.write_text(
        json.dumps(
            {
                "sid": {
                    "messages": [
                        {"role": "user", "content": "hello"},
                        {
                            "role": "assistant",
                            "content": [
                                {
                                    "type": "thinking",
                                    "thinking": "",
                                    "signature": "old-signature",
                                }
                            ],
                        },
                        {
                            "role": "user",
                            "content": [
                                {
                                    "type": "tool_result",
                                    "tool_use_id": "t1",
                                    "content": "ok",
                                }
                            ],
                        },
                    ],
                    "turns": 1,
                    "last_used": now,
                }
            }
        ),
        encoding="utf-8",
    )

    restored = server.SessionStore(path=str(path)).get("sid")

    assert len(restored.messages) == 1
    assert restored.messages[0]["role"] == "user"
    content = restored.messages[0]["content"]
    assert [block["type"] for block in content] == ["tool_result", "text"]
    assert content[1]["text"] == "hello"


def test_session_store_rewrites_repaired_history(tmp_path):
    path = tmp_path / "sessions.json"
    now = time.time()
    path.write_text(
        json.dumps(
            {
                "sid": {
                    "messages": [
                        {"role": "user", "content": "hello"},
                        {
                            "role": "assistant",
                            "content": [
                                {
                                    "type": "thinking",
                                    "thinking": "",
                                    "signature": "old-signature",
                                },
                                {"type": "text", "text": "hi"},
                            ],
                        },
                    ],
                    "turns": 1,
                    "last_used": now,
                }
            }
        ),
        encoding="utf-8",
    )

    store = server.SessionStore(path=str(path))
    store.save()
    saved = json.loads(path.read_text(encoding="utf-8"))

    assert saved["sid"]["messages"][1]["content"] == [
        {"type": "text", "text": "hi"}
    ]


def test_chat_saves_conversation(tmp_path):
    settings = make_settings(tmp_path)
    app = server.create_app(settings, ha=object())

    def fake_run(session, text, emit, **kwargs):
        session.messages.append({"role": "user", "content": text})
        emit({"type": "text", "text": "ok"})

    app.extensions["cytech_agent"].run = fake_run

    response = app.test_client().post("/api/chat", json={"message": "hello"})
    response.get_data()

    saved = json.loads((tmp_path / "sessions.json").read_text(encoding="utf-8"))
    contents = [
        message["content"]
        for session in saved.values()
        for message in session["messages"]
    ]
    assert "hello" in contents


def test_healthz(client):
    response = client.get("/healthz")
    payload = response.get_json()

    assert response.status_code == 200
    assert payload["status"] == "ok"
    assert payload["configured"] is True
    assert payload["home_assistant"] is True


# ---- dashboard-change setting ----------------------------------------


from ha_client import HAError  # noqa: E402


class FakeAdminHA:
    def __init__(self, result=True, error=None):
        self.result = result
        self.error = error
        self.calls = []

    def is_admin_user(self, user_id):
        self.calls.append(user_id)
        if self.error is not None:
            raise self.error
        return self.result


ADMIN_HEADERS = {
    "X-Remote-User-Id": "user-1",
    "X-Remote-User-Groups": "system-admin",
    "X-Cytech-Client": "1",
}
NONADMIN_HEADERS = {
    "X-Remote-User-Id": "user-1",
    "X-Remote-User-Groups": "system-users",
    "X-Cytech-Client": "1",
}


def test_settings_get_defaults_off(client):
    response = client.get("/api/settings")
    payload = response.get_json()
    assert response.status_code == 200
    assert payload == {"allow_dashboard_changes": False, "can_manage": False}
    assert response.headers["Cache-Control"] == "no-store"


def test_settings_post_rejects_cross_origin(client):
    response = client.post(
        "/api/settings",
        json={"allow_dashboard_changes": True},
        headers={"Origin": "https://evil.example"},
    )
    assert response.status_code == 403


def test_settings_post_requires_ingress_identity(client):
    response = client.post(
        "/api/settings",
        json={"allow_dashboard_changes": True},
        headers={"X-Cytech-Client": "1"},
    )
    assert response.status_code == 403
    assert "administrator" in response.get_json()["error"]


def test_settings_post_rejects_non_admin_group_without_websocket(settings):
    ha = FakeAdminHA(error=AssertionError("should not call"))
    app = server.create_app(settings, ha=ha)
    response = app.test_client().post(
        "/api/settings",
        json={"allow_dashboard_changes": True},
        headers=NONADMIN_HEADERS,
    )
    assert response.status_code == 403
    assert ha.calls == []


def test_settings_post_verifies_admin_and_persists(settings):
    ha = FakeAdminHA(True)
    app = server.create_app(settings, ha=ha)
    client = app.test_client()

    response = client.post(
        "/api/settings",
        json={"allow_dashboard_changes": True},
        headers=ADMIN_HEADERS,
    )
    assert response.status_code == 200
    assert response.get_json()["allow_dashboard_changes"] is True
    assert ha.calls == ["user-1"]

    saved = json.loads(
        (settings.data_dir / "settings.json").read_text(encoding="utf-8")
    )
    assert saved["allow_dashboard_changes"] is True
    assert client.get("/api/settings").get_json()[
        "allow_dashboard_changes"
    ] is True


def test_settings_post_verification_unavailable_returns_503(settings):
    ha = FakeAdminHA(error=HAError("down"))
    app = server.create_app(settings, ha=ha)
    response = app.test_client().post(
        "/api/settings",
        json={"allow_dashboard_changes": True},
        headers=ADMIN_HEADERS,
    )
    assert response.status_code == 503


def test_settings_post_rejects_extra_fields(client):
    response = client.post(
        "/api/settings",
        json={"allow_dashboard_changes": True, "other": 1},
        headers=ADMIN_HEADERS,
    )
    assert response.status_code == 400


def test_settings_disable_requires_admin(settings):
    app = server.create_app(settings, ha=FakeAdminHA(True))
    client = app.test_client()
    client.post(
        "/api/settings",
        json={"allow_dashboard_changes": True},
        headers=ADMIN_HEADERS,
    )

    response = client.post(
        "/api/settings",
        json={"allow_dashboard_changes": False},
        headers=NONADMIN_HEADERS,
    )
    assert response.status_code == 403
    assert client.get("/api/settings").get_json()[
        "allow_dashboard_changes"
    ] is True


def test_settings_survive_app_recreate(settings):
    app = server.create_app(settings, ha=FakeAdminHA(True))
    app.test_client().post(
        "/api/settings",
        json={"allow_dashboard_changes": True},
        headers=ADMIN_HEADERS,
    )

    second = server.create_app(settings, ha=FakeAdminHA(True))
    assert second.test_client().get("/api/settings").get_json()[
        "allow_dashboard_changes"
    ] is True


def test_index_injects_dashboard_state(settings):
    app = server.create_app(settings, ha=FakeAdminHA(True))
    html = app.test_client().get("/", headers=ADMIN_HEADERS).get_data(
        as_text=True
    )
    assert 'data-can-manage="1"' in html
    assert "AI can make mistakes" in html
    assert "Cytech is not responsible" in html
    assert 'id="allow-dashboard-changes"' in html


def test_index_non_admin_is_read_only(client):
    html = client.get("/").get_data(as_text=True)
    assert 'data-can-manage="0"' in html


def test_chat_passes_actor_and_cancelled(settings):
    app = server.create_app(settings, ha=FakeAdminHA(True))
    captured = {}

    def fake_run(session, text, emit, **kwargs):
        captured.update(kwargs)
        emit({"type": "text", "text": "ok"})

    app.extensions["cytech_agent"].run = fake_run
    response = app.test_client().post(
        "/api/chat", json={"message": "hello"}, headers=ADMIN_HEADERS
    )
    response.get_data()

    assert captured["actor_is_admin"] is True
    assert captured["actor_user_id"] == "user-1"
    assert callable(captured["is_cancelled"])


def test_chat_non_admin_still_streams(client):
    captured = {}

    def fake_run(session, text, emit, **kwargs):
        captured.update(kwargs)
        emit({"type": "text", "text": "ok"})

    client.application.extensions["cytech_agent"].run = fake_run
    response = client.post("/api/chat", json={"message": "hello"})
    body = response.get_data(as_text=True)

    assert "event: text" in body
    assert captured["actor_is_admin"] is False
