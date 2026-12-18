"""Outskill fixes (18 Dec 2026) for the release, brain side.

- Long jobs: a Drive task may run 60 turns and 600 s (was 10 and 120 s); the
  repeat detector stays the brake; other modes keep 6 turns and 120 s.
- Updates off in this fork: the update check never asks the official
  releases, and says where new versions come from.
- The free NVIDIA default is Nemotron 3.5 Super VL 120B (Bolt stays selectable).
- The app's Speed setting reaches the brain: Fast waits 0.6 s after a click.
"""

from __future__ import annotations

import asyncio
import json

import pytest

from freefall import first_model, update
from freefall.cli import main
from freefall.config import (
    DEFAULT_MAX_SECONDS,
    DEFAULT_MAX_TURNS,
    DRIVE_MAX_SECONDS,
    DRIVE_MAX_TURNS,
    Config,
    load_config,
)
from freefall.providers.fake import FakeProvider
from freefall.server.session import FAST_SETTLE_S, Session, settle_for
from freefall.types import Frame

from test_brain import _live

# ------------------------------------------------------------- long jobs


def test_drive_gets_sixty_turns_and_ten_minutes_other_modes_keep_the_old_limits():
    cfg = Config()
    assert (DRIVE_MAX_TURNS, DRIVE_MAX_SECONDS) == (60, 600.0)
    assert (DEFAULT_MAX_TURNS, DEFAULT_MAX_SECONDS) == (6, 120.0)
    assert cfg.turns_for("drive") == 60 and cfg.seconds_for("drive") == 600.0
    for mode in ("dry-run", "background", "guide"):
        assert cfg.turns_for(mode) == 6 and cfg.seconds_for(mode) == 120.0


@pytest.mark.parametrize("seconds", [5.0, 30.0, 300.0, 900.0])
def test_the_users_own_time_limit_wins_in_every_mode(seconds):
    cfg = Config(max_seconds=seconds)
    for mode in ("drive", "dry-run", "background", "guide"):
        assert cfg.seconds_for(mode) == seconds


def test_a_time_limit_named_in_the_config_file_or_env_wins_even_at_the_old_default(tmp_path, monkeypatch):
    toml = tmp_path / "t.toml"
    toml.write_text("max_seconds = 120\n", encoding="utf-8")
    assert load_config(toml).seconds_for("drive") == 120.0
    monkeypatch.setenv("FREEFALL_MAX_SECONDS", "45")
    assert load_config(toml).seconds_for("drive") == 45.0
    plain = tmp_path / "plain.toml"
    plain.write_text("", encoding="utf-8")
    monkeypatch.delenv("FREEFALL_MAX_SECONDS")
    assert load_config(plain).seconds_for("drive") == 600.0


def _session(mode, **cfg):
    s = Session(Config(provider="fake", decider="fake", **cfg))
    s.local = False
    s.mode, s.consent, s.modes = mode, True, {"dry-run", "background", "drive"}
    s.ring.push(Frame(b"test", 80, 60, 0))
    return s


@pytest.mark.parametrize(
    "mode, cfg, turns, seconds",
    [
        ("drive", {}, 60, 600.0),
        ("background", {}, 6, 120.0),
        ("dry-run", {}, 6, 120.0),
        ("drive", {"max_seconds": 90.0, "max_turns": 8}, 8, 90.0),
    ],
)
def test_the_app_session_gives_the_brain_the_modes_limits(mode, cfg, turns, seconds):
    async def run():
        s = _session(mode, **cfg)
        try:
            b = s.brain(model=FakeProvider(script='done "x"\n'))
            return b.cfg.max_turns, b.cfg.max_seconds
        finally:
            await s.close()

    assert asyncio.run(run()) == (turns, seconds)


def test_the_session_time_limit_is_the_modes(monkeypatch):
    """plan() times a Drive task out after 600 s, not 120 s."""
    seen = []
    real = asyncio.timeout

    def spy(delay):
        seen.append(delay)
        return real(0)  # end at once; only the limit asked for matters

    async def run(mode):
        s = _session(mode)
        s.emit = _noop
        task = s.tasks.add("long job", activate=True)
        s.current = task.id

        async def wait_forever(_):
            await asyncio.Event().wait()

        try:
            await s.plan(type("B", (), {"run": staticmethod(wait_forever)})(), task)
        finally:
            await s.close()

    monkeypatch.setattr("freefall.server.session.asyncio.timeout", spy)
    asyncio.run(run("drive"))
    asyncio.run(run("background"))
    assert seen[0] == 600.0 and seen[-1] == 120.0


async def _noop(*_a, **_k):
    return None


def test_the_repeat_detector_still_stops_a_sixty_turn_run_at_turn_three():
    brain, provider, backend, _ = _live("click 746 519\n", max_turns=DRIVE_MAX_TURNS)
    result = asyncio.run(brain.run("open the video"))
    assert result.status == "stuck" and result.turns == 3 and len(provider.calls) == 3


# ------------------------------------------------------- updates are off


def test_the_update_check_asks_nothing_and_says_where_updates_come_from(monkeypatch):
    monkeypatch.delenv(update.TEST_FEED_ENV, raising=False)
    calls = []
    monkeypatch.setattr(update.http.client.HTTPSConnection, "connect", lambda self: calls.append(1))
    monkeypatch.setattr(update.http.client.HTTPConnection, "connect", lambda self: calls.append(1))
    assert not update.UPDATES_ENABLED and not update.updates_enabled({})
    out = update.check("0.2.0", "macos-arm64")
    assert out["status"] == "no_key" and out["disabled"] is True
    assert "Outskill GitHub repo" in out["message"] and out["releases_url"] == ""
    with pytest.raises(update.UpdateError, match="Outskill GitHub repo"):
        update.download("0.2.0", "/nonexistent-dir", "macos-arm64")
    assert calls == []


def test_the_cli_update_check_answers_without_a_request(monkeypatch, capsys):
    monkeypatch.delenv(update.TEST_FEED_ENV, raising=False)
    monkeypatch.setattr(update, "fetch", lambda *a, **k: pytest.fail("no request in this fork"))
    assert main(["update", "check", "--json", "--current", "0.2.0", "--platform", "macos-arm64"]) == 0
    out = json.loads(capsys.readouterr().out)
    assert out["status"] == "no_key" and "official Freefall" in out["message"]
    assert main(["update", "download", "--json", "--current", "0.2.0", "--to", "x"]) == 1
    err = json.loads(capsys.readouterr().out)
    assert err["status"] == "error" and err["releases_url"] == "", "never the official releases page"


def test_the_loopback_test_feed_still_runs_the_code_path():
    assert update.updates_enabled({update.TEST_FEED_ENV: "http://127.0.0.1:4000"})


# ---------------------------------------------------- free NVIDIA default


def test_an_nvidia_key_alone_starts_on_super_vl_120b():
    assert ("nvidia", "nvidia/nemotron-3.5-super-vl-120b-a12b") in first_model.STATIC_DEFAULTS
    assert first_model.default_model("nvidia") == "nvidia/nemotron-3.5-super-vl-120b-a12b"
    has = lambda v: v == "nvidia"  # noqa: E731
    pick = first_model.pick(has, lambda: False, lambda: [])
    assert pick == "nvidia:nvidia/nemotron-3.5-super-vl-120b-a12b"
    # Bolt is still a valid choice by name.
    from freefall.providers import get_provider

    assert get_provider("nvidia:nvidia/nemotron-3.5-bolt-e4b", Config()) is not None


# ------------------------------------------------------------ Speed setting


def test_fast_waits_at_most_point_six_seconds_after_a_click():
    assert FAST_SETTLE_S == 0.6
    assert settle_for(1.5, "fast") == 0.6 and settle_for(0.3, "fast") == 0.3
    assert settle_for(1.5, "normal") == 1.5 and settle_for(1.5, "careful") == 1.5


@pytest.mark.parametrize("speed, wait", [(None, 1.5), ("normal", 1.5), ("careful", 1.5), ("fast", 0.6)])
def test_the_apps_speed_reaches_the_brain(speed, wait):
    async def go():
        s = _session("dry-run")
        s.emit = _noop
        try:
            extra = {} if speed is None else {"speed": speed}
            await s.create({"modes": ["dry-run"], "mode": "dry-run", **extra})
            return s.brain(model=FakeProvider(script='done "x"\n')).cfg.app_response_timeout_s
        finally:
            await s.close()

    assert asyncio.run(go()) == wait


def test_an_unknown_speed_is_refused():
    async def go():
        s = _session("dry-run")
        s.emit = _noop
        try:
            await s.create({"modes": ["dry-run"], "mode": "dry-run", "speed": "warp"})
        finally:
            await s.close()

    with pytest.raises(ValueError, match="invalid speed"):
        asyncio.run(go())


def test_the_protocol_spec_lists_speed():
    from pathlib import Path

    spec = json.loads((Path(__file__).parents[1] / "protocol" / "freefall-protocol.v1.json").read_text())
    assert spec["$defs"]["SessionCreate"]["properties"]["speed"]["enum"] == ["careful", "normal", "fast"]
