"""Outskill fix: Live mode bugs measured on 17 Dec 2026 (research/11, tools/live_probe).

1. the half-duplex model repeated the same click 0.6-0.75 s after its tool
   result (7/14 sessions): an identical action is not run again;
2. unquoted targets (`click @Rahul Verma`, 3/20 click lines) were "not a command";
3. full duplex (gemini-duplex:) sent no tool calls while its voice said it
   had acted: experimental unless opted in, and a claimed action that never
   ran gets an on-screen correction;
4. a spoken "stop" stopped the work only on full duplex.

Offline: fake backend, local session, no network.
"""

import asyncio
from io import BytesIO
from unittest.mock import AsyncMock

import pytest
from PIL import Image

from freefall.config import CWD_CONFIG_UNTRUSTED, Config
from freefall.live import FALLBACKS, LIVE_PROMPT, experimental
from freefall.live import agent as live_agent
from freefall.live.agent import (
    HEARD_STOP,
    REPEAT_GUARD_S,
    UNBACKED_CLAIM,
    LiveAgent,
    quote_bare_targets,
    same_action,
)
from freefall.live.base import LiveEvent
from freefall.live.gemini import GeminiLiveBackend
from freefall.server.session import Session
from freefall.types import Frame

FIXTURE = [
    dict(role="AXTextField", placeholder="Search", id="search-field", x=907, y=558, w=259, h=20),
    dict(role="AXButton", label="Search", id="search-button", x=1172, y=558, w=57, h=20),
    dict(role="AXButton", title="Jev result 1", id="result-1", x=907, y=612, w=90, h=16),
    dict(role="AXButton", title="Jev result 2", id="result-2", x=907, y=632, w=90, h=16),
    dict(role="AXButton", title="Rahul Verma", id="rahul", x=907, y=700, w=120, h=20),
]
RESULT_2 = "click 952 640"  # the centre of "Jev result 2"


def _jpeg(w=1280, h=831):
    buf = BytesIO()
    Image.new("RGB", (w, h), "black").save(buf, "JPEG")
    return buf.getvalue()


def _session(**cfg):
    s = Session(Config(provider="fake:scripted", decider="local", grounder="", live_provider="fake:fixture", **cfg))
    s.capabilities = {"ax.query"}
    s.ring.push(Frame(_jpeg(), 1280, 831, s.clock.now()))

    async def ax_query():
        return FIXTURE

    s.ax_query = ax_query
    return s


async def _live(status=lambda line: f"{line} (ok)"):
    """A started Live session whose act lines are recorded, not sent."""
    s = _session()
    await s.live_start()
    ran: list[str] = []

    async def live_act(lines):
        ran.append(lines[0])
        return [status(lines[0])]

    s.live_act = live_act
    return s, s.live, ran


async def _settle(n=20):
    for _ in range(n):
        await asyncio.sleep(0.005)


# ---- 1. the repeat guard -----------------------------------------------------


def test_the_same_click_sent_again_before_the_screen_changed_runs_once():
    async def run():
        s, a, ran = await _live()
        try:
            first = await a.tool_act(['click @"second result"'])
            second = await a.tool_act(['click @"second result"'])
            return first, second, ran, a.repeats_skipped
        finally:
            await s.live_stop()

    first, second, ran, skipped = asyncio.run(run())
    assert ran == [RESULT_2] and skipped == 1
    assert first["ok"] and first["done"] == [f"{RESULT_2} (ok)"]
    # ok: the action did run, so the model has nothing to retry.
    assert second["ok"] and "not run again" in second["done"][0]


def test_another_name_for_the_same_element_is_the_same_click():
    # Probe: `click @"Priya Sharma (Marketing) Claude subscription renewal"`, then
    # 0.75 s later `... renewal: approval needed`: one row, two descriptions.
    async def run():
        s, a, ran = await _live()
        try:
            await a.tool_act(['click @"Jev result 2"'])
            await a.tool_act(['click @"second result"'])
            return ran
        finally:
            await s.live_stop()

    assert asyncio.run(run()) == [RESULT_2]


def test_the_user_talking_again_lifts_the_guard():
    # "left ... left" in 2048: the user asked twice, so it runs twice.
    async def run():
        s, a, ran = await _live()
        try:
            await a.tool_act(["press left"])
            await a._on_event(LiveEvent("activity", active=True))
            await a._on_event(LiveEvent("activity", active=False))
            await a.tool_act(["press left"])
            return ran
        finally:
            await s.live_stop()

    assert asyncio.run(run()) == ["press left", "press left"]


def test_the_same_action_runs_again_once_the_guard_has_passed(monkeypatch):
    monkeypatch.setattr(live_agent, "REPEAT_GUARD_S", 0.05)

    async def run():
        s, a, ran = await _live()
        try:
            await a.tool_act(["press left"])
            await asyncio.sleep(0.1)
            await a.tool_act(["press left"])
            return ran
        finally:
            await s.live_stop()

    assert asyncio.run(run()) == ["press left", "press left"]
    assert REPEAT_GUARD_S == 1.5


def test_repeats_inside_one_call_and_different_actions_always_run():
    async def run():
        s, a, ran = await _live()
        try:
            both = await a.tool_act(["press left", "press left"])
            other = await a.tool_act(["press down"])
            return both, other, ran
        finally:
            await s.live_stop()

    both, other, ran = asyncio.run(run())
    assert both["ok"] and other["ok"]
    assert ran == ["press left", "press left", "press down"]


def test_a_repeated_batch_skips_only_what_already_ran():
    async def run():
        s, a, ran = await _live()
        try:
            await a.tool_act(['click @"search field"', 'type "Jev"'])
            again = await a.tool_act(['click @"search field"', "wait 100", 'type "Jev"', "press enter"])
            return again, ran
        finally:
            await s.live_stop()

    again, ran = asyncio.run(run())
    assert ran == ["click 1036 568", 'type "Jev"', "wait 100", "press enter"]
    assert again["ok"] and [("not run again" in d) for d in again["done"]] == [True, False, True, False]


def test_an_action_that_did_not_run_may_be_sent_again():
    calls = []

    def status(line):
        calls.append(line)
        return f"{line} (denied: risk 1.00 (not confirmed))" if len(calls) == 1 else f"{line} (ok)"

    async def run():
        s, a, ran = await _live(status)
        try:
            first = await a.tool_act(["press enter"])
            second = await a.tool_act(["press enter"])
            return first, second, ran
        finally:
            await s.live_stop()

    first, second, ran = asyncio.run(run())
    assert not first["ok"] and second["ok"] and ran == ["press enter", "press enter"]


def test_the_models_echo_through_the_tool_call_path_is_answered_not_run():
    # The probe's pattern: two act calls with the same click, the second sent
    # right after the first was answered.
    async def run():
        s, a, ran = await _live()
        try:
            for cid in ("c1", "c2"):
                ev = LiveEvent("tool_call", call_id=cid, name="act", args={"lines": ["click @Rahul Verma"]})
                await a._on_event(ev)
                await asyncio.gather(*list(a.tasks))
            return a.backend.results, ran
        finally:
            await s.live_stop()

    results, ran = asyncio.run(run())
    assert ran == ["click 967 710"]
    assert [r["ok"] for _, r in results if "done" in r] == [True, True]
    assert "not run again" in results[-1][1]["done"][0]


def test_same_action_compares_targets_and_points():
    from freefall.commands import parse_line

    def act(line, names=()):
        return parse_line(line, width=1280, height=831), tuple(names)

    assert same_action(act("click 100 100", ["row"]), act("click 140 100", ["row"]))  # one name, regrounded
    assert same_action(act("click 100 100"), act("click 110 106"))
    assert not same_action(act("click 100 100"), act("click 140 100"))
    assert not same_action(act("click 100 100"), act("click 100 100 right"))
    assert not same_action(act('type "a"'), act('type "b"'))
    assert not same_action(act("press left"), act("press right"))


# ---- 2. targets without quotes -----------------------------------------------


@pytest.mark.parametrize(
    ("line", "expected"),
    [
        ("click @Rahul Verma", 'click @"Rahul Verma"'),
        ("click @Rahul Verma.", 'click @"Rahul Verma"'),
        ("click @Priya's renewal email", 'click @"Priya\'s renewal email"'),
        ("double @Inbox", 'double @"Inbox"'),
        ("move @Search button", 'move @"Search button"'),
        ("scroll @message list 0 5", 'scroll @"message list" 0 5'),
        ("drag @search field @Search button", 'drag @"search field" @"Search button"'),
        ('drag @"search field" @Search button', 'drag @"search field" @"Search button"'),
        ('point @Send button "Press here"', 'point @"Send button" "Press here"'),
        # Already quoted, refs, and text: unchanged.
        ('click @"Rahul Verma"', 'click @"Rahul Verma"'),
        ("click @'Rahul Verma'", "click @'Rahul Verma'"),
        ("click @t1", "click @t1"),
        ('type "mail bob @Rahul now"', 'type "mail bob @Rahul now"'),
        ('point "see @Rahul"', 'point "see @Rahul"'),
        ("press enter", "press enter"),
        ("click 10 20", "click 10 20"),
    ],
)
def test_bare_targets_are_quoted_when_they_read_one_way(line, expected):
    assert quote_bare_targets(line) == (expected, None)


@pytest.mark.parametrize("line", ["click @Save as draft right", "click @Archive x2", "click @", 'click @Say "hi'])
def test_a_bare_target_that_reads_two_ways_asks_for_quotes(line):
    out, err = quote_bare_targets(line)
    assert out == line and err and "quotes" in err


def test_unquoted_click_targets_now_run():
    async def run():
        s, a, ran = await _live()
        try:
            resolved = await a._resolve_line("click @Jev result 2")
            ok = await a.tool_act(["click @Rahul Verma"])
            unclear = await a.tool_act(["click @Search right"])
            return resolved, ok, unclear, ran
        finally:
            await s.live_stop()

    resolved, ok, unclear, ran = asyncio.run(run())
    assert resolved == (RESULT_2, None)
    assert ok["ok"] and ran == ["click 967 710"]  # "not a command" before the fix
    assert not unclear["ok"] and "quotes" in unclear["error"] and len(ran) == 1


# ---- 3. full duplex is experimental; claimed actions that never ran ----------


def test_full_duplex_is_marked_experimental():
    assert experimental("gemini-duplex:gemini-live-duplex-1")
    assert experimental("gemini-duplex:gemini-live-1")  # the same protocol: no tool calls either
    assert experimental("gemini-live:gemini-live-1") is None
    assert experimental(None) is None
    assert Config().live_experimental is False
    assert "live_experimental" in CWD_CONFIG_UNTRUSTED


def test_live_start_skips_full_duplex_unless_the_config_opts_in(monkeypatch, capsys):
    monkeypatch.setitem(FALLBACKS, ("interactions", "gemini-live-duplex-1"), ("fake:fixture",))
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    monkeypatch.delenv("GOOGLE_API_KEY", raising=False)

    async def run(**cfg):
        s = _session(**cfg)
        s.owner = True
        s.emit = AsyncMock()
        try:
            await s.live_start("gemini-duplex:gemini-live-duplex-1")
            said = [c.kwargs["text"] for c in s.emit.await_args_list if c.args == ("say",)]
            return s.live.backend.name, said
        finally:
            await s.close()

    name, said = asyncio.run(run())
    assert name == "fake:fixture"
    assert said and "experimental" in said[0] and "fake:fixture" in said[0]
    err = capsys.readouterr().err
    assert "skipped" in err and "Live startup failed (gemini-duplex" not in err  # never tried

    # Opted in: duplex is tried first (here it has no key, so the fallback runs).
    name, said = asyncio.run(run(live_experimental=True))
    assert name == "fake:fixture" and not said
    assert "Live startup failed (gemini-duplex:gemini-live-duplex-1)" in capsys.readouterr().err


def test_full_duplex_without_a_fallback_is_refused_with_the_reason(monkeypatch):
    monkeypatch.setitem(FALLBACKS, ("interactions", "gemini-live-duplex-1"), ())

    async def run():
        s = _session()
        s.owner = True
        s.emit = AsyncMock()
        try:
            with pytest.raises(ValueError):
                await s.live_start("gemini-duplex:gemini-live-duplex-1")
            return s.live, s.emit.await_args
        finally:
            await s.close()

    live, off = asyncio.run(run())
    assert live is None and off.args == ("live.state",) and off.kwargs["on"] is False
    assert "experimental" in off.kwargs["error"] and "live_experimental" in off.kwargs["error"]


def test_the_prompt_says_to_claim_only_actions_that_ran():
    assert "Only say you did something" in LIVE_PROMPT and "not run again" in LIVE_PROMPT


def _says(s):
    return [c.kwargs["text"] for c in s.emit.await_args_list if c.args == ("say",)]


def test_a_claimed_action_that_never_ran_gets_a_correction_on_screen(monkeypatch):
    monkeypatch.setattr(live_agent, "CLAIM_GRACE_S", 0.01)

    async def run(reply):
        s, a, _ = await _live()
        s.emit = AsyncMock()
        try:
            await a._on_event(LiveEvent("activity", active=True))
            await a._on_event(LiveEvent("transcript_out", text=reply))
            await a._on_event(LiveEvent("turn_complete"))
            await _settle()
            return _says(s), a.unbacked_claims
        finally:
            await s.live_stop()

    assert asyncio.run(run("I just pressed left for you, the tiles moved.")) == ([UNBACKED_CLAIM], 1)
    assert asyncio.run(run("Left is pressed.")) == ([UNBACKED_CLAIM], 1)
    # A promise is not a claim.
    assert asyncio.run(run("I'll hit the left arrow as soon as it's ready.")) == ([], 0)


def test_a_claim_backed_by_an_act_or_overtaken_by_the_user_is_left_alone(monkeypatch):
    monkeypatch.setattr(live_agent, "CLAIM_GRACE_S", 0.05)

    async def run(between):
        s, a, _ = await _live()
        s.emit = AsyncMock()
        try:
            await a._on_event(LiveEvent("activity", active=True))
            await a._on_event(LiveEvent("transcript_out", text="I pressed left."))
            await a._on_event(LiveEvent("turn_complete"))
            await between(a)
            await asyncio.sleep(0.1)
            return _says(s)
        finally:
            await s.live_stop()

    async def acted(a):
        await a.tool_act(["press left"])

    async def talked(a):
        await a._on_event(LiveEvent("activity", active=True))

    assert asyncio.run(run(acted)) == []
    assert asyncio.run(run(talked)) == []


def test_a_reply_that_recounts_a_recent_action_is_left_alone(monkeypatch):
    # "What did you just do?" "I clicked the second result.": the click ran
    # before this request, seconds ago.
    monkeypatch.setattr(live_agent, "CLAIM_GRACE_S", 0.01)

    async def run():
        s, a, _ = await _live()
        s.emit = AsyncMock()
        try:
            await a.tool_act(['click @"second result"'])
            await a._on_event(LiveEvent("activity", active=True))
            await a._on_event(LiveEvent("transcript_out", text="I clicked the second result."))
            await a._on_event(LiveEvent("turn_complete"))
            await _settle()
            return _says(s)
        finally:
            await s.live_stop()

    assert asyncio.run(run()) == []


# ---- 4. a spoken "stop" on half duplex ---------------------------------------


async def _stop_session():
    """A half-duplex Live session with a delegated job and a slow act running."""
    s, a, ran = await _live()
    started, release = asyncio.Event(), asyncio.Event()

    async def slow_act(lines):
        ran.append(lines[0])
        started.set()
        await release.wait()
        return [f"{lines[0]} (ok)"]

    s.live_act = slow_act
    real_stop = s.stop
    s.stop = AsyncMock(side_effect=real_stop)
    await a._on_event(LiveEvent("tool_call", call_id="c1", name="act", args={"lines": ["press tab"]}))
    await asyncio.wait_for(started.wait(), 2)
    # A job started while the act holds the turn: it stands for a delegated
    # planner job (or any session job) that a stop must cancel too.
    job = asyncio.create_task(asyncio.Event().wait())
    s.job = job
    return s, a, ran, job, release


def test_spoken_stop_on_half_duplex_stops_at_the_end_of_the_utterance():
    async def run():
        s, a, ran, job, release = await _stop_session()
        try:
            assert a.duplex is False
            # gemini-live-1: the transcript, then the end of speech (no final flag).
            await a._on_event(LiveEvent("activity", active=True))
            await a._on_event(LiveEvent("transcript_in", text="Stop."))
            await a._on_event(LiveEvent("activity", active=False))
            await _settle()
            s.stop.assert_awaited_once()  # Session.stop: the stop Esc twice runs
            assert job.cancelled() and not a.tasks and s.current is None
            assert s.live is a  # Live keeps listening
            stopped = [r for _, r in a.backend.results if r.get("error") == "stopped by the user"]
            # The model's answer to "stop" is refused until the user talks again.
            await a._on_event(LiveEvent("tool_call", call_id="late", name="act", args={"lines": ["press enter"]}))
            refused = a.backend.results[-1][1]
            await a._on_event(LiveEvent("activity", active=True))
            await a._on_event(LiveEvent("tool_call", call_id="c2", name="act", args={"lines": ["press space"]}))
            release.set()
            await asyncio.gather(*list(a.tasks))
            return stopped, refused, ran
        finally:
            release.set()
            await s.live_stop()

    stopped, refused, ran = asyncio.run(run())
    assert stopped
    assert refused == {"ok": False, "error": HEARD_STOP}
    assert ran == ["press tab", "press space"]


def test_spoken_stop_from_real_gemini_live_messages():
    """The message shapes gemini-live-1 sent for a spoken "stop" (raw probe,
    17 Dec 2026): ACTIVITY_START, inputTranscription "stop", ACTIVITY_END."""

    class Stub:
        def __init__(self, msgs):
            self.msgs = list(msgs)

        async def recv_message(self):
            if not self.msgs:
                from freefall.providers.base import ProviderError

                raise ProviderError("closed")
            return self.msgs.pop(0)

    b = GeminiLiveBackend(api_key="k")
    b.session = Stub(
        [
            {"voiceActivity": {"type": "ACTIVITY_START", "audioOffset": "3.960s"}},
            {"serverContent": {"inputTranscription": {"text": "stop"}}},
            {"voiceActivity": {"type": "ACTIVITY_END", "audioOffset": "4.720s"}},
            {"serverContent": {"outputTranscription": {"text": "Got it, stopping."}}},
        ]
    )

    async def run():
        s, a, ran, job, release = await _stop_session()
        try:
            async for ev in b.events():
                await a._on_event(ev)
            return s.stop.await_count, job.cancelled(), a.heard_stop, a.agent_text
        finally:
            release.set()
            await s.live_stop()

    stops, cancelled, heard, agent_text = asyncio.run(run())
    assert stops == 1 and cancelled and heard
    assert agent_text == ""  # its reply to the stop is not shown as new work


def test_a_request_that_starts_with_stop_is_not_a_stop_on_half_duplex():
    async def run():
        s, a, ran, job, release = await _stop_session()
        try:
            await a._on_event(LiveEvent("activity", active=True))
            await a._on_event(LiveEvent("transcript_in", text="Stop the timer"))
            await a._on_event(LiveEvent("activity", active=False))
            await _settle()
            return s.stop.await_count, job.cancelled(), a.heard_stop
        finally:
            release.set()
            await s.live_stop()

    assert asyncio.run(run()) == (0, False, False)


def test_a_final_transcript_after_the_end_of_speech_stops_once():
    # OpenAI Realtime: speech_stopped first, then the final transcript.
    async def run():
        s, a, ran, job, release = await _stop_session()
        try:
            await a._on_event(LiveEvent("activity", active=True))
            await a._on_event(LiveEvent("activity", active=False))
            await a._on_event(LiveEvent("transcript_in", text="stop", final=True))
            await a._on_event(LiveEvent("transcript_in", text="stop", final=True))
            await _settle()
            return s.stop.await_count, job.cancelled()
        finally:
            release.set()
            await s.live_stop()

    assert asyncio.run(run()) == (1, True)


def test_live_agent_is_still_importable_for_other_callers():
    assert LiveAgent.repeats_skipped == 0 and LiveAgent.last_ran is None


# ---- 5. instant commands on the user's own words -----------------------------


async def _said(a, text):
    """One utterance as gemini-live-1 reports it: start, transcript, end."""
    await a._on_event(LiveEvent("activity", active=True))
    await a._on_event(LiveEvent("transcript_in", text=text))
    await a._on_event(LiveEvent("activity", active=False))


async def _model_act(a, cid, lines):
    await a._on_event(LiveEvent("tool_call", call_id=cid, name="act", args={"lines": lines}))
    await asyncio.gather(*list(a.tasks))
    return a.backend.results[-1][1]


def test_a_whole_instant_command_runs_at_the_end_of_speech_and_the_models_act_is_answered():
    async def run():
        s = _session()
        await s.live_start()
        a = s.live
        try:
            await _said(a, "Press left.")
            job = s.job
            assert a._instant is not None and job is not None
            await asyncio.wait_for(asyncio.gather(job), 5)
            title = s.describe(s.tasks.recent(1)[0])
            ran = []

            async def live_act(lines):
                ran.append(lines[0])
                return [f"{lines[0]} (ok)"]

            s.live_act = live_act
            echo = await _model_act(a, "c1", ["press left"])  # the model's answer ~0.3 s later
            other = await _model_act(a, "c2", ['click @"second result"'])  # another kind of action runs
            await _said(a, "Can you check the score?")  # not an instant command: the model acts
            again = await _model_act(a, "c3", ["press left"])
            return title, echo, other, again, ran
        finally:
            await s.live_stop()

    title, echo, other, again, ran = asyncio.run(run())
    assert title["title"] == "Press left." and title["state"] == "done", title
    assert any("press left" in n for n in title.get("notes", [])), title
    assert echo["ok"] and echo["done"] == [] and "already done" in echo["note"]
    assert other["ok"] and again["ok"]
    assert ran == [RESULT_2, "press left"]  # the echo never ran a second press


def test_a_reply_about_an_instant_command_that_ran_is_no_unbacked_claim(monkeypatch):
    monkeypatch.setattr(live_agent, "CLAIM_GRACE_S", 0.01)

    async def run():
        s = _session()
        await s.live_start()
        a = s.live
        s.emit = AsyncMock()
        try:
            await _said(a, "Press left.")
            await asyncio.gather(s.job)
            await a._on_event(LiveEvent("transcript_out", text="Left is pressed."))
            await a._on_event(LiveEvent("turn_complete"))
            await _settle()
            return _says(s)
        finally:
            await s.live_stop()

    assert asyncio.run(run()) == []


@pytest.mark.parametrize(
    "text",
    [
        "Open Priya's email.",  # on screen, not an app: left to the model
        "click",  # needs a pointer Live does not have
        "Type hello world.",
        "Open the email from Priya about the renewal",  # not an instant command at all
    ],
)
def test_live_leaves_other_utterances_to_the_model(text):
    async def run():
        s = _session()
        await s.live_start()
        try:
            await _said(s.live, text)
            return s.live._instant, s.job
        finally:
            await s.live_stop()

    assert asyncio.run(run()) == (None, None)


def test_no_live_instant_command_while_the_turn_is_taken_or_in_guide_mode():
    async def run():
        s = _session()
        await s.live_start()
        try:
            s.acting = True  # a Live act batch holds the turn
            busy = s.live_instant("scroll down")
            s.acting = False
            s.modes, s.mode = {"dry-run", "guide"}, "guide"
            guide = s.live_instant("scroll down")
            s.mode = "dry-run"
            ok = s.live_instant("scroll down")
            await asyncio.gather(ok[1])
            return busy, guide, ok
        finally:
            await s.live_stop()

    busy, guide, ok = asyncio.run(run())
    assert busy is None and guide is None
    assert ok is not None and ok[2] == "scroll"


def test_a_failed_instant_command_lets_the_models_act_run():
    async def run():
        s = _session()
        await s.live_start()
        a = s.live
        try:
            await _said(a, "scroll down")
            await asyncio.gather(s.job)
            s.stopped.add(a._instant[1])  # as run_instant does when the gate denied it
            ran = []

            async def live_act(lines):
                ran.append(lines[0])
                return [f"{lines[0]} (ok)"]

            s.live_act = live_act
            out = await _model_act(a, "c1", ['scroll @"second result" 0 5'])
            return out, ran
        finally:
            await s.live_stop()

    out, ran = asyncio.run(run())
    assert out["ok"] and ran == ["scroll 952 640 0 5"]


def test_an_act_of_another_kind_waits_for_the_instant_command_instead_of_finding_the_turn_busy():
    async def run():
        s = _session()
        await s.live_start()
        a = s.live
        release = asyncio.Event()

        async def slow_instant(t, intent, decider=None):
            await release.wait()
            s.tasks.done(t.id)
            s.current = None

        s.run_instant = slow_instant
        ran = []

        async def live_act(lines):
            ran.append(lines[0])
            return [f"{lines[0]} (ok)"]

        s.live_act = live_act
        try:
            await _said(a, "scroll down")
            await a._on_event(
                LiveEvent("tool_call", call_id="c1", name="act", args={"lines": ['click @"second result"']})
            )
            await _settle()
            waiting = list(ran)
            release.set()
            await asyncio.gather(*list(a.tasks))
            return waiting, a.backend.results[-1][1], ran
        finally:
            release.set()
            await s.live_stop()

    waiting, out, ran = asyncio.run(run())
    assert waiting == [] and out["ok"] and ran == [RESULT_2]
