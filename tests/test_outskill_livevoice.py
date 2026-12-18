"""Outskill fix (18 Dec 2026): Live voice should feel like Skydive. The user
saw it "stop in the middle of the task or drift away from what you are
saying". Causes found and fixed (tools/livevoice_results.md):

1. the server's barge-in (START_OF_ACTIVITY_INTERRUPTS) cancelled running
   tool calls on any sound it heard as speech: Gemini half duplex now uses
   NO_INTERRUPTION, the agent's voice is cut locally, and its own voice coming
   back through the mic is sent as silence (echo gate);
2. gemini-live-1 ends its turn with the tool call and nothing starts the next
   step: after an act ran, a note with the new screen and the user's request
   asks for the next step (the continue chain), within limits;
3. corrections: the latest words win (a running batch drops the old plan's
   remaining lines; the note quotes the latest words; a delegated planner job
   gets the user's own words);
4. honesty: nothing is claimed for lines that did not run.

Offline: fake backend, local session, no network.
"""

import asyncio
from io import BytesIO

import pytest
from PIL import Image

from freefall.config import Config
from freefall.live import LIVE_PROMPT, TOOLS
from freefall.live import agent as live_agent
from freefall.live.agent import ACT_NEXT, utterance_kind
from freefall.live.base import LiveEvent
from freefall.live.gemini import GeminiLiveBackend, create
from freefall.providers.gemini_live import build_setup_message
from freefall.server.session import Session
from freefall.types import Frame

FIXTURE = [
    dict(role="AXTextField", placeholder="Search", id="search-field", x=907, y=558, w=259, h=20),
    dict(role="AXButton", title="Jev result 1", id="result-1", x=907, y=612, w=90, h=16),
    dict(role="AXButton", title="Jev result 2", id="result-2", x=907, y=632, w=90, h=16),
    dict(role="AXButton", title="Rahul Verma", id="rahul", x=907, y=700, w=120, h=20),
]


def _jpeg(color="black", w=1280, h=831):
    buf = BytesIO()
    Image.new("RGB", (w, h), color).save(buf, "JPEG")
    return buf.getvalue()


@pytest.fixture(autouse=True)
def fast(monkeypatch):
    monkeypatch.setattr(live_agent, "CONTINUE_QUIET_S", 0.05)
    monkeypatch.setattr(live_agent, "CONTINUE_FRAME_WAIT_S", 0.6)


async def _live(status=lambda line: f"{line} (ok)", speak=False, act_delay=0.0):
    """A started Live session (fake backend) whose act lines are recorded, not
    sent; the notes the agent sends the model and what it shows are recorded."""
    s = Session(Config(provider="fake:scripted", decider="local", grounder="", live_provider="fake:fixture"))
    s.capabilities = {"ax.query"}
    s.ring.push(Frame(_jpeg(), 1280, 831, s.clock.now()))

    async def ax_query():
        return FIXTURE

    s.ax_query = ax_query
    await s.live_start(speak=speak)
    a = s.live
    ran, notes, shown = [], [], []

    async def live_act(lines):
        ran.append(lines[0])
        if act_delay:
            await asyncio.sleep(act_delay)
        return [status(lines[0])]

    async def send_text(text):
        notes.append(text)

    emit = s.emit

    async def record(kind, **data):
        shown.append((kind, data))
        await emit(kind, **data)

    s.live_act = live_act
    s.emit = record
    a.backend.send_text = send_text
    return s, a, ran, notes, shown


async def _say(a, text):
    """One user utterance, as Gemini half duplex reports it."""
    await a._on_event(LiveEvent("activity", active=True))
    await a._on_event(LiveEvent("transcript_in", text=text))
    await a._on_event(LiveEvent("activity", active=False))


async def _call(a, cid, lines, name="act"):
    await a._on_event(LiveEvent("tool_call", call_id=cid, name=name, args={"lines": lines}))
    task = a._tool_tasks.get(cid)
    if task is not None:
        await task


async def _new_screen(s, color):
    await asyncio.sleep(0.15)  # captured after the action settled
    s.ring.push(Frame(_jpeg(color), 1280, 831, s.clock.now()))


async def _until(pred, timeout=3.0):
    for _ in range(int(timeout / 0.02)):
        if pred():
            return True
        await asyncio.sleep(0.02)
    return pred()


# ---- 1. no server barge-in on half duplex ------------------------------------


def test_gemini_half_duplex_no_longer_lets_any_sound_cancel_its_actions(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "test-key")
    b = create("gemini-live-1", Config())
    setup = build_setup_message(b.model, b.config, tools=TOOLS)["setup"]
    assert setup["realtimeInputConfig"]["activityHandling"] == "NO_INTERRUPTION"
    old = create("gemini-live-1", Config(live_barge_in=True))
    assert old.config.activity_handling == "START_OF_ACTIVITY_INTERRUPTS"
    assert GeminiLiveBackend("gemini-live-1", api_key="k").config.activity_handling == "NO_INTERRUPTION"


def test_the_user_talking_over_the_voice_cuts_the_voice_and_keeps_the_action():
    async def run():
        s, a, ran, notes, shown = await _live(speak=True, act_delay=0.3)
        media = []

        async def emit_media(kind, payload):
            media.append(payload)

        s.emit_media = emit_media
        try:
            await a._on_event(LiveEvent("tool_call", call_id="c1", name="act", args={"lines": ["press left"]}))
            await a._on_event(LiveEvent("audio_out", audio=bytes(4800)))
            await a._on_event(LiveEvent("activity", active=True))  # the user talks over it
            await a._on_event(LiveEvent("audio_out", audio=bytes(4800)))  # rest of that turn: dropped
            await a._tool_tasks["c1"]
            result = a.backend.results[-1]
            await a._on_event(LiveEvent("turn_complete"))
            await a._on_event(LiveEvent("audio_out", audio=bytes(4800)))  # the next turn plays
            return ran, result, media, shown
        finally:
            await s.live_stop()

    ran, result, media, shown = asyncio.run(run())
    assert ran == ["press left"] and result[1]["ok"]  # the click was not cancelled
    assert len(media) == 2
    assert ("live.activity", {"who": "agent", "active": False, "interrupted": True}) in shown


def test_the_agents_own_voice_in_the_mic_goes_to_the_model_as_silence():
    async def run():
        s, a, *_ = await _live(speak=True)
        try:
            quiet = b"\x10\x02" * 2400  # about 0.016 RMS: the voice from the speakers
            loud = b"\x00\x30" * 2400  # about 0.37 RMS: someone at the mic
            a.playing_until = s.clock.now() + 2.0
            gated = await a._echo_gate(quiet)
            passed = await a._echo_gate(loud)
            after = await a._echo_gate(quiet)  # the voice was cut: the mic flows again
            return gated, passed, after, quiet, loud, a.echo_gated_s
        finally:
            await s.live_stop()

    gated, passed, after, quiet, loud, gated_s = asyncio.run(run())
    assert gated == bytes(len(quiet)) and gated_s == pytest.approx(0.1)
    assert passed == loud and after == quiet


def test_without_spoken_replies_the_mic_is_never_gated():
    async def run():
        s, a, *_ = await _live(speak=False)
        try:
            a.playing_until = s.clock.now() + 2.0
            pcm = b"\x10\x02" * 2400
            return await a._echo_gate(pcm) == pcm
        finally:
            await s.live_stop()

    assert asyncio.run(run())


# ---- 2. it keeps going until the request is done -----------------------------


def test_after_an_action_the_model_gets_the_new_screen_and_the_request():
    async def run():
        s, a, ran, notes, _ = await _live()
        try:
            await _say(a, "Search for Jev and open the second result")
            await _call(a, "c1", ['click @"search field"', 'type "Jev"', "press enter"])
            result = a.backend.results[-1][1]
            await _new_screen(s, "white")
            await _until(lambda: notes)
            await asyncio.sleep(0.2)
            return ran, result, notes, a.continues_sent
        finally:
            await s.live_stop()

    ran, result, notes, sent = asyncio.run(run())
    assert ran == ["click 1036 568", 'type "Jev"', "press enter"]
    assert result["ok"] and result["next"] == ACT_NEXT
    assert sent == 1 and len(notes) == 1
    assert "Your last action ran" in notes[0] and "newest frame is the screen now" in notes[0]
    assert "'Search for Jev and open the second result'" in notes[0]


def test_the_chain_ends_when_the_model_answers_without_acting():
    async def run():
        s, a, ran, notes, _ = await _live()
        try:
            await _say(a, "Search for Jev")
            await _call(a, "c1", ['click @"search field"', 'type "Jev"', "press enter"])
            await _new_screen(s, "white")
            await _until(lambda: notes)
            await a._on_event(LiveEvent("transcript_out", text="Done, Jev is searched."))
            await a._on_event(LiveEvent("turn_complete"))
            await asyncio.sleep(0.8)
            return notes
        finally:
            await s.live_stop()

    assert len(asyncio.run(run())) == 1


def test_each_step_gets_its_note_and_a_repeat_after_a_note_is_a_new_move():
    # 2048, "play left and down until it is stuck": "press left" twice in a
    # row is two moves once the model has seen the board in between.
    async def run():
        s, a, ran, notes, _ = await _live()
        try:
            await _say(a, "Keep pressing left")
            await _call(a, "c1", ["press left"])
            await _new_screen(s, "white")
            await _until(lambda: len(notes) == 1)
            await _call(a, "c2", ["press left"])
            await _new_screen(s, "gray")
            await _until(lambda: len(notes) == 2)
            return ran, notes, a.repeats_skipped
        finally:
            await s.live_stop()

    ran, notes, skipped = asyncio.run(run())
    assert ran == ["press left", "press left"] and skipped == 0 and len(notes) == 2


def test_no_note_without_a_user_request_and_none_after_a_failed_action():
    calls = []

    def status(line):
        calls.append(line)
        return f"{line} (ok)" if len(calls) == 1 else f"{line} (denied: risk 1.00 (not confirmed))"

    async def run():
        s, a, ran, notes, _ = await _live(status=status)
        try:
            await _call(a, "c1", ["press left"])  # no request heard yet: ran, no note
            plain = a.backend.results[-1][1]
            await _say(a, "Submit the form")
            await _call(a, "c2", ["press enter"])
            denied = a.backend.results[-1][1]
            await _new_screen(s, "white")
            await asyncio.sleep(0.8)
            return plain, denied, notes
        finally:
            await s.live_stop()

    plain, denied, notes = asyncio.run(run())
    assert plain == {"ok": True, "done": ["press left (ok)"]}
    assert "next" not in denied and not denied["ok"]
    assert notes == []


def test_the_user_talking_or_the_model_acting_by_itself_drops_the_pending_note():
    async def run():
        s, a, ran, notes, _ = await _live()
        try:
            await _say(a, "Open the second result")
            await _call(a, "c1", ['click @"second result"'])
            await a._on_event(LiveEvent("activity", active=True))  # the user starts talking
            await _new_screen(s, "white")
            await asyncio.sleep(0.8)
            first = list(notes)
            await a._on_event(LiveEvent("transcript_in", text="Open the second result"))
            await a._on_event(LiveEvent("activity", active=False))
            await _call(a, "c2", ["press enter"])
            await _call(a, "c3", ["press tab"])  # the model went on by itself
            await _new_screen(s, "gray")
            await _until(lambda: notes)
            await asyncio.sleep(0.3)
            return first, notes
        finally:
            await s.live_stop()

    first, notes = asyncio.run(run())
    assert first == [] and len(notes) == 1


def test_after_the_step_limit_it_says_it_paused_and_keep_going_resumes(monkeypatch):
    monkeypatch.setattr(live_agent, "CONTINUE_MAX_STEPS", 1)

    async def run():
        s, a, ran, notes, shown = await _live()
        try:
            await _say(a, "Keep pressing left")
            await _call(a, "c1", ["press left"])
            await _new_screen(s, "white")
            await _until(lambda: notes)
            await _call(a, "c2", ["press down"])
            capped = a.backend.results[-1][1]
            await _say(a, "keep going")
            await _call(a, "c3", ["press right"])
            resumed = a.backend.results[-1][1]
            return capped, resumed, shown, a.request
        finally:
            await s.live_stop()

    capped, resumed, shown, request = asyncio.run(run())
    assert capped["ok"] and "next" not in capped
    assert ("say", {"text": 'Paused after 1 steps. Say "keep going" to continue.'}) in shown
    assert resumed["next"] == ACT_NEXT and request == "Keep pressing left"


# ---- 3. the latest words win -------------------------------------------------


def test_a_correction_while_a_batch_runs_drops_the_rest_of_the_old_plan():
    async def run():
        s, a, ran, notes, _ = await _live(act_delay=0.2)
        try:
            await _say(a, "Open the second result")
            call = asyncio.create_task(_call(a, "c1", ['click @"search field"', 'type "Jev"', "press enter"]))
            await _until(lambda: ran)
            await _say(a, "No, wait, open Rahul Verma instead")
            await call
            return ran, a.backend.results[-1][1], a.request, a.request_prev
        finally:
            await s.live_stop()

    ran, result, request, prev = asyncio.run(run())
    assert ran == ["click 1036 568"]
    assert not result["ok"] and result["done"] == ["click 1036 568 (ok)"]
    assert result["error"].startswith("stopped after 1 of 3 lines: the user said 'No, wait, open Rahul Verma instead'")
    assert request == "No, wait, open Rahul Verma instead" and prev == "Open the second result"


def test_okay_or_noise_while_it_works_changes_nothing():
    async def run():
        s, a, ran, notes, _ = await _live(act_delay=0.1)
        try:
            await _say(a, "Search for Jev")
            call = asyncio.create_task(_call(a, "c1", ['click @"search field"', 'type "Jev"', "press enter"]))
            await _until(lambda: ran)
            await _say(a, "okay")
            await a._on_event(LiveEvent("activity", active=True))  # a cough: no words
            await a._on_event(LiveEvent("activity", active=False))
            await call
            return ran, a.backend.results[-1][1], a.request
        finally:
            await s.live_stop()

    ran, result, request = asyncio.run(run())
    assert len(ran) == 3 and result["ok"] and request == "Search for Jev"


def test_the_note_quotes_the_latest_words_first():
    async def run():
        s, a, ran, notes, _ = await _live()
        try:
            await _say(a, "Open the second result")
            await _say(a, "Actually open Rahul Verma")
            await _call(a, "c1", ['click @"Rahul Verma"'])
            await _new_screen(s, "white")
            await _until(lambda: notes)
            return notes[0]
        finally:
            await s.live_stop()

    note = asyncio.run(run())
    assert "'Actually open Rahul Verma' (earlier: 'Open the second result'; the latest words win)" in note


class _Brain:
    def __init__(self):
        self.said = []

    def steer(self, text):
        self.said.append(text)


def test_a_delegated_job_gets_the_users_own_words_once():
    async def run():
        s, a, ran, notes, _ = await _live()
        job = asyncio.get_running_loop().create_future()
        brain = _Brain()
        try:
            a._delegated_id, s.current, s.job, s.steer_to = 7, 7, job, brain
            await _say(a, "No, book the 9 am train instead")
            again = await a.tool_task("steer", "book the 9am train")  # the model passes it on too
            await _say(a, "Also pick a window seat")
            second = await a.tool_task("delegate", "book the 9 am train with a window seat")
            return brain.said, again, second
        finally:
            job.cancel()
            await s.live_stop()

    said, again, second = asyncio.run(run())
    assert said == ["No, book the 9 am train instead", "Also pick a window seat"]
    assert again["ok"] and "already has the user's words" in again["note"]
    assert second["ok"] and second["task_id"] == 7


def test_steer_without_a_running_job_says_so():
    async def run():
        s, a, *_ = await _live()
        try:
            return await a.tool_task("steer", "use the 9 am train")
        finally:
            await s.live_stop()

    assert asyncio.run(run()) == {"ok": False, "error": "no delegated job is running; use delegate or act"}


# ---- 4. the words ------------------------------------------------------------


@pytest.mark.parametrize(
    "text, kind",
    [
        ("", ""),
        ("okay", "backchannel"),
        ("mm-hm", "backchannel"),
        ("Yes, great.", "backchannel"),
        ("thank you", "backchannel"),
        ("keep going", "keep_going"),
        ("Hey Freefall, continue", "keep_going"),
        ("No, the other one.", "correction"),
        ("Wait.", "correction"),
        ("Open the one from Rahul instead", "correction"),
        ("not that one", "correction"),
        ("Open the email from Priya", "request"),
        ("press left", "request"),
    ],
)
def test_utterance_kinds(text, kind):
    assert utterance_kind(text) == kind


def test_the_prompt_asks_to_act_first_keep_going_and_follow_the_latest_words():
    assert "Call the tool first and speak after" in LIVE_PROMPT
    assert "Keep working until the user's request is done" in LIVE_PROMPT
    assert "The user's latest words win" in LIVE_PROMPT
    assert "steer" in next(t for t in TOOLS if t.name == "task").parameters["properties"]["op"]["enum"]


# ---- 5. latency: the screen after an action reaches the model first ----------


def test_no_frame_goes_out_mid_action_and_the_settled_screen_goes_out_first():
    # Gemini takes one frame a second: a frame of the screen mid-click used
    # the slot the screen after the click needed.
    async def run():
        s, a, ran, notes, _ = await _live(act_delay=0.6)
        sent = []

        async def send_frame(frame, note=""):
            sent.append((s.clock.now(), frame.t))
            return True

        a.backend.send_frame = send_frame
        await asyncio.sleep(0.5)
        await _say(a, "Open the second result")
        call = asyncio.create_task(_call(a, "c1", ['click @"second result"']))
        await _until(lambda: ran)
        start = s.clock.now()
        for color in ("white", "gray"):  # the screen changing under the click
            await asyncio.sleep(0.15)
            s.ring.push(Frame(_jpeg(color), 1280, 831, s.clock.now()))
        await call
        end = a.last_act_t
        s.ring.push(Frame(_jpeg("red"), 1280, 831, s.clock.now()))  # before it settled
        await asyncio.sleep(0.2)
        s.ring.push(Frame(_jpeg("blue"), 1280, 831, s.clock.now()))  # the screen after the click
        await _until(lambda: any(t > end for t, _ in sent))
        await s.live_stop()
        return sent, start, end

    sent, start, end = asyncio.run(run())
    assert not [t for t, _ in sent if start <= t < end]
    first_after = next(ft for t, ft in sent if t >= end)
    assert first_after > end + live_agent.CONTINUE_SETTLE_S


def test_a_reply_that_only_promises_the_action_gets_one_reminder():
    async def run():
        s, a, ran, notes, shown = await _live()
        try:
            await _say(a, "Open the second result")
            for _ in range(2):
                await a._on_event(LiveEvent("transcript_out", text="Sure, I'll open the second result now."))
                await a._on_event(LiveEvent("turn_complete"))
                await asyncio.sleep(0.4)
            await _say(a, "Search for Jev")
            call = LiveEvent("tool_call", call_id="c1", name="act", args={"lines": ['click @"search field"']})
            await a._on_event(call)
            await a._on_event(LiveEvent("transcript_out", text="I'll type it next."))
            await a._on_event(LiveEvent("turn_complete"))  # it did act for this request: no reminder
            await asyncio.sleep(0.4)
            return notes
        finally:
            await s.live_stop()

    notes = asyncio.run(run())
    reminders = [n for n in notes if n.startswith("[Freefall] You said you would do it")]
    assert len(reminders) == 1 and "'Open the second result'" in reminders[0]


def test_an_old_request_starts_no_chain_and_no_pause_message(monkeypatch):
    monkeypatch.setattr(live_agent, "CONTINUE_MAX_S", 0.05)

    async def run():
        s, a, ran, notes, shown = await _live()
        try:
            await _say(a, "Search for Jev")
            await asyncio.sleep(0.1)  # minutes later, after a delegated job's note
            await _call(a, "c1", ["press tab"])
            return a.backend.results[-1][1], shown
        finally:
            await s.live_stop()

    result, shown = asyncio.run(run())
    assert result == {"ok": True, "done": ["press tab (ok)"]}
    assert not [d for k, d in shown if k == "say"]


def test_a_call_the_server_cancels_mid_batch_tells_the_model_what_already_ran():
    # With live_barge_in = true (or a backend that still cancels), the server
    # never hears the cancelled call's result: the lines that ran are noted.
    async def run():
        s, a, ran, notes, _ = await _live(act_delay=0.2)
        try:
            await a._on_event(
                LiveEvent(
                    "tool_call", call_id="c1", name="act", args={"lines": ["press left", "press down", "press up"]}
                )
            )
            await _until(lambda: len(ran) == 2)
            await a._on_event(LiveEvent("tool_cancel", args={"ids": ["c1"]}))
            await _until(lambda: notes)
            return ran, notes, a.backend.results
        finally:
            await s.live_stop()

    ran, notes, results = asyncio.run(run())
    assert ran == ["press left", "press down"] and results == []
    assert notes == [
        "[Freefall] Your cancelled act call had already run these lines: ['press left (ok)']. "
        "Check the screen for the line it was on; the lines after it did not run."
    ]


def test_typing_while_lives_delegated_job_runs_steers_it_instead_of_busy():
    async def run():
        s, a, ran, notes, shown = await _live()
        job = asyncio.get_running_loop().create_future()
        brain = _Brain()
        try:
            t = s.tasks.add("Book a train to Paris", activate=True)
            a._delegated_id, s.current, s.job, s.steer_to = t.id, t.id, job, brain
            reply = await s.start("No, the 9 am one", user=True)
            quiet = await s.start("ok", user=True)
            return brain.said, reply, quiet, a.request, shown
        finally:
            job.cancel()
            await s.live_stop()

    said, reply, quiet, request, shown = asyncio.run(run())
    assert said == ["No, the 9 am one"] and request == "No, the 9 am one"
    assert reply["task_id"] == quiet["task_id"]
    assert [d for k, d in shown if k == "say"] == [{"text": "Got it."}]
