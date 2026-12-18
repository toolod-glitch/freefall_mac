"""Outskill fix (18 Dec 2026): voice works out of the box.

- With no OpenAI key, a speech model already downloaded on this computer is
  push to talk's speech-to-text from the start (cli.serve_notes), marked
  `stt_auto`: it is not the "voice stays on this Mac" choice, so Live (Skydive
  mode) stays allowed and the app is not told the voice stays local.
- Instant commands understand web addresses as speech-to-text writes them:
  "OpenPlay2048.co", "open play 2048 dot co", "Go to play2048.co".
- A pinned model revision that Hugging Face no longer has says so (404).
"""

import asyncio
import json

import pytest

from freefall import cli, instant
from freefall.audio import local_speech
from freefall.audio.early import early_enabled
from freefall.audio.stt import stt_on_this_computer, voice_stays_local
from freefall.config import Config, _apply
from freefall.server.session import Session

KEYLESS = Config().stt  # openai:gpt-4o-mini-transcribe


@pytest.fixture
def no_openai(monkeypatch):
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    return monkeypatch


def _downloaded(monkeypatch, spec):
    monkeypatch.setattr(local_speech, "downloaded", lambda exclude="": spec if spec != exclude else None)


# ------------------------------------------------------------ serve_notes
def test_a_downloaded_model_is_the_speech_to_text_without_a_key(no_openai):
    _downloaded(no_openai, "parakeet:v3")
    cfg = Config(provider="fake:demo", decider="local")
    notes = cli.serve_notes(cfg)
    assert (cfg.stt, cfg.stt_auto) == ("parakeet:v3", True)
    assert any(f"{KEYLESS} has no key, so push to talk uses parakeet:v3 on this computer" in n for n in notes)
    assert not any("push to talk is off" in n for n in notes)
    # Live stays allowed; early transcription runs (it costs nothing locally).
    assert stt_on_this_computer(cfg) and not voice_stays_local(cfg) and early_enabled(cfg)


def test_without_a_downloaded_model_push_to_talk_says_where_to_download(no_openai):
    _downloaded(no_openai, None)
    cfg = Config(provider="fake:demo", decider="local")
    notes = cli.serve_notes(cfg)
    assert (cfg.stt, cfg.stt_auto) == ("off", False)
    assert any("push to talk is off" in n and "Settings > Voice > Download parakeet:v3" in n for n in notes)


def test_speech_turned_off_by_name_stays_off(no_openai):
    _downloaded(no_openai, "parakeet:v3")
    cfg = Config(provider="fake:demo", decider="local", stt="off")
    cfg.named = frozenset({"stt"})
    assert cli.serve_notes(cfg) == [] and cfg.stt == "off" and not cfg.stt_auto


def test_a_working_cloud_key_is_kept(monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "sk-test-not-real")
    _downloaded(monkeypatch, "parakeet:v3")
    cfg = Config(provider="fake:demo", decider="local")
    cli.serve_notes(cfg)
    assert (cfg.stt, cfg.stt_auto) == (KEYLESS, False)


def test_a_model_the_user_picked_still_keeps_the_voice_local(no_openai):
    cfg = Config(provider="fake:demo", decider="local", stt="parakeet:v3")
    assert cli.serve_notes(cfg) == [] and not cfg.stt_auto
    assert voice_stays_local(cfg)  # #1237: Live stays off for the user's own pick


def test_stt_auto_is_never_read_from_a_config_file_or_the_environment():
    cfg = Config()
    try:
        _apply(cfg, {"stt_auto": True})
    except ValueError:
        pass  # refused as an unknown setting: also fine
    assert cfg.stt_auto is False


def test_the_app_is_not_told_the_voice_stays_local_for_an_automatic_pick():
    class WS:
        def __init__(self):
            self.sent = []

        async def send(self, msg):
            self.sent.append(json.loads(msg))

    async def created(cfg):
        ws = WS()
        await Session(cfg, ws=ws).create({"mode": "dry-run", "modes": ["dry-run"]})
        return next(e for e in ws.sent if e["type"] == "session.created")["data"]

    auto = Config(provider="fake:demo", decider="local", stt="parakeet:v3")
    auto.stt_auto = True
    picked = Config(provider="fake:demo", decider="local", stt="parakeet:v3")
    a, p = asyncio.run(created(auto)), asyncio.run(created(picked))
    assert (a["stt"], a["voice_local"]) == ("parakeet:v3", False)
    assert (p["stt"], p["voice_local"]) == ("parakeet:v3", True)


# ------------------------------------------------------------ instant links
@pytest.mark.parametrize(
    "said",
    [
        "OpenPlay2048.co",  # Parakeet v3 on "open play2048 dot co"
        "Openplay2048.co",
        "OpenPlay2048.co.",
        "open play 2048 dot co",
        "Open play two thousand forty eight dot co.",
        "open play twenty forty eight dot co",
        "Open play 2048.co",
        "Go to play2048.co",
        "go to play 2048 dot co",
        "Visit play2048.co.",
        "Open the website play2048.co",
        "Can you open play2048 dot co please",
        # From the recording: three tries ended in "no app or folder by that name".
        "Open twenty forty eight dot co",
        "Open twenty forty eight dot co.",
        "Open 2048 dot co",
        "Open 2048.co.",  # 2048.co has no web server: the game is meant
    ],
)
def test_dictated_addresses_open_at_once(said):
    intent = instant.match(said, platform="macos", app="Google Chrome")
    assert intent is not None and (intent.kind, intent.text) == ("open", "https://play2048.co"), said


@pytest.mark.parametrize(
    "said,link",
    [
        ("OpenAI.com", "https://openai.com"),  # a site named "open..." keeps its name
        ("OpenTable.com", "https://opentable.com"),
        ("open new york times dot com", "https://newyorktimes.com"),
        ("go to the site example.com", "https://example.com"),
    ],
)
def test_other_dictated_addresses(said, link):
    intent = instant.match(said, platform="macos")
    assert intent is not None and (intent.kind, intent.text) == ("open", link)


@pytest.mark.parametrize(
    "said",
    [
        "Open play and.co",  # a misheard "2048": no guess, the planner reads it
        "Open play to 048.co",
        "Openly.com",
        "Openness",
        "go to settings",
        "go to mailto:x@example.com",
        "visit grandma",
    ],
)
def test_no_guessing_on_words_that_are_not_an_address(said):
    intent = instant.match(said, platform="macos", app="Google Chrome")
    assert intent is None or not (intent.kind == "open" and str(intent.text).startswith("https://")), said


def test_app_names_still_open_as_apps():
    for said, name in [("Open Gmail", "Gmail"), ("open notes", "notes"), ("Open Safari.", "Safari")]:
        intent = instant.match(said, platform="macos")
        assert (intent.kind, intent.text) == ("open", name)


def test_spoken_numbers():
    words = instant._number_words
    assert words("two thousand forty eight".split()) == "2048"
    assert words("twenty forty eight".split()) == "2048"
    assert words("nineteen eighty four".split()) == "1984"
    assert words("five hundred twelve".split()) == "512"
    assert words("forty eight".split()) == "48"
    assert words("play".split()) is None


def test_the_2048_call_outs_are_still_separate_presses():
    intent = instant.match("Left, down, left, up, left, down, right.", platform="macos")
    assert intent.kind == "press" and [s[0] for s in intent.steps] == [
        "left",
        "down",
        "left",
        "up",
        "left",
        "down",
        "right",
    ]


# ------------------------------------------------------------ model catalog
def test_parakeet_is_pinned_to_a_revision_that_still_has_its_files():
    # 36f28a2... answers 404 since the repo's history was rewritten (Dec 2026);
    # 676e7dfc holds the same four files (sizes and hashes unchanged).
    m = local_speech.MODELS["parakeet:v3"]
    assert m.revision == "676e7dfc730a954fba4463b3c03611ab513fa273"
    assert m.files["encoder-model.int8.onnx"][1] == 652183999


# ------------------------------------------------------------ Live (offline)
# The real Session and LiveAgent with the fake Live backend, utterances shaped
# as gemini-live-1 reports them (activity start, transcript, activity end).
def _live_helpers():
    import sys
    from pathlib import Path

    sys.path.insert(0, str(Path(__file__).parent))
    from test_outskill_live import _said, _session, _settle

    return _said, _session, _settle


def test_live_arrow_call_outs_press_at_the_end_of_speech():
    _said, _session, _ = _live_helpers()

    async def run():
        s = _session()
        await s.live_start()
        try:
            await _said(s.live, "Left, down, left, up.")
            assert s.job is not None  # started at the end of speech, before any model answer
            await asyncio.wait_for(asyncio.gather(s.job), 5)
            return s.describe(s.tasks.recent(1)[0])
        finally:
            await s.live_stop()

    d = asyncio.run(run())
    assert d["state"] == "done"
    assert d["notes"] == [
        "instant: press left (ok, simulated); press down (ok, simulated); "
        "press left (ok, simulated); press up (ok, simulated)"
    ]


def test_live_go_faster_while_acting_goes_to_the_model_and_stop_stops():
    from unittest.mock import AsyncMock

    from freefall.live.base import LiveEvent

    _said, _session, _settle = _live_helpers()

    async def run():
        s = _session()
        await s.live_start()
        a = s.live
        started, release = asyncio.Event(), asyncio.Event()

        async def slow_act(lines):
            started.set()
            await release.wait()
            return [f"{lines[0]} (ok)"]

        s.live_act = slow_act
        real_stop = s.stop
        s.stop = AsyncMock(side_effect=real_stop)
        try:
            await a._on_event(LiveEvent("tool_call", call_id="c1", name="act", args={"lines": ["press up"]}))
            await asyncio.wait_for(started.wait(), 2)
            await _said(a, "Go faster.")
            await _settle()
            after_faster = (s.stop.await_count, len(a.tasks), a.heard_stop)
            await _said(a, "Stop.")
            await _settle()
            return after_faster, s.stop.await_count, a.heard_stop
        finally:
            release.set()
            await s.live_stop()

    after_faster, stops, heard = asyncio.run(run())
    assert after_faster == (0, 1, False)  # "go faster" steers through the model: the act keeps running
    assert stops == 1 and heard  # "stop" stops at the end of the utterance, no model round trip


# ------------------------------------------------------------ model install
# A fake Hugging Face: each revision serves its own bytes, or 404. The models
# folder is a temp FREEFALL_MODELS_DIR (never the real one).
def _hub(monkeypatch, tmp_path, served, *, length_header=True):
    import hashlib

    import httpx

    good = {"config.json": b"c" * 131, "enc.onnx": b"e" * 4000}
    files = {n: (n, len(d), hashlib.sha256(d).hexdigest()) for n, d in good.items()}
    model = local_speech.LocalModel(
        "hub-test", "org/m", "pinned", files, "nemo-conformer-tdt", "int8", fallbacks=("older", "oldest")
    )
    monkeypatch.setitem(local_speech.MODELS, "parakeet:v3", model)
    monkeypatch.setattr(local_speech, "other_copies", lambda: [])
    monkeypatch.setenv("FREEFALL_MODELS_DIR", str(tmp_path / "models"))
    seen = []

    def handler(request):
        _, rev, name = request.url.path.rsplit("/", 2)
        seen.append(f"{rev}/{name}")
        body = served.get(rev, {}).get(name)
        if body is None:
            return httpx.Response(404)
        headers = {} if length_header else {"content-length": ""}
        return httpx.Response(200, content=body, headers=headers)

    return good, seen, httpx.Client(transport=httpx.MockTransport(handler))


def test_a_pinned_revision_that_is_gone_falls_back_to_an_older_one_with_the_same_bytes(monkeypatch, tmp_path):
    good, seen, http = _hub(monkeypatch, tmp_path, {"older": {"config.json": b"c" * 131, "enc.onnx": b"e" * 4000}})
    folder = local_speech.install("parakeet:v3", http=http)
    assert local_speech.installed("parakeet:v3")
    assert all((folder / n).read_bytes() == d for n, d in good.items())
    assert seen == ["pinned/config.json", "older/config.json", "pinned/enc.onnx", "older/enc.onnx"]


def test_a_replaced_file_is_skipped_by_its_size_and_never_accepted(monkeypatch, tmp_path):
    served = {
        "pinned": {"config.json": b"c" * 131, "enc.onnx": b"X" * 9000},  # replaced upstream: other size
        "older": {"enc.onnx": b"Y" * 4000},  # same size, other bytes: the hash refuses it
        "oldest": {"enc.onnx": b"e" * 4000},
    }
    good, seen, http = _hub(monkeypatch, tmp_path, served)
    folder = local_speech.install("parakeet:v3", http=http)
    assert (folder / "enc.onnx").read_bytes() == good["enc.onnx"]
    assert seen[-3:] == ["pinned/enc.onnx", "older/enc.onnx", "oldest/enc.onnx"]


def test_when_no_revision_has_the_files_the_error_says_so_in_plain_words(monkeypatch, tmp_path):
    _, _, http = _hub(monkeypatch, tmp_path, {})
    with pytest.raises(
        local_speech.LocalSpeechError, match="Hugging Face no longer has the checked files of parakeet:v3"
    ):
        local_speech.install("parakeet:v3", http=http)
    assert not local_speech.installed("parakeet:v3")
    assert not list(local_speech.model_dir("parakeet:v3").glob("*.part"))


def test_when_upstream_replaced_every_copy_the_error_says_so(monkeypatch, tmp_path):
    served = {"pinned": {"config.json": b"c" * 131, "enc.onnx": b"Z" * 4000}}
    _, _, http = _hub(monkeypatch, tmp_path, served, length_header=False)
    with pytest.raises(local_speech.LocalSpeechError, match="replaced the files of parakeet:v3"):
        local_speech.install("parakeet:v3", http=http)
    assert not local_speech.installed("parakeet:v3")


def test_the_real_catalog_lists_fallback_revisions_for_parakeet():
    m = local_speech.MODELS["parakeet:v3"]
    assert m.revisions[0] == m.revision and len(m.revisions) == 6 and len(set(m.revisions)) == 6
    assert all(len(r) == 40 for r in m.revisions)
