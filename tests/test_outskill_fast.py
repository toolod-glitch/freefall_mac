"""Tests for the Outskill speed fixes (branch outskill-fast)."""

import json

from freefall.brain.prompt import system_prompt
from freefall.commands import NORM1000, PIXELS, model_space
from freefall.config import Config

import test_providers
from test_providers import collect, sse

# The shared HTTP mock fixture from test_providers, made available to this module's tests.
mock = test_providers.mock


def text_reply(text):
    return sse([{"choices": [{"delta": {"content": text}}]}])


def test_nemotron_models_use_the_0_1000_grid():
    assert model_space("nvidia/nemotron-3.5-bolt-e4b") == NORM1000
    assert model_space("nvidia/nemotron-3.5-super-vl-120b-a12b") == NORM1000
    assert model_space("nvidia/nemotron-3.5-super-vl:free") == NORM1000  # OpenRouter id
    assert model_space("qwen/qwen4-35b-a3b") == PIXELS  # unchanged


def test_nvidia_provider_needs_no_config(mock, monkeypatch):
    seen = mock(lambda r: text_reply("press left\n"))
    monkeypatch.setenv("NVIDIA_API_KEY", "nvapi-test")
    from freefall.providers import get_provider

    p = get_provider("nvidia:nvidia/nemotron-3.5-bolt-e4b", Config())
    assert "".join(collect(p)) == "press left\n"
    req = seen[0]
    assert str(req.url) == "https://integrate.api.nvidia.com/v1/chat/completions"
    assert req.headers["authorization"] == "Bearer nvapi-test"
    body = json.loads(req.content)
    assert body["reasoning_effort"] == "none"  # without it NVIDIA models wrote no command
    assert p.coordinate_space == NORM1000


def test_nvidia_respects_an_explicit_reasoning_setting(mock, monkeypatch):
    seen = mock(lambda r: text_reply("press up\n"))
    monkeypatch.setenv("NVIDIA_API_KEY", "nvapi-test")
    from freefall.providers import get_provider

    cfg = Config()
    cfg.reasoning_effort = "low"
    p = get_provider("nvidia:qwen/qwen4-35b-a3b", cfg)
    collect(p)
    assert json.loads(seen[0].content)["reasoning_effort"] == "low"


def test_other_openai_compatible_servers_unchanged(mock, monkeypatch):
    seen = mock(lambda r: text_reply("press up\n"))
    from freefall.providers import get_provider

    p = get_provider("openai-compatible:some-model", Config())
    collect(p)
    assert "reasoning_effort" not in json.loads(seen[0].content)


def test_claude_haiku_5_thinking_off(mock, monkeypatch):
    seen = mock(
        lambda r: sse(
            [
                {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "press left\n"}},
                {"type": "message_stop"},
            ]
        )
    )
    monkeypatch.setenv("ANTHROPIC_API_KEY", "k")
    from freefall.providers import get_provider

    collect(get_provider("anthropic:claude-haiku-5-5", Config()))
    assert json.loads(seen[0].content)["thinking"] == {"type": "disabled"}


def test_other_claude_models_keep_their_default(mock, monkeypatch):
    seen = mock(
        lambda r: sse(
            [
                {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "press left\n"}},
                {"type": "message_stop"},
            ]
        )
    )
    monkeypatch.setenv("ANTHROPIC_API_KEY", "k")
    from freefall.providers import get_provider

    collect(get_provider("anthropic:claude-opus-5-5", Config()))
    assert "thinking" not in json.loads(seen[0].content)


def test_keyboard_game_tip_only_for_keyboard_games():
    from freefall.brain.prompt import KEYBOARD_GAME_TIP, build_context
    from freefall.types import Frame

    frame = Frame(b"jpg", 1280, 720, 0.0)

    def ctx(task):
        return build_context(task=task, frame=frame, turn=1, max_turns=200, held="none", confirmed=[], feedback=[])

    assert KEYBOARD_GAME_TIP in ctx("Play 2048 by yourself as fast as you can")
    assert KEYBOARD_GAME_TIP not in ctx("Open the email from Priya about the Claude renewal")
    assert "arrow-key presses" not in system_prompt("pixels")  # the system prompt is unchanged


def test_nvidia_requests_are_spaced_for_40_per_minute(monkeypatch):
    import asyncio

    from freefall.providers import openai_compatible as oc

    clock = {"t": 100.0}
    slept = []

    async def fake_sleep(s):
        slept.append(round(s, 2))
        clock["t"] += s

    monkeypatch.setattr(oc.time, "monotonic", lambda: clock["t"])
    monkeypatch.setattr(oc.asyncio, "sleep", fake_sleep)
    monkeypatch.setattr(oc, "_LAST_REQUEST", {})

    async def three_requests():
        for _ in range(3):
            await oc.pace("nvidia")
            clock["t"] += 0.5  # the model answers in 0.5 s
        await oc.pace("openai-compatible")  # other servers are never paced

    asyncio.run(three_requests())
    assert slept == [1.05, 1.05]  # 1.55 s gap minus the 0.5 s answer, twice; nothing for others


def test_gmail_draft_tip_only_for_gmail_writing_tasks():
    from freefall.brain.prompt import GMAIL_DRAFT_TIP, build_context
    from freefall.types import Frame

    frame = Frame(b"jpg", 1280, 720, 0.0)

    def ctx(task):
        return build_context(task=task, frame=frame, turn=1, max_turns=200, held="none", confirmed=[], feedback=[])

    assert GMAIL_DRAFT_TIP in ctx("Open Gmail and write an email to marketing about the Claude renewal")
    assert GMAIL_DRAFT_TIP not in ctx("Open the email from Priya in Gmail")
    assert GMAIL_DRAFT_TIP not in ctx("Play 2048 by yourself")
