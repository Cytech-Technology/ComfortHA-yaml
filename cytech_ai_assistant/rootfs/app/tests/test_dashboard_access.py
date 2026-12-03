import json

import pytest

import dashboard_access
from dashboard_access import (
    AdminCheck,
    DashboardSettings,
    IngressIdentity,
    resolve_admin,
    verify_admin,
)
from ha_client import HAError


# ---- settings store ---------------------------------------------------


def test_settings_default_off(tmp_path):
    settings = DashboardSettings(tmp_path)
    assert settings.allow_dashboard_changes is False
    assert not (tmp_path / "settings.json").exists()


def test_settings_round_trip(tmp_path):
    settings = DashboardSettings(tmp_path)
    settings.set_allow_dashboard_changes(True)
    saved = json.loads((tmp_path / "settings.json").read_text(encoding="utf-8"))
    assert saved["allow_dashboard_changes"] is True

    reloaded = DashboardSettings(tmp_path)
    assert reloaded.allow_dashboard_changes is True
    reloaded.set_allow_dashboard_changes(False)
    assert DashboardSettings(tmp_path).allow_dashboard_changes is False


def test_settings_malformed_file_fails_closed(tmp_path):
    (tmp_path / "settings.json").write_text("{not json", encoding="utf-8")
    assert DashboardSettings(tmp_path).allow_dashboard_changes is False


def test_settings_write_failure_keeps_previous_state(tmp_path, monkeypatch):
    settings = DashboardSettings(tmp_path)
    settings.set_allow_dashboard_changes(True)

    def refuse(src, dst):
        raise OSError("disk full")

    monkeypatch.setattr(dashboard_access.os, "replace", refuse)
    with pytest.raises(OSError):
        settings.set_allow_dashboard_changes(False)
    assert settings.allow_dashboard_changes is True


# ---- ingress identity -------------------------------------------------


def test_identity_missing_headers():
    identity = IngressIdentity.from_headers({})
    assert identity.user_id == ""
    assert identity.group_ids == ()
    assert identity.is_admin_hint is False


def test_identity_reads_user_and_groups():
    identity = IngressIdentity.from_headers(
        {
            "X-Remote-User-Id": "abc123",
            "X-Remote-User-Groups": "system-users, system-admin",
        }
    )
    assert identity.user_id == "abc123"
    assert identity.group_ids == ("system-users", "system-admin")
    assert identity.is_admin_hint is True


def test_identity_rejects_invalid_user_id():
    identity = IngressIdentity.from_headers(
        {"X-Remote-User-Id": "bad id!", "X-Remote-User-Groups": "system-admin"}
    )
    assert identity.user_id == ""
    assert identity.is_admin_hint is False


# ---- admin checks -----------------------------------------------------


class FakeHA:
    def __init__(self, result=True, error=None):
        self.result = result
        self.error = error
        self.calls = []

    def is_admin_user(self, user_id):
        self.calls.append(user_id)
        if self.error is not None:
            raise self.error
        return self.result


def test_resolve_admin_uses_group_hint():
    identity = IngressIdentity("user1", ("system-admin",))
    ha = FakeHA(error=AssertionError("should not call"))
    assert resolve_admin(ha, identity) is True
    assert ha.calls == []


def test_resolve_admin_rejects_non_admin_hint():
    identity = IngressIdentity("user1", ("system-users",))
    ha = FakeHA(error=AssertionError("should not call"))
    assert resolve_admin(ha, identity) is False


def test_resolve_admin_falls_back_to_websocket():
    identity = IngressIdentity("user1", ())
    assert resolve_admin(FakeHA(True), identity) is True
    assert resolve_admin(FakeHA(False), identity) is False


def test_resolve_admin_fails_closed():
    identity = IngressIdentity("user1", ())
    assert resolve_admin(FakeHA(error=HAError("down")), identity) is False
    assert resolve_admin(None, identity) is False
    assert resolve_admin(FakeHA(True), IngressIdentity()) is False


def test_verify_admin_missing_identity():
    assert verify_admin(FakeHA(True), IngressIdentity()) is AdminCheck.MISSING_IDENTITY


def test_verify_admin_non_admin_group_without_websocket():
    identity = IngressIdentity("user1", ("system-users",))
    ha = FakeHA(error=AssertionError("should not call"))
    assert verify_admin(ha, identity) is AdminCheck.NOT_ADMIN
    assert ha.calls == []


def test_verify_admin_ok_with_websocket():
    identity = IngressIdentity("user1", ("system-admin",))
    assert verify_admin(FakeHA(True), identity) is AdminCheck.OK


def test_verify_admin_websocket_false():
    identity = IngressIdentity("user1", ())
    assert verify_admin(FakeHA(False), identity) is AdminCheck.NOT_ADMIN


def test_verify_admin_unavailable():
    identity = IngressIdentity("user1", ())
    assert (
        verify_admin(FakeHA(error=HAError("down")), identity)
        is AdminCheck.UNAVAILABLE
    )
    assert verify_admin(None, identity) is AdminCheck.UNAVAILABLE
