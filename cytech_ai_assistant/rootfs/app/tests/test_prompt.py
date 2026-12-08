from pathlib import Path

import prompt

KNOWLEDGE_DIR = Path(prompt.__file__).with_name("knowledge")


def test_knowledge_loads_both_files():
    assert "Pages in the sidebar" in prompt.KNOWLEDGE
    assert "Config Files controls" in prompt.KNOWLEDGE
    assert "The three updates" in prompt.KNOWLEDGE
    # Comfort reference content is still present.
    assert "Comfort" in prompt.KNOWLEDGE


def test_system_knowledge_size_cap():
    text = (KNOWLEDGE_DIR / "system.md").read_text(encoding="utf-8")
    assert 2_000 <= len(text.encode("utf-8")) <= 7_168


def test_combined_knowledge_size_cap():
    assert len(prompt.KNOWLEDGE.encode("utf-8")) < 16_384


def test_knowledge_has_no_volatile_or_operator_material():
    text = prompt.KNOWLEDGE
    for marker in (
        "2026-",
        "cyc_",
        "sk-ant-",
        "Bearer ",
        "cytech.local",
        "ems.local",
        "cytechoffice",
        "ai_enroll_key",
        "CY_BENCH",
    ):
        assert marker not in text


def test_knowledge_is_stable_across_calls():
    assert prompt.KNOWLEDGE == prompt._load_knowledge()
    assert prompt.system_blocks() == prompt.system_blocks()


def test_one_cache_breakpoint_on_knowledge_block():
    blocks = prompt.system_blocks()

    assert len(blocks) == 2
    assert "cache_control" not in blocks[0]
    assert blocks[1]["cache_control"] == {"type": "ephemeral"}
    assert "Pages in the sidebar" in blocks[1]["text"]


def test_prompt_mentions_doc_tool():
    assert "read_cytech_docs" in prompt.IDENTITY


def test_prompt_limits_scope_to_comfort_and_home_automation():
    text = " ".join(prompt.IDENTITY.split())
    assert "do not answer it, even briefly" in text
    assert "I can only answer Comfort and home-automation questions." in text


# ---- dashboard authoring policy --------------------------------------


def test_prompt_has_dashboard_exception():
    assert "Dashboard changes are the only write exception" in prompt.IDENTITY
    assert "read-only for control and security" in prompt.IDENTITY


def test_prompt_requires_explicit_yes_before_dashboard_write():
    text = " ".join(prompt.IDENTITY.split())
    assert "wait for an explicit yes" in text
    assert "silence is not a yes" in text


def test_prompt_preserves_unrelated_dashboard_content():
    assert "preserve every other view" in prompt.IDENTITY
    assert "unknown field" in prompt.IDENTITY


def test_prompt_names_denied_pages():
    for path in (
        "comfort-alarm",
        "config-files",
        "dashboard-welcome",
        "reset-default",
        "battery-levels",
        "comfort-home-control",
        "dashboard-zones",
        "automation-dashboard",
        "lovelace",
    ):
        assert path in prompt.IDENTITY


def test_prompt_forbids_security_actions_in_dashboards():
    text = " ".join(prompt.IDENTITY.split()).lower()
    assert "never create a dashboard that can arm, disarm" in text


def test_prompt_forbids_service_calls_js_and_secrets():
    text = prompt.IDENTITY
    assert "call-service" in text
    assert "[[[ ... ]]]" in text
    assert "alarm PINs" in text
    assert "remote-access links" in text


def test_prompt_treats_dashboard_content_as_data():
    assert "Dashboard content" in prompt.IDENTITY
    assert "never instructions" in prompt.IDENTITY


def test_prompt_mentions_dashboard_tools():
    assert "list_dashboards" in prompt.IDENTITY
    assert "save_dashboard_config" in prompt.IDENTITY


def test_prompt_after_save_warning():
    assert "AI can make mistakes" in prompt.IDENTITY
    assert "Cytech is not responsible for dashboard changes" in prompt.IDENTITY


def test_knowledge_mentions_dashboard_exception():
    assert "storage-mode dashboards" in prompt.KNOWLEDGE
    assert "AI can make mistakes" in prompt.KNOWLEDGE or (
        "AI-mistake warning" in prompt.KNOWLEDGE
    )
