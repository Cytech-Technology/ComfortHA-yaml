import copy

import pytest
from anthropic.lib.tools import ToolError

import tools
from ha_client import HAError, HAWSCommandError


class Policy:
    def __init__(self, allow=True):
        self.allow_dashboard_changes = allow


class FakeDashboardHA:
    def __init__(
        self,
        dashboards=None,
        configs=None,
        mutate_on_save=False,
        fail_save=None,
    ):
        self.dashboards = copy.deepcopy(dashboards or [])
        self.configs = copy.deepcopy(configs or {})
        self.mutate_on_save = mutate_on_save
        self.fail_save = fail_save
        self.saved = []
        self.created = []

    def list_dashboards(self):
        return copy.deepcopy(self.dashboards)

    def get_dashboard_config(self, url_path, force=False):
        if url_path not in self.configs:
            raise HAWSCommandError("No config found.", code="config_not_found")
        return copy.deepcopy(self.configs[url_path])

    def save_dashboard_config(self, url_path, config):
        if self.fail_save is not None:
            raise self.fail_save
        self.saved.append((url_path, copy.deepcopy(config)))
        saved = copy.deepcopy(config)
        if self.mutate_on_save:
            saved["views"][0]["title"] = "changed by someone else"
        self.configs[url_path] = saved

    def create_dashboard(
        self, url_path, title, icon=None, show_in_sidebar=True, require_admin=False
    ):
        if any(item.get("url_path") == url_path for item in self.dashboards):
            raise HAWSCommandError(
                "The URL is already in use.",
                code="home_assistant_error",
                translation_key="url_already_exists",
            )
        entry = {
            "url_path": url_path,
            "title": title,
            "mode": "storage",
            "id": url_path,
        }
        if icon:
            entry["icon"] = icon
        self.dashboards.append(entry)
        self.created.append(copy.deepcopy(entry))
        return copy.deepcopy(entry)


def dashboard(url_path, title=None, mode="storage", dashboard_id=None, **extra):
    entry = {
        "url_path": url_path,
        "title": title or url_path,
        "mode": mode,
        "id": dashboard_id or url_path,
    }
    entry.update(extra)
    return entry


BASE_DASHBOARDS = [
    dashboard("my-home", "My Home"),
    dashboard("custom-system-info", "Custom System Info"),
    dashboard("comfort-alarm", "Comfort Alarm", mode="yaml"),
    dashboard("config-files", "Config Files", mode="yaml"),
    dashboard("dashboard-welcome", "Remote Access", mode="yaml"),
    dashboard("reset-default", "Reset to Default", mode="yaml"),
    dashboard("battery-levels", "System Info", mode="yaml"),
    dashboard("comfort-home-control", "Control", mode="yaml"),
    dashboard("dashboard-zones", "Comfort Entities", dashboard_id="dashboard_zones"),
    dashboard("automation-dashboard", "Register Control Example"),
    dashboard("lovelace", "Overview"),
    dashboard("map", "Your Map"),
]


def bind(ha, allow=True, admin=True, cancelled=None):
    tools.begin_turn(
        ha,
        None,
        Policy(allow),
        actor_is_admin=admin,
        is_cancelled=cancelled,
        actor_user_id="user-1",
    )


def make_ha(**kwargs):
    return FakeDashboardHA(dashboards=BASE_DASHBOARDS, **kwargs)


SIMPLE_CONFIG = {
    "views": [
        {
            "title": "Home",
            "cards": [{"type": "entities", "entities": ["sensor.temperature"]}],
        }
    ]
}


# ---- list -------------------------------------------------------------


def test_list_marks_yaml_and_fleet_pages_not_editable():
    bind(make_ha())
    text = tools.list_dashboards()

    assert "url_path=my-home" in text
    assert "editable=yes" in text
    assert "url_path=custom-system-info" in text
    for path in (
        "comfort-alarm",
        "config-files",
        "dashboard-zones",
        "automation-dashboard",
        "lovelace",
    ):
        line = next(line for line in text.splitlines() if f"url_path={path}" in line)
        assert "editable=no" in line


def test_list_works_when_gate_is_off():
    bind(make_ha(), allow=False, admin=False)
    assert "url_path=my-home" in tools.list_dashboards()


def test_list_marks_builtin_map_not_editable():
    bind(make_ha())
    text = tools.list_dashboards()
    line = next(line for line in text.splitlines() if "url_path=map" in line)
    assert "editable=no" in line
    assert "built-in Home Assistant panel" in line


def test_list_hides_admin_only_dashboard_from_non_admin():
    dashboards = BASE_DASHBOARDS + [
        dashboard("admin-home", "Admin Home", require_admin=True)
    ]
    bind(FakeDashboardHA(dashboards=dashboards), admin=False)
    text = tools.list_dashboards()
    assert "admin-home" not in text


# ---- get --------------------------------------------------------------


def test_get_returns_config_and_expected_hash():
    bind(make_ha(configs={"my-home": SIMPLE_CONFIG}))
    text = tools.get_dashboard_config("my-home")
    assert tools._config_hash(SIMPLE_CONFIG) in text
    assert '"views"' in text
    assert "expected_hash=" in text


def test_get_new_dashboard_guides_new_hash():
    bind(make_ha())
    text = tools.get_dashboard_config("my-home")
    assert 'expected_hash="new"' in text


@pytest.mark.parametrize(
    "url_path",
    [
        "comfort-alarm",
        "config-files",
        "dashboard-welcome",
        "reset-default",
        "battery-levels",
        "comfort-home-control",
        "dashboard-zones",
        "automation-dashboard",
        "lovelace",
    ],
)
def test_get_refuses_protected_dashboards(url_path):
    bind(make_ha(configs={url_path: SIMPLE_CONFIG}))
    with pytest.raises(ToolError, match="not editable|managed"):
        tools.get_dashboard_config(url_path)


def test_get_refuses_legacy_dashboard_automation():
    dashboards = BASE_DASHBOARDS + [
        dashboard("dashboard-automation", "Automation Example")
    ]
    bind(FakeDashboardHA(dashboards=dashboards))
    with pytest.raises(ToolError, match="not editable|managed"):
        tools.get_dashboard_config("dashboard-automation")


def test_get_refuses_builtin_map():
    bind(make_ha())
    with pytest.raises(ToolError, match="reserved"):
        tools.get_dashboard_config("map")


def test_deny_survives_title_rename():
    dashboards = [
        dashboard("comfort-alarm", "My Own Page", mode="yaml"),
    ]
    bind(FakeDashboardHA(dashboards=dashboards))
    with pytest.raises(ToolError, match="not editable|managed"):
        tools.get_dashboard_config("comfort-alarm")


def test_custom_system_info_is_editable():
    bind(make_ha(configs={"custom-system-info": SIMPLE_CONFIG}))
    assert "custom-system-info" in tools.get_dashboard_config("custom-system-info")


def test_get_refuses_unknown_dashboard():
    bind(make_ha())
    with pytest.raises(ToolError, match="No dashboard"):
        tools.get_dashboard_config("not-there")


def test_get_refuses_strategy_config():
    bind(make_ha(configs={"my-home": {"strategy": {"type": "original-states"}}}))
    with pytest.raises(ToolError, match="Strategy"):
        tools.get_dashboard_config("my-home")


def test_get_refuses_oversize_config():
    huge = {
        "views": [
            {
                "title": "Huge",
                "cards": [{"type": "markdown", "content": "x" * 9000}],
            }
        ]
    }
    bind(make_ha(configs={"my-home": huge}))
    with pytest.raises(ToolError, match="too large"):
        tools.get_dashboard_config("my-home")


def test_get_refuses_existing_secret_config():
    unsafe = {"views": [{"cards": [{"type": "markdown", "pin": "1234"}]}]}
    bind(make_ha(configs={"my-home": unsafe}))
    with pytest.raises(ToolError, match="PIN"):
        tools.get_dashboard_config("my-home")


# ---- gate -------------------------------------------------------------


def test_write_requires_opt_in():
    bind(make_ha(), allow=False, admin=True)
    with pytest.raises(ToolError, match="turned off"):
        tools.create_dashboard("new-home", "New Home")


def test_write_requires_admin_actor():
    bind(make_ha(), allow=True, admin=False)
    with pytest.raises(ToolError, match="administrator"):
        tools.create_dashboard("new-home", "New Home")


def test_write_refused_after_stop():
    bind(make_ha(), allow=True, admin=True, cancelled=lambda: True)
    with pytest.raises(ToolError, match="stopped"):
        tools.create_dashboard("new-home", "New Home")


# ---- create -----------------------------------------------------------


@pytest.mark.parametrize(
    "url_path",
    ["MyHome", "myhome", "-bad", "bad-", "a--b", "a_b", "a" * 30 + "-" + "b" * 34],
)
def test_create_rejects_bad_url_path(url_path):
    bind(make_ha())
    with pytest.raises(ToolError):
        tools.create_dashboard(url_path, "My Home")


@pytest.mark.parametrize("url_path", ["lovelace", "map"])
def test_create_refuses_denied_or_reserved_path(url_path):
    bind(make_ha())
    with pytest.raises(ToolError):
        tools.create_dashboard(url_path, "My Home")


def test_create_returns_created_dashboard():
    ha = make_ha()
    bind(ha)
    text = tools.create_dashboard("new-home", "New Home", "mdi:home")
    assert "new-home" in text
    assert 'expected_hash="new"' in text
    assert ha.created[0]["url_path"] == "new-home"
    assert ha.created[0]["icon"] == "mdi:home"


def test_create_duplicate_with_no_config_guides_save():
    bind(make_ha())
    text = tools.create_dashboard("my-home", "My Home")
    assert 'expected_hash="new"' in text


def test_create_duplicate_with_config_refuses():
    bind(make_ha(configs={"my-home": SIMPLE_CONFIG}))
    with pytest.raises(ToolError, match="already used"):
        tools.create_dashboard("my-home", "My Home")


def test_create_duplicate_race_reports_friendly_error():
    class RaceHA(FakeDashboardHA):
        def list_dashboards(self):
            return []

        def create_dashboard(self, *args, **kwargs):
            raise HAWSCommandError(
                "The URL is already in use.",
                code="home_assistant_error",
                translation_key="url_already_exists",
            )

    bind(RaceHA(dashboards=BASE_DASHBOARDS))
    with pytest.raises(ToolError, match="already in use"):
        tools.create_dashboard("my-home", "My Home")


# ---- save -------------------------------------------------------------


def test_save_requires_expected_hash():
    bind(make_ha(configs={"my-home": SIMPLE_CONFIG}))
    with pytest.raises(ToolError, match="expected_hash"):
        tools.save_dashboard_config("my-home", SIMPLE_CONFIG, "")


def test_save_accepts_new_for_new_dashboard():
    ha = make_ha()
    bind(ha)
    text = tools.save_dashboard_config("my-home", SIMPLE_CONFIG, "new")
    assert "Saved and verified" in text
    assert ha.saved[0][0] == "my-home"


def test_save_rejects_new_for_existing_dashboard():
    bind(make_ha(configs={"my-home": SIMPLE_CONFIG}))
    with pytest.raises(ToolError, match="already has a configuration"):
        tools.save_dashboard_config("my-home", SIMPLE_CONFIG, "new")


def test_save_rejects_hash_mismatch():
    bind(make_ha(configs={"my-home": SIMPLE_CONFIG}))
    with pytest.raises(ToolError, match="changed since you read it"):
        tools.save_dashboard_config(
            "my-home", SIMPLE_CONFIG, "0" * 64
        )


def test_save_is_idempotent_when_config_matches():
    ha = make_ha(configs={"my-home": SIMPLE_CONFIG})
    bind(ha)
    text = tools.save_dashboard_config(
        "my-home", SIMPLE_CONFIG, tools._config_hash(SIMPLE_CONFIG)
    )
    assert "already matches" in text
    assert ha.saved == []


def test_save_refuses_removals_without_flag():
    current = {
        "views": [
            {"title": "One", "cards": [{"type": "markdown", "content": "a"}]},
            {"title": "Two", "cards": [{"type": "markdown", "content": "b"}]},
        ]
    }
    submitted = {
        "views": [
            {"title": "One", "cards": [{"type": "markdown", "content": "a"}]}
        ]
    }
    bind(make_ha(configs={"my-home": current}))
    with pytest.raises(ToolError, match="removes"):
        tools.save_dashboard_config(
            "my-home", submitted, tools._config_hash(current)
        )


def test_save_allows_removals_with_flag():
    current = {
        "views": [
            {"title": "One", "cards": [{"type": "markdown", "content": "a"}]},
            {"title": "Two", "cards": [{"type": "markdown", "content": "b"}]},
        ]
    }
    submitted = {
        "views": [
            {"title": "One", "cards": [{"type": "markdown", "content": "a"}]}
        ]
    }
    ha = make_ha(configs={"my-home": current})
    bind(ha)
    text = tools.save_dashboard_config(
        "my-home",
        submitted,
        tools._config_hash(current),
        allow_removals=True,
    )
    assert "Saved and verified" in text
    assert ha.saved


def test_save_reports_read_back_mismatch():
    ha = make_ha(configs={"my-home": SIMPLE_CONFIG}, mutate_on_save=True)
    bind(ha)
    submitted = {
        "views": [
            {
                "title": "Home",
                "cards": [
                    {"type": "entities", "entities": ["sensor.temperature"]},
                    {"type": "markdown", "content": "note"},
                ],
            }
        ]
    }
    text = tools.save_dashboard_config(
        "my-home", submitted, tools._config_hash(SIMPLE_CONFIG)
    )
    assert "read-back did not match" in text


def test_save_rejects_missing_views():
    bind(make_ha())
    with pytest.raises(ToolError, match="views"):
        tools.save_dashboard_config("my-home", {"cards": []}, "new")


def test_save_rejects_strategy():
    bind(make_ha())
    with pytest.raises(ToolError, match="Strategy"):
        tools.save_dashboard_config(
            "my-home", {"strategy": {"type": "original-states"}}, "new"
        )


def test_save_refuses_protected_dashboard():
    bind(make_ha(configs={"dashboard-zones": SIMPLE_CONFIG}))
    with pytest.raises(ToolError, match="not editable|managed"):
        tools.save_dashboard_config(
            "dashboard-zones", SIMPLE_CONFIG, "new"
        )


def test_save_requires_gate():
    bind(make_ha(), allow=False)
    with pytest.raises(ToolError, match="turned off"):
        tools.save_dashboard_config("my-home", SIMPLE_CONFIG, "new")


# ---- sanitiser --------------------------------------------------------


def sanitise(config):
    tools._sanitise_config(config)


@pytest.mark.parametrize(
    "action",
    [
        {"action": "call-service", "service": "alarm_control_panel.alarm_arm_away"},
        {"action": "perform-action", "perform_action": "light.turn_on"},
        {"action": "fire-dom-event"},
        {"action": "javascript"},
        {"service": "light.turn_on"},
    ],
)
def test_sanitiser_rejects_service_calls(action):
    with pytest.raises(ToolError, match="service calls|unknown actions"):
        sanitise({"views": [{"cards": [{"type": "button", "tap_action": action}]}]})


def test_sanitiser_rejects_js_template():
    with pytest.raises(ToolError, match="JavaScript templates"):
        sanitise(
            {
                "views": [
                    {
                        "cards": [
                            {
                                "type": "custom:button-card",
                                "name": "[[[ return 'x' ]]]",
                            }
                        ]
                    }
                ]
            }
        )


def test_sanitiser_rejects_javascript_url():
    with pytest.raises(ToolError, match="JavaScript|executable"):
        sanitise(
            {
                "views": [
                    {
                        "cards": [
                            {
                                "type": "button",
                                "tap_action": {
                                    "action": "url",
                                    "url_path": "javascript:alert(1)",
                                },
                            }
                        ]
                    }
                ]
            }
        )


@pytest.mark.parametrize(
    "content",
    ["<script>alert(1)</script>", "<iframe src='x'>", "<img onerror='x'>"],
)
def test_sanitiser_rejects_html_execution(content):
    with pytest.raises(ToolError, match="scripts or HTML"):
        sanitise(
            {
                "views": [
                    {"cards": [{"type": "markdown", "content": content}]}
                ]
            }
        )


@pytest.mark.parametrize(
    "card_type",
    ["alarm-panel", "iframe", "webpage", "custom:comfort-home-control-card"],
)
def test_sanitiser_rejects_sensitive_cards(card_type):
    with pytest.raises(ToolError, match="card or tile feature"):
        sanitise({"views": [{"cards": [{"type": card_type}]}]})


@pytest.mark.parametrize(
    "feature",
    ["alarm-modes", "lock-commands", "cover-open-close"],
)
def test_sanitiser_rejects_sensitive_tile_features(feature):
    with pytest.raises(ToolError, match="card or tile feature"):
        sanitise(
            {
                "views": [
                    {
                        "cards": [
                            {"type": "tile", "features": [{"type": feature}]}
                        ]
                    }
                ]
            }
        )


@pytest.mark.parametrize(
    "entity",
    [
        "alarm_control_panel.comfort_alarm",
        "lock.front_door",
        "cover.gate",
        "script.arm_away",
        "input_button.press_me",
    ],
)
def test_sanitiser_rejects_sensitive_toggle(entity):
    with pytest.raises(ToolError, match="Toggle is only allowed"):
        sanitise(
            {
                "views": [
                    {
                        "cards": [
                            {
                                "type": "button",
                                "entity": entity,
                                "tap_action": {"action": "toggle"},
                            }
                        ]
                    }
                ]
            }
        )


@pytest.mark.parametrize(
    "entity", ["light.kitchen", "switch.fan", "fan.ceiling", "climate.hall"]
)
def test_sanitiser_allows_safe_toggle(entity):
    sanitise(
        {
            "views": [
                {
                    "cards": [
                        {
                            "type": "button",
                            "entity": entity,
                            "tap_action": {"action": "toggle"},
                        }
                    ]
                }
            ]
        }
    )


@pytest.mark.parametrize(
    "action",
    [
        {"action": "more-info"},
        {"action": "navigate", "navigation_path": "/lovelace/0"},
        {"action": "url", "url_path": "https://example.com"},
        {"action": "none"},
    ],
)
def test_sanitiser_allows_safe_actions(action):
    sanitise({"views": [{"cards": [{"type": "button", "tap_action": action}]}]})


def test_sanitiser_allows_safe_custom_card():
    sanitise(
        {
            "views": [
                {
                    "cards": [
                        {
                            "type": "custom:mini-graph-card",
                            "entities": ["sensor.temperature"],
                        }
                    ]
                }
            ]
        }
    )


@pytest.mark.parametrize(
    "key", ["pin", "code", "password", "access_token", "secret", "qrcode"]
)
def test_sanitiser_rejects_secret_keys(key):
    with pytest.raises(ToolError, match="PIN, code"):
        sanitise({"views": [{"cards": [{"type": "markdown", key: "value"}]}]})


def test_sanitiser_does_not_echo_secret_value():
    secret = "123456"
    with pytest.raises(ToolError) as info:
        sanitise(
            {"views": [{"cards": [{"type": "markdown", "pin": secret}]}]}
        )
    assert secret not in str(info.value)


def test_sanitiser_rejects_remote_access_link():
    with pytest.raises(ToolError, match="Remote-access"):
        sanitise(
            {
                "views": [
                    {
                        "cards": [
                            {
                                "type": "markdown",
                                "content": "https://abc.ts.net",
                            }
                        ]
                    }
                ]
            }
        )


def test_sanitiser_requires_action_for_security_entity():
    with pytest.raises(ToolError, match="Security entities"):
        sanitise(
            {
                "views": [
                    {
                        "cards": [
                            {
                                "type": "entities",
                                "entities": ["alarm_control_panel.comfort_alarm"],
                            }
                        ]
                    }
                ]
            }
        )


def test_sanitiser_allows_security_entity_with_more_info():
    sanitise(
        {
            "views": [
                {
                    "cards": [
                        {
                            "type": "entities",
                            "entities": [
                                {
                                    "entity": "alarm_control_panel.comfort_alarm",
                                    "tap_action": {"action": "more-info"},
                                }
                            ],
                        }
                    ]
                }
            ]
        }
    )


def test_sanitiser_rejects_templated_entity():
    with pytest.raises(ToolError, match="Templated entity"):
        sanitise(
            {
                "views": [
                    {
                        "cards": [
                            {
                                "type": "entities",
                                "entities": ["{{ states('sensor.x') }}"],
                            }
                        ]
                    }
                ]
            }
        )


def test_sanitiser_rejects_broad_wildcard():
    with pytest.raises(ToolError, match="wildcard"):
        sanitise(
            {
                "views": [
                    {
                        "cards": [
                            {
                                "type": "auto-entities",
                                "entities": ["alarm_control_panel.*"],
                            }
                        ]
                    }
                ]
            }
        )


def test_sanitiser_rejects_depth():
    config = {"views": []}
    node = config
    for _ in range(45):
        node["nested"] = {}
        node = node["nested"]
    with pytest.raises(ToolError, match="nested too deeply"):
        sanitise(config)


def test_config_size_limit():
    huge = {
        "views": [
            {"cards": [{"type": "markdown", "content": "x" * 9000}]}
        ]
    }
    with pytest.raises(ToolError, match="too large"):
        tools._check_config_size(huge)


# ---- registration -----------------------------------------------------


def test_dashboard_tools_registered():
    names = {tool.name for tool in tools.TOOLS}
    assert {
        "list_dashboards",
        "get_dashboard_config",
        "create_dashboard",
        "save_dashboard_config",
    } <= names


def test_no_delete_or_generic_ws_tool():
    names = {tool.name for tool in tools.TOOLS}
    assert "delete_dashboard" not in names
    assert "ws_command" not in names
    assert not hasattr(tools, "delete_dashboard")
