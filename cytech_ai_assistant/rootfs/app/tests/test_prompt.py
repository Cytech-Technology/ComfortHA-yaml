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
