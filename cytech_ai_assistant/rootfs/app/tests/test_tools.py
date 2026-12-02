import json

import pytest
import requests
from anthropic.lib.tools import ToolError

import tools
from ha_client import HAError

STATES = [
    {
        "entity_id": "sensor.comfort_system_status",
        "state": "Trouble",
        "attributes": {"friendly_name": "Comfort System Status"},
    },
    {
        "entity_id": "binary_sensor.cytech_comfort_mqtt_input003",
        "state": "on",
        "attributes": {"friendly_name": "Zone 3"},
    },
    {
        "entity_id": "alarm_control_panel.comfort_alarm",
        "state": "disarmed",
        "attributes": {"friendly_name": "Comfort Alarm"},
    },
]


class FakeHA:
    def __init__(self, states=None, config=None, history=None, log=""):
        self._states = STATES if states is None else states
        self._config = config or {}
        self._history = history or []
        self._log = log
        self.history_calls = []

    def states(self):
        return self._states

    def config(self):
        return self._config

    def state(self, entity_id):
        for item in self._states:
            if item.get("entity_id") == entity_id:
                return item
        raise HAError("Home Assistant has no record for that item.", 404)

    def history(self, entity_id, hours):
        self.history_calls.append((entity_id, hours))
        return self._history

    def error_log(self):
        return self._log


def test_list_entities_filters_domain():
    tools.begin_turn(FakeHA(), None)
    out = tools.list_entities(domain="binary_sensor")

    assert "1 matching entities" in out
    assert "binary_sensor.cytech_comfort_mqtt_input003" in out
    assert "sensor.comfort_system_status" not in out


def test_list_entities_filters_name():
    tools.begin_turn(FakeHA(), None)
    out = tools.list_entities(name_contains="ALARM")

    assert "1 matching entities" in out
    assert "alarm_control_panel.comfort_alarm" in out
    assert "sensor.comfort_system_status" not in out


def test_list_entities_rejects_bad_domain():
    tools.begin_turn(FakeHA(), None)
    with pytest.raises(ToolError, match="domain filter"):
        tools.list_entities(domain="sensor;drop")


def test_get_entity_reads_state():
    tools.begin_turn(FakeHA(), None)
    out = tools.get_entity("sensor.comfort_system_status")

    assert '"state": "Trouble"' in out
    assert "Comfort System Status" in out


def test_get_entity_rejects_bad_id():
    tools.begin_turn(FakeHA(), None)
    with pytest.raises(ToolError, match="not a valid"):
        tools.get_entity("sensor.comfort system")


def test_get_entity_missing_entity():
    tools.begin_turn(FakeHA(), None)
    with pytest.raises(ToolError, match="no record"):
        tools.get_entity("sensor.does_not_exist")


def test_get_entity_redacts_attributes():
    states = [
        {
            "entity_id": "sensor.secretive",
            "state": "1",
            "attributes": {"friendly_name": "Secretive", "password": "hunter2"},
        }
    ]
    tools.begin_turn(FakeHA(states=states), None)
    out = tools.get_entity("sensor.secretive")

    assert "hunter2" not in out
    assert "[redacted]" in out


def test_get_history_flattens_and_clamps():
    points = [[{"last_changed": f"t{i}", "state": f"s{i}"} for i in range(150)]]
    ha = FakeHA(history=points)
    tools.begin_turn(ha, None)

    out = tools.get_history("sensor.comfort_system_status", hours=0)

    assert ha.history_calls == [("sensor.comfort_system_status", 1)]
    assert "100 recent state change(s)" in out
    assert "t149  s149" in out
    assert "t49  s49" not in out


def test_get_history_empty():
    tools.begin_turn(FakeHA(history=[]), None)
    out = tools.get_history("sensor.comfort_system_status", hours=24)

    assert "No state changes" in out


def test_log_errors_filters_noise():
    log = "\n".join(
        [
            "2026-11-27 10:00:00 ERROR something failed",
            "2026-11-27 10:00:01 INFO all good",
            "2026-11-27 10:00:02 WARNING comfort bridge slow",
            "Traceback (most recent call last):",
        ]
    )
    tools.begin_turn(FakeHA(log=log), None)

    out = tools.get_log_errors()

    assert "something failed" in out
    assert "comfort bridge slow" in out
    assert "Traceback" in out
    assert "all good" not in out


def test_log_errors_pattern_and_clamp():
    log = "\n".join(
        f"2026-11-27 10:00:{i:02d} ERROR failure {i}" for i in range(30)
    )
    tools.begin_turn(FakeHA(log=log), None)

    out = tools.get_log_errors(lines=5, pattern="")

    assert "20 matching log line(s)" in out
    assert "failure 29" in out
    assert "failure 9" not in out


def test_log_errors_pattern():
    log = (
        "2026-11-27 10:00:00 ERROR other thing\n"
        "2026-11-27 10:00:01 WARNING Comfort bridge offline"
    )
    tools.begin_turn(FakeHA(log=log), None)

    out = tools.get_log_errors(pattern="comfort")

    assert "Comfort bridge offline" in out
    assert "other thing" not in out


def test_log_errors_none_found():
    tools.begin_turn(FakeHA(log="2026-11-27 10:00:00 INFO quiet"), None)
    out = tools.get_log_errors()
    assert "No ERROR or WARNING lines" in out


def test_system_info_lists_comfort_entities():
    config = {
        "version": "2026.11.1",
        "time_zone": "Europe/London",
        "unit_system": {"temperature": "°C"},
    }
    tools.begin_turn(FakeHA(config=config), None)
    out = tools.get_system_info()

    assert "Home Assistant version: 2026.11.1" in out
    assert "Europe/London" in out
    assert "Entities: 3" in out
    assert "sensor.comfort_system_status = Trouble" in out


def test_system_info_without_comfort():
    states = [
        {
            "entity_id": "light.kitchen",
            "state": "on",
            "attributes": {"friendly_name": "Kitchen"},
        }
    ]
    tools.begin_turn(FakeHA(states=states, config={"version": "1"}), None)
    out = tools.get_system_info()

    assert "No Comfort entities found" in out


def test_emits_tool_events():
    events = []
    tools.begin_turn(FakeHA(), events.append)

    tools.get_entity("sensor.comfort_system_status")

    assert events[0] == {
        "type": "tool",
        "status": "start",
        "name": "get_entity",
        "summary": "sensor.comfort_system_status",
    }
    assert events[-1] == {
        "type": "tool",
        "status": "end",
        "name": "get_entity",
    }


def test_tool_call_limit():
    tools.begin_turn(FakeHA(), None)

    for _ in range(tools.MAX_TOOL_CALLS):
        tools.list_entities()

    with pytest.raises(ToolError, match="limit"):
        tools.list_entities()


def test_missing_ha_client():
    tools.begin_turn(None, None)
    with pytest.raises(ToolError, match="not configured"):
        tools.list_entities()


# ---- read_cytech_docs ------------------------------------------------------

DOC = (
    b"# Guide\n\nintro text\n\n"
    b"## Battery\n\nbattery words here\n\n"
    b"## Network\n\nnetwork words here\n"
)


class FakeResponse:
    def __init__(
        self,
        status=200,
        body=b"",
        content_type="text/plain; charset=utf-8",
        chunks=None,
    ):
        self.status_code = status
        self.headers = {"Content-Type": content_type}
        self._chunks = chunks if chunks is not None else [body]

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def iter_content(self, size):
        yield from self._chunks


class FakeHTTP:
    def __init__(self, responses):
        self.responses = list(responses)
        self.calls = []

    def __call__(self, url, **kwargs):
        self.calls.append((url, kwargs))
        response = self.responses.pop(0)
        if isinstance(response, Exception):
            raise response
        return response


def version_states(version):
    return STATES + [
        {
            "entity_id": "sensor.cytech_version",
            "state": version,
            "attributes": {"friendly_name": "Cytech Version"},
        }
    ]


def bind_docs(monkeypatch, responses, version="61", notify=None):
    http = FakeHTTP(responses)
    monkeypatch.setattr(tools.requests, "get", http)
    tools.begin_turn(FakeHA(states=version_states(version)), notify)
    return http


def test_read_docs_pins_installed_version(monkeypatch):
    http = bind_docs(monkeypatch, [FakeResponse(body=DOC)])
    out = tools.read_cytech_docs("SUPPORT.md")

    assert http.calls[0][0] == (
        "https://raw.githubusercontent.com/Cytech-Technology/"
        "ComfortHA-yaml/61/SUPPORT.md"
    )
    assert "at ref 61" in out
    assert "battery words here" in out

    url, options = http.calls[0]
    assert options == {
        "headers": {"Accept": "text/plain"},
        "allow_redirects": False,
        "timeout": tools._DOC_TIMEOUT,
        "stream": True,
    }


@pytest.mark.parametrize(
    "path",
    [
        "first_boot.sh",
        "manifest.json",
        "packages/cytech.yaml",
        "dashboards/welcome.yaml",
        "../SUPPORT.md",
        "/SUPPORT.md",
        "SUPPORT.md?raw=1",
        "cytech_comfort_mqtt/DOCS.md",
        "cytechtech/ucmpi4/DOCS.md",
    ],
)
def test_read_docs_rejects_unlisted_paths(path):
    tools.begin_turn(FakeHA(), None)
    with pytest.raises(ToolError, match="Unknown public document"):
        tools.read_cytech_docs(path)


CONFIG_MANIFEST = json.dumps(
    {
        "version": "61",
        "git_tag": "61",
        "changelog": (
            "New in v61: the Control page appears after the app update. "
            "This update includes everything from v60, listed here in full: "
            "New in v60: a re-release with no change to how it works. "
            "This update includes everything from v59, listed here in full: "
            "New in v59: the Control page."
        ),
        "details": "OPERATOR-ONLY first_boot.sh relay notes",
        "warnings": [],
        "files": ["first_boot.sh", "manifest.json"],
    }
).encode()


def test_read_config_changelog_exposes_only_release_notes(monkeypatch):
    http = bind_docs(monkeypatch, [FakeResponse(body=CONFIG_MANIFEST)])

    out = tools.read_cytech_docs("CONFIG_CHANGELOG")

    assert http.calls[0][0] == (
        "https://raw.githubusercontent.com/Cytech-Technology/"
        "ComfortHA-yaml/main/manifest.json"
    )
    assert "Configuration release notes for version 61" in out
    assert "New in v61" in out
    assert "New in v59" in out
    assert "OPERATOR-ONLY" not in out
    assert "first_boot.sh" not in out
    assert "at ref main" in out


def test_read_config_changelog_filters_one_version(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=CONFIG_MANIFEST)])

    out = tools.read_cytech_docs("CONFIG_CHANGELOG", contains="v60")

    assert "New in v60" in out
    assert "New in v61" not in out
    assert "New in v59" not in out
    assert "from v59" in out


def test_read_config_changelog_accepts_a_version_in_a_phrase(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=CONFIG_MANIFEST)])

    out = tools.read_cytech_docs(
        "CONFIG_CHANGELOG", contains="what changed in v59"
    )

    assert "New in v59" in out
    assert "New in v61" not in out


def test_read_config_changelog_unknown_version_lists_versions(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=CONFIG_MANIFEST)])

    out = tools.read_cytech_docs("CONFIG_CHANGELOG", contains="v99")

    assert "No part of the configuration release notes matched" in out
    assert "Versions available: v61, v60, v59" in out


def test_read_config_changelog_rejects_bad_json(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=b"<html>not json</html>")])

    with pytest.raises(ToolError, match="could not be read"):
        tools.read_cytech_docs("CONFIG_CHANGELOG")


COMFORT_APP_CHANGELOG = (
    "# Changelog\n\n"
    "## [1.1.0] 2026-11-22\n\n"
    "### Added\n- Comfort Home Control MQTT and cclx parsing.\n\n"
    "### Fixed\n- Button highlighting for pass through mode.\n\n"
    "## [1.0.11] 2026-10-01\n\n"
    "### Added\n- Live Alarm & Trouble Status reporting.\n"
).encode()


def test_read_comfort_app_changelog(monkeypatch):
    http = bind_docs(monkeypatch, [FakeResponse(body=COMFORT_APP_CHANGELOG)])

    out = tools.read_cytech_docs("COMFORT_APP_CHANGELOG")

    assert http.calls[0][0] == (
        "https://raw.githubusercontent.com/cytechtech/ucmpi4/"
        "main/cytech_comfort_mqtt/CHANGELOG.md"
    )
    assert "COMFORT_APP_CHANGELOG (Cytech Comfort app release notes)" in out
    assert "raw.githubusercontent.com/cytechtech/ucmpi4" in out
    assert "1.1.0" in out
    assert "1.0.11" in out
    assert "at ref main" in out


def test_read_comfort_app_changelog_filters_one_version(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=COMFORT_APP_CHANGELOG)])

    out = tools.read_cytech_docs("COMFORT_APP_CHANGELOG", contains="1.1.0")

    assert "Comfort Home Control MQTT" in out
    assert "Live Alarm & Trouble Status" not in out
    assert "## [1.0.11]" not in out


def test_read_comfort_app_changelog_unknown_version_lists_sections(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=COMFORT_APP_CHANGELOG)])

    out = tools.read_cytech_docs("COMFORT_APP_CHANGELOG", contains="9.9.9")

    assert "No section of COMFORT_APP_CHANGELOG matched" in out
    assert "## [1.1.0] 2026-11-22" in out
    assert "## [1.0.11] 2026-10-01" in out


COMFORT_APP_DOCS = (
    b"# Cytech Comfort\n\nintro words\n\n"
    b"## Alarm Control\n\narm modes here\n\n"
    b"## Home Control MQTT\n\nhome control words here\n"
)

COMFORT_APP_README = (
    b"# Comfort to MQTT\n\nabout words here\n\n"
    b"## Comfort Home Control\n\nsupported objects here\n"
)


def test_read_comfort_app_docs(monkeypatch):
    http = bind_docs(monkeypatch, [FakeResponse(body=COMFORT_APP_DOCS)])

    out = tools.read_cytech_docs("COMFORT_APP_DOCS")

    assert http.calls[0][0] == (
        "https://raw.githubusercontent.com/cytechtech/ucmpi4/"
        "main/cytech_comfort_mqtt/DOCS.md"
    )
    assert "COMFORT_APP_DOCS (Cytech Comfort app documentation)" in out
    assert "raw.githubusercontent.com/cytechtech/ucmpi4" in out
    assert "arm modes here" in out
    assert "home control words here" in out
    assert "installed separately" in out


def test_read_comfort_app_docs_filters_sections(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=COMFORT_APP_DOCS)])

    out = tools.read_cytech_docs("COMFORT_APP_DOCS", contains="Home Control")

    assert "home control words here" in out
    assert "arm modes here" not in out


def test_read_comfort_app_readme(monkeypatch):
    http = bind_docs(monkeypatch, [FakeResponse(body=COMFORT_APP_README)])

    out = tools.read_cytech_docs("COMFORT_APP_README")

    assert http.calls[0][0] == (
        "https://raw.githubusercontent.com/cytechtech/ucmpi4/"
        "main/cytech_comfort_mqtt/README.md"
    )
    assert "COMFORT_APP_README (Cytech Comfort app overview)" in out
    assert "about words here" in out
    assert "supported objects here" in out


def test_docs_http_get_refuses_a_lookalike_comfort_repo():
    with pytest.raises(ToolError, match="address refused"):
        tools._http_get(
            "https://raw.githubusercontent.com/cytechtech/ucmpi4evil/"
            "main/cytech_comfort_mqtt/CHANGELOG.md"
        )


def test_read_docs_tag_404_falls_back_to_main(monkeypatch):
    http = bind_docs(
        monkeypatch, [FakeResponse(status=404), FakeResponse(body=DOC)]
    )
    out = tools.read_cytech_docs("cytech_ai_assistant/DOCS.md")

    assert http.calls[0][0].endswith("/61/cytech_ai_assistant/DOCS.md")
    assert http.calls[1][0].endswith("/main/cytech_ai_assistant/DOCS.md")
    assert "at ref main" in out
    assert "not published for configuration version 61" in out
    assert "battery words here" in out


@pytest.mark.parametrize("version", ["unknown", "unavailable", "62.0", "v62", "0", ""])
def test_read_docs_invalid_version_uses_main(monkeypatch, version):
    http = bind_docs(monkeypatch, [FakeResponse(body=DOC)], version=version)
    out = tools.read_cytech_docs("SUPPORT.md")

    assert "/main/SUPPORT.md" in http.calls[0][0]
    assert "could not be read" in out


def test_read_docs_missing_version_entity_uses_main(monkeypatch):
    http = FakeHTTP([FakeResponse(body=DOC)])
    monkeypatch.setattr(tools.requests, "get", http)
    tools.begin_turn(FakeHA(), None)

    out = tools.read_cytech_docs("SUPPORT.md")

    assert "/main/SUPPORT.md" in http.calls[0][0]
    assert "could not be read" in out


def test_read_docs_both_404(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(status=404), FakeResponse(status=404)])
    with pytest.raises(ToolError, match="not published"):
        tools.read_cytech_docs("SUPPORT.md")


def test_read_docs_contains_filters_sections(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=DOC)])
    out = tools.read_cytech_docs("SUPPORT.md", contains="BATTERY")

    assert "battery words here" in out
    assert "network words here" not in out
    assert "BATTERY" not in out


def test_read_docs_contains_no_match_lists_headings(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=DOC)])
    out = tools.read_cytech_docs("SUPPORT.md", contains="zebra")

    assert "No section" in out
    assert "## Battery" in out
    assert "zebra" not in out


def test_read_docs_filter_is_clamped(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=DOC)])
    needle = "x" * 200 + "battery"

    out = tools.read_cytech_docs("SUPPORT.md", contains=needle)

    assert "No section" in out
    assert "x" * 81 not in out


def test_read_docs_does_not_leak_filter_in_events(monkeypatch):
    events = []
    bind_docs(monkeypatch, [FakeResponse(body=DOC)], notify=events.append)

    tools.read_cytech_docs("SUPPORT.md", contains="owner-secret-value")

    assert events[0] == {
        "type": "tool",
        "status": "start",
        "name": "read_cytech_docs",
        "summary": "SUPPORT.md",
    }
    assert "owner-secret-value" not in json.dumps(events)


def test_read_docs_two_read_budget_counts_fallback_once(monkeypatch):
    http = bind_docs(
        monkeypatch,
        [
            FakeResponse(status=404),
            FakeResponse(body=DOC),
            FakeResponse(status=404),
            FakeResponse(body=DOC),
        ],
    )

    tools.read_cytech_docs("SUPPORT.md")
    tools.read_cytech_docs("SUPPORT.md")
    with pytest.raises(ToolError, match="limit"):
        tools.read_cytech_docs("SUPPORT.md")

    assert len(http.calls) == 4


def test_read_docs_refuses_redirect(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(status=302)])
    with pytest.raises(ToolError, match="redirected"):
        tools.read_cytech_docs("SUPPORT.md")


def test_read_docs_refuses_unexpected_content_type(monkeypatch):
    bind_docs(
        monkeypatch,
        [FakeResponse(body=b"<html></html>", content_type="text/html; charset=utf-8")],
    )
    with pytest.raises(ToolError, match="unexpected format"):
        tools.read_cytech_docs("SUPPORT.md")


def test_read_docs_http_error(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(status=500)])
    with pytest.raises(ToolError, match="HTTP 500"):
        tools.read_cytech_docs("SUPPORT.md")


def test_read_docs_network_error(monkeypatch):
    bind_docs(monkeypatch, [requests.ConnectionError("boom")])
    with pytest.raises(ToolError, match="Cannot reach"):
        tools.read_cytech_docs("SUPPORT.md")


def test_read_docs_caps_download_and_output(monkeypatch):
    body = b"x" * (tools.MAX_DOC_DOWNLOAD_BYTES + 5_000)
    bind_docs(monkeypatch, [FakeResponse(body=body)])

    out = tools.read_cytech_docs("SUPPORT.md")

    assert "cut at the size limit" in out
    assert len(out.encode("utf-8")) <= tools.MAX_DOC_OUTPUT_BYTES


def test_read_docs_normalizes_line_endings(monkeypatch):
    bind_docs(monkeypatch, [FakeResponse(body=b"# Title\r\n\r\nbody\r\n")])
    out = tools.read_cytech_docs("SUPPORT.md")

    assert "\r" not in out
    assert "# Title\n\nbody" in out


def test_read_docs_redacts_document_text(monkeypatch):
    body = (
        b"# Secrets\n\npassword=hunter2\n\n"
        b"token sk-ant-abcdefghijkl\n\ncyc_abcdefghijklmnopqrstuvwx\n"
    )
    bind_docs(monkeypatch, [FakeResponse(body=body)])
    out = tools.read_cytech_docs("SUPPORT.md")

    assert "hunter2" not in out
    assert "sk-ant-abcdefghijkl" not in out
    assert "cyc_abcdefghijklmnopqrstuvwx" not in out
    assert "[redacted" in out


def test_read_docs_is_registered():
    assert tools.read_cytech_docs in tools.TOOLS
