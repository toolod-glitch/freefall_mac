"""Outskill fix (18 Dec 2026): speed pass, brain side.

- The pooled model connection is kept 60 s between requests (httpx's default was 5 s, so the first
  step of every task after a pause paid DNS + TCP + TLS again).
- A session opens the planner's, the safety checker's and cloud speech-to-text's HTTPS connections
  when it starts and when the user starts to talk: one HEAD request each, no key, prompt or picture.
- OpenAI Responses reuses the pooled connection instead of a new client per request.
- Anthropic: the system prompt is sent as one cached block; cache reads are recorded.
"""

from __future__ import annotations

import asyncio
import json
import struct

import httpx
import pytest

from freefall import decide, providers
from freefall.audio import stt as stt_mod
from freefall.config import Config
from freefall.providers import _http, get_provider, warmup
from freefall.providers.base import Message
from freefall.server.session import WARM_EVERY_S, Session
from freefall.types import Frame

FRAME = Frame(b"jpg", 4, 2, 0.0)


# ------------------------------------------------------------- pool limits


def test_pooled_clients_keep_an_idle_connection_for_sixty_seconds(monkeypatch):
    made = []
    real = httpx.AsyncClient

    def spy(**kw):
        made.append(kw)
        return real(**kw)

    monkeypatch.setattr(httpx, "AsyncClient", spy)

    async def go():
        try:
            _http.client("https://pool.example.test/v1")
        finally:
            await _http.aclose_all()

    asyncio.run(go())
    assert _http.KEEPALIVE_S == 60.0
    assert made and made[0]["limits"].keepalive_expiry == 60.0


# ------------------------------------------------------------------- warm


def _mock_client(monkeypatch, handler):
    seen = []

    def wrapped(request):
        seen.append(request)
        return handler(request)

    c = httpx.AsyncClient(transport=httpx.MockTransport(wrapped))
    asked = []
    monkeypatch.setattr(_http, "client", lambda base_url="": asked.append(base_url) or c)
    return seen, asked


def test_warm_sends_one_head_with_no_key_to_the_base_url(monkeypatch):
    seen, asked = _mock_client(monkeypatch, lambda r: httpx.Response(404))
    real_warm = _http.warm.__wrapped__
    assert asyncio.run(real_warm("https://api.example.test/v1")) is True
    assert asked == ["https://api.example.test/v1"]  # the same pool key the provider's requests use
    assert len(seen) == 1 and seen[0].method == "HEAD"
    assert str(seen[0].url) == "https://api.example.test/v1"
    names = {k.lower() for k in seen[0].headers}
    assert not names & {"authorization", "x-api-key", "x-goog-api-key"}
    assert not seen[0].content


@pytest.mark.parametrize(
    "url", ["", "http://api.example.test/v1", "https://localhost:8000/v1", "https://127.0.0.1/v1", "nonsense"]
)
def test_warm_skips_plain_http_and_servers_on_this_computer(monkeypatch, url):
    seen, asked = _mock_client(monkeypatch, lambda r: httpx.Response(200))
    assert asyncio.run(_http.warm.__wrapped__(url)) is False
    assert seen == [] and asked == []


def test_a_failed_warm_up_is_quiet(monkeypatch):
    def refuse(request):
        raise httpx.ConnectError("no route", request=request)

    _mock_client(monkeypatch, refuse)
    assert asyncio.run(_http.warm.__wrapped__("https://api.example.test/v1")) is False


# --------------------------------------------------------------- sessions


class _Keyed:
    def __init__(self, url, key="k"):
        self.base_url, self._key = url, key


async def _noop(*_a, **_k):
    return None


def _session(monkeypatch, provider, decider, stt=None):
    warmed = []

    async def record(url):
        warmed.append(url)
        return True

    monkeypatch.setattr(_http, "warm", record)
    monkeypatch.setattr(warmup, "connections", warmup.connections.__wrapped__)  # the real one (conftest)
    monkeypatch.setattr(providers, "get_provider", lambda spec, cfg=None: provider)
    monkeypatch.setattr(decide, "get_decider", lambda spec, cfg=None: decider)
    monkeypatch.setattr(stt_mod, "make_stt", lambda spec, cfg=None: stt)
    s = Session(Config(provider="fake", decider="fake"))
    s.local = False
    s.emit = _noop
    s.ring.push(Frame(b"test", 80, 60, 0))
    return s, warmed


def test_a_new_session_opens_the_planner_and_checker_connections(monkeypatch):
    planner = _Keyed("https://integrate.api.nvidia.com/v1")
    checker = _Keyed("https://api.openai.com/v1")
    s, warmed = _session(monkeypatch, planner, checker)

    async def go():
        try:
            await s.create({"modes": ["dry-run"], "mode": "dry-run"})
            await s.connecting
            first = list(warmed)
            s.warm_connections()  # again at once: the connections are still open
            again = s.connecting
            await again
            return first, len(warmed)
        finally:
            await s.close()

    first, total = asyncio.run(go())
    assert first == ["https://integrate.api.nvidia.com/v1", "https://api.openai.com/v1"]
    assert total == 2 and WARM_EVERY_S == 30.0


def test_speech_to_text_in_the_cloud_is_opened_too_and_a_shared_server_once(monkeypatch):
    s, warmed = _session(
        monkeypatch,
        _Keyed("https://api.openai.com/v1"),
        _Keyed("https://api.openai.com/v1"),
        stt=_Keyed("https://api.groq.com/openai/v1"),
    )

    async def go():
        try:
            await s.create({"modes": ["dry-run"], "mode": "dry-run"})
            await s.connecting
        finally:
            await s.close()

    asyncio.run(go())
    assert warmed == ["https://api.openai.com/v1", "https://api.groq.com/openai/v1"]


def test_no_connection_to_a_server_without_a_key_or_on_this_computer(monkeypatch):
    local, keyless = _Keyed("http://127.0.0.1:11434/v1"), _Keyed("https://api.openai.com/v1", key=None)
    s, warmed = _session(monkeypatch, local, keyless)

    async def go():
        try:
            await s.create({"modes": ["dry-run"], "mode": "dry-run"})
            await s.connecting
        finally:
            await s.close()

    asyncio.run(go())
    assert warmed == []


def test_the_first_sound_of_a_push_to_talk_opens_the_connection(monkeypatch):
    s, warmed = _session(monkeypatch, _Keyed("https://api.anthropic.com/v1"), _Keyed("", key=None))
    pcm = struct.pack(">BdI", 2, 1.0, 1) + b"\x00\x01" * 160

    async def go():
        try:
            await s.create({"modes": ["dry-run"], "mode": "dry-run"})
            await s.connecting
            s.connected_at = float("-inf")  # 30 s later
            s.media(pcm)
            started = s.connecting
            await started
            s.connected_at = float("-inf")
            s.media(pcm)  # the same recording goes on: no second warm-up
            return started is s.connecting
        finally:
            await s.close()

    assert asyncio.run(go()) is True
    assert warmed == ["https://api.anthropic.com/v1"] * 2  # session start, then the talk


# ------------------------------------------------------- OpenAI Responses


def test_openai_responses_reuses_one_pooled_client(monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "sk-test")
    made = []
    real = httpx.AsyncClient

    def reply(request):
        body = (
            'data: {"type": "response.output_text.delta", "delta": "done \\"x\\"\\n"}\n\n'
            'data: {"type": "response.completed", "response": {"usage": {"input_tokens": 3, "output_tokens": 2}}}\n\n'
        )
        return httpx.Response(200, content=body.encode(), headers={"content-type": "text/event-stream"})

    def spy(**kw):
        made.append(kw)
        return real(transport=httpx.MockTransport(reply), **kw)

    monkeypatch.setattr(httpx, "AsyncClient", spy)
    p = get_provider("openai:gpt-test", Config())

    async def go():
        try:
            out = []
            for _ in range(3):
                out.append("".join([c async for c in p.stream([Message("user", "hi")], images=(FRAME,))]))
            return out
        finally:
            await _http.aclose_all()

    assert asyncio.run(go()) == ['done "x"\n'] * 3
    assert len(made) == 1  # one client, one kept-alive connection, for every step


# -------------------------------------------------------------- Anthropic


def test_anthropic_caches_the_system_prompt_and_records_cache_reads(monkeypatch):
    seen = []

    def reply(request):
        seen.append(json.loads(request.content))
        events = [
            {"type": "message_start", "message": {"usage": {"input_tokens": 1400, "cache_read_input_tokens": 1664}}},
            {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "click 1 2\n"}},
            {"type": "message_delta", "usage": {"output_tokens": 4}},
            {"type": "message_stop"},
        ]
        body = "".join(f"data: {json.dumps(e)}\n\n" for e in events)
        return httpx.Response(200, content=body.encode(), headers={"content-type": "text/event-stream"})

    c = httpx.AsyncClient(transport=httpx.MockTransport(reply))
    monkeypatch.setattr(_http, "client", lambda base_url="": c)
    monkeypatch.setenv("ANTHROPIC_API_KEY", "k")
    p = get_provider("anthropic:claude-haiku-5-5", Config())

    async def go():
        messages = [Message("system", "rules"), Message("user", "go")]
        return "".join([x async for x in p.stream(messages, images=(FRAME,))])

    assert asyncio.run(go()) == "click 1 2\n"
    system = seen[0]["system"]
    assert system == [{"type": "text", "text": "rules", "cache_control": {"type": "ephemeral"}}]
    # The picture and the turn's text stay after the breakpoint, uncached.
    assert [b["type"] for b in seen[0]["messages"][0]["content"]] == ["image", "text"]
    assert p.timing.cached_tokens == 1664 and p.timing.input_tokens == 1400


def test_planners_with_their_own_warm_up_are_not_built_here(monkeypatch):
    built = []
    monkeypatch.setattr(providers, "get_provider", lambda spec, cfg=None: built.append(spec))
    monkeypatch.setattr(decide, "get_decider", lambda spec, cfg=None: _Keyed("https://api.openai.com/v1"))
    monkeypatch.setattr(stt_mod, "make_stt", lambda spec, cfg=None: _Keyed("", key=None))
    for spec in ("chatgpt:", "codex:gpt-test"):
        assert warmup.urls(Config(provider=spec)) == ["https://api.openai.com/v1"]
    assert built == []


def test_a_spec_that_does_not_build_is_skipped(monkeypatch):
    def broken(spec, cfg=None):
        raise ValueError("unknown vendor")

    monkeypatch.setattr(providers, "get_provider", broken)
    monkeypatch.setattr(decide, "get_decider", broken)
    monkeypatch.setattr(stt_mod, "make_stt", lambda spec, cfg=None: _Keyed("https://api.groq.com/openai/v1"))
    assert warmup.urls(Config()) == ["https://api.groq.com/openai/v1"]
