"""Outskill fixes (branch outskill-fast), offline: the fake planner, no model, no real app.

1. Talk to it while it works: a second request the user types or says while a task runs steers it
   (the next turn's context shows it) instead of being refused as busy. Stop still stops, other
   callers still get busy, and steering never approves or skips a safety check.
2. The offline safety check (decider "local", and the fallback when a decider fails) scores a line
   on the action, its target and the text it types, not the task, so "write an email and send it to
   marketing" no longer asks at every click; a Send target, Return and cmd+return still ask.
3. freefall doctor lists the NVIDIA key.
4. A turn of only key presses and typing waits at most key_settle_s for the screen.
"""

import asyncio
import json
from unittest.mock import AsyncMock

import pytest

from freefall import cli
from freefall.commands import parse_line
from freefall.config import Config
from freefall.decide.fake import FakeDecider
from freefall.decide.local import LocalDecider
from freefall.providers.fake import FakeProvider
from freefall.safety.gate import SafetyGate, reads_task

from brain_host import as_brain_host
from test_brain import make
from test_elements import client
from test_planner_chat_return import el, replay as chat_replay
from test_server import send, until

STEER = "open the one for next week instead"


@pytest.fixture(autouse=True)
def _mac_brain(monkeypatch):
    # The gates in this file name macOS: the brain reads key names like a Mac on every runner.
    as_brain_host(monkeypatch, "macos")


class BlockedPlanner(FakeProvider):
    """The fake planner, holding its first reply until `go` is set (the test talks meanwhile)."""

    def __init__(self, script):
        super().__init__(script=script)
        self.started = asyncio.Event()
        self.go = asyncio.Event()

    async def stream(self, messages, **kw):
        if not self.calls:
            self.started.set()
            await self.go.wait()
        async for piece in super().stream(messages, **kw):
            yield piece

    def contexts(self):
        return [c["messages"][-1].content for c in self.calls]


async def drive(ws, stop):
    """Read the brain's events, answering every command ok (a `done` line goes to the app too),
    until stop(kind, data) is true. Returns that event's data."""
    async with asyncio.timeout(8):
        while True:
            event = json.loads(await ws.recv())
            kind, data = event["type"], event["data"]
            if kind == "computer.commands":
                for c in data["cmds"]:
                    await send(ws, "computer.command.results", results=[dict(cmd_id=c["cmd_id"], at=1, ok=True)])
            if stop(kind, data):
                return data


def finished(state):
    return lambda kind, data: kind == "task.updated" and data.get("state") == state


def planner_for(monkeypatch, script):
    planner = BlockedPlanner(script)
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
    as_brain_host(monkeypatch, "macos")
    return planner


# ------------------------------------------------------------------ 1. steering
def test_a_second_request_while_a_task_runs_steers_it(monkeypatch):
    # The first reply says done before the model heard the new request: the run does not end on
    # it, the next turn reads the request, and it stays one task.
    planner = planner_for(monkeypatch, ['done "found the calendar"\n', 'done "opened next week"\n'])

    async def run():
        async with client(decider="local", platform="macos") as (ws, s):
            await send(ws, "input.text.append", text="find the calendar")
            async with asyncio.timeout(5):
                await planner.started.wait()
            await send(ws, "input.text.append", text=STEER)  # typed in the app while it works
            assert (await until(ws, "say"))["text"] == "Got it."
            planner.go.set()
            done = await drive(ws, finished("done"))
            assert len(s.tasks.list()) == 1  # steered, not a new task
            return done

    done = asyncio.run(run())
    assert done["title"] == "find the calendar" and done["origin"] == "user"
    first, second = planner.contexts()
    assert STEER not in first
    assert f"User said (latest last): {STEER}" in second
    assert f"The user just said, while you were working: {STEER!r}" in second


def test_a_spoken_request_while_a_task_runs_steers_it(monkeypatch):
    planner = planner_for(monkeypatch, ['done "found the calendar"\n', 'done "opened next week"\n'])

    async def run():
        async with client(decider="local", platform="macos") as (ws, s):
            await send(ws, "input.text.append", text="find the calendar")
            async with asyncio.timeout(5):
                await planner.started.wait()
            # The app's own transcript of push to talk takes the same path as the brain's.
            await send(ws, "input.text.append", text=STEER, spoken=True)
            assert (await until(ws, "say"))["text"] == "Got it."
            planner.go.set()
            await drive(ws, finished("done"))

    asyncio.run(run())
    assert f"User said (latest last): {STEER}" in planner.contexts()[1]


@pytest.mark.parametrize("how", ["typed", "spoken"])
def test_stop_still_stops_a_running_task(monkeypatch, how):
    planner = planner_for(monkeypatch, ['done "found the calendar"\n'])

    async def run():
        async with client(decider="local", platform="macos") as (ws, s):
            await send(ws, "input.text.append", text="find the calendar")
            async with asyncio.timeout(5):
                await planner.started.wait()
            await send(ws, "input.text.append", text="stop", **({"spoken": True} if how == "spoken" else {}))
            stopped = await until(ws, "task.updated", state="stopped")
            assert s.job.done() and not s.turn_busy()
            planner.go.set()
            return stopped

    assert asyncio.run(run())["title"] == "find the calendar"
    assert len(planner.calls) <= 1  # no turn after the stop


def test_mcp_and_replayed_requests_still_get_busy(monkeypatch):
    planner = planner_for(monkeypatch, ['done "found the calendar"\n'])

    async def run():
        async with client(decider="local", platform="macos") as (ws, s):
            await send(ws, "input.text.append", text="find the calendar")
            async with asyncio.timeout(5):
                await planner.started.wait()
            with pytest.raises(ValueError, match="busy"):
                await s.start("open my mail", user=False)  # an MCP client or Live delegation
            await send(ws, "input.text.append", text="open my mail", replay=True)  # History replay: model text
            await until(ws, "error", code="bad_event")
            planner.go.set()
            await drive(ws, finished("done"))

    asyncio.run(run())
    assert all("open my mail" not in c for c in planner.contexts())


TO = el(1, "AXTextField", "To", 4, 4, h=12)
SUBJECT = el(2, "AXTextField", "Subject", 4, 20, h=12)
SEND = el(4, "AXButton", "Send", 90, 70, w=30)


def test_steering_never_answers_a_pending_confirmation(monkeypatch):
    # A click on the Send button asks. "yes, send it" typed meanwhile is steering for the next
    # turn, never the answer: the click waits for the user's own reply, and a no stops it.
    planner = planner_for(monkeypatch, ['click 105 78\ndone "sent"\n'])
    planner.go.set()  # this test talks during the confirmation, not during the model call

    async def run():
        ran, asked = [], []
        async with client(decider="local", platform="macos") as (ws, s):
            await send(ws, "ax.elements", **payload_for(TO, SUBJECT, SEND))
            await asyncio.sleep(0.05)
            await send(ws, "input.text.append", text="email the plan to marketing and send it")
            async with asyncio.timeout(8):
                while True:
                    event = json.loads(await ws.recv())
                    kind, data = event["type"], event["data"]
                    if kind == "computer.commands":
                        ran.extend(c["line"] for c in data["cmds"])
                    elif kind == "confirm.request":
                        asked.append(data["summary"])
                        await send(ws, "input.text.append", text="yes, send it")
                        assert (await until(ws, "say"))["text"] == "Got it."
                        assert data["confirm_id"] in s.pending  # still waiting for the user's answer
                        await send(ws, "confirm.reply", confirm_id=data["confirm_id"], approved=False)
                    elif kind == "task.updated" and data.get("state") in ("done", "stopped"):
                        return ran, asked

    ran, asked = asyncio.run(run())
    assert asked == ["click 105 78"] and ran == []


def payload_for(*els):
    from test_elements import payload

    return payload(*els)


def test_steering_reaches_the_gate_and_the_done_check_only_as_more_care():
    brain, provider, _, decider = make(['done "ok"\n'])
    brain.task = "draft an email to Bob"
    local = SafetyGate(None, platform="macos")
    click = parse_line("click 10 10")  # a pixel click with no known target
    assert asyncio.run(local.check(click, None, brain._gate_context())).action == "allow"
    brain.steer("and send it now")
    assert "The user then said (latest last): and send it now" in brain._gate_context()
    assert asyncio.run(local.check(click, None, brain._gate_context())).action == "confirm"


def test_a_steer_heard_during_a_turn_gets_one_more_turn():
    brain, provider, _, decider = make(['done "found the calendar"\n', 'done "opened next week"\n'])
    stream = provider.stream

    async def steered(messages, **kw):
        if not provider.calls:
            brain.steer(STEER)  # arrives while the first turn is planned
        async for piece in stream(messages, **kw):
            yield piece

    provider.stream = steered
    result = asyncio.run(brain.run("find the calendar"))
    assert result.status == "done" and result.turns == 2 and result.summary == "opened next week"
    told = provider.calls[1]["messages"][-1].content
    assert f"User said (latest last): {STEER}" in told
    # The done check judges the request as steered.
    assert any(STEER in c["text"] for c in decider.calls if c["questions"] == ["step_done"])


def test_a_steer_an_early_done_cut_off_stays_unheard():
    # Turn 2 had the request in its context, but the early done check ended the run before that
    # turn finished: no finished turn read it, so the session gets it back (Brain.unheard).
    brain, provider, _, _ = make(
        ["click 10 10\n", 'done "never read"\n'], dry_run=False, app_response_timeout_s=0.01, max_turns=4
    )
    stream, contexts = provider.stream, []

    async def steered(messages, **kw):
        contexts.append(messages[-1].content)
        if len(contexts) == 2:
            await asyncio.sleep(5)  # still planning when step_done (0.9) ends the run
        async for piece in stream(messages, **kw):
            yield piece
        if len(contexts) == 1:
            brain.steer(STEER)  # heard after turn 1 was planned

    provider.stream = steered
    result = asyncio.run(brain.run("find the calendar"))
    assert result.status == "done" and "step_done" in result.summary
    assert STEER in contexts[1]
    assert brain.unheard() == [STEER]


def test_a_request_said_as_the_task_ends_starts_next(monkeypatch):
    # Typed in the app while the run lets go of its input at the end: too late for a turn, so it
    # starts as the user's next request once the task is over instead of being dropped.
    from freefall.server.dispatch import SessionBrain

    planner = planner_for(monkeypatch, ['done "found the calendar"\n', 'done "opened next week"\n'])
    planner.go.set()
    sessions, original = [], SessionBrain._let_go_before_exit

    async def typed_as_it_ends(self, why):
        if why.startswith("run ended") and len(planner.calls) == 1:
            await sessions[0].start(STEER, user=True)
        await original(self, why)

    monkeypatch.setattr(SessionBrain, "_let_go_before_exit", typed_as_it_ends)

    async def run():
        async with client(decider="local", platform="macos") as (ws, s):
            sessions.append(s)
            await send(ws, "input.text.append", text="find the calendar")
            first = await drive(ws, finished("done"))
            second = await drive(ws, lambda kind, data: finished("done")(kind, data) and data["title"] == STEER)
            return first, second

    first, second = asyncio.run(run())
    assert first["title"] == "find the calendar"
    assert second["origin"] == "user" and second["task_id"] != first["task_id"]
    assert planner.contexts()[1].startswith(f"Task: {STEER}")


def test_a_steer_before_the_first_turn_needs_no_extra_turn():
    brain, provider, _, _ = make(['done "ok"\n'])
    brain.steer("  use   the work calendar ")
    result = asyncio.run(brain.run("find the calendar"))
    assert result.status == "done" and result.turns == 1
    assert "User said (latest last): use the work calendar" in provider.calls[0]["messages"][-1].content


# ------------------------------------------------- 2. the offline check reads the action
EMAIL_TASK = "Task: Write an email and send it to marketing"
TO_FIELD = {"role": "AXTextField", "title": "To"}
BODY = {"role": "AXTextArea", "title": "Message Body"}
SEND_BUTTON = {"role": "AXButton", "title": "Send"}
COMPOSE = {"role": "AXButton", "title": "Compose"}


def check(gate, line, targets=(), context=EMAIL_TASK):
    return asyncio.run(gate.assess(parse_line(line), None, context, targets=list(targets)))


@pytest.fixture(params=["local-decider", "no-decider", "failed-decider"])
def offline(request, monkeypatch):
    """The three ways the offline keyword check answers the risk question."""
    as_brain_host(monkeypatch, "macos")

    class Broken:
        name = "broken"

        async def decide(self, questions, **kw):
            raise RuntimeError("down")

    decider = {"local-decider": LocalDecider(), "no-decider": None, "failed-decider": Broken()}[request.param]
    return SafetyGate(decider, platform="macos")


@pytest.mark.parametrize(
    "line, targets",
    [
        ("click 44 10", [TO_FIELD]),  # into the To field
        ("click 30 30", [COMPOSE]),  # a button whose name says nothing risky
        ('type "marketing@example.com"', []),  # typing with no space or line break
        ('type "Q4 plan for the team"', [BODY]),  # typing into a known field
        ("press cmd+i", []),
        ("press cmd+b", [BODY]),
        ("double 44 10", [TO_FIELD]),
    ],
)
def test_a_send_task_no_longer_makes_every_line_ask(offline, line, targets):
    v = check(offline, line, targets)
    assert v.action == "allow", (line, v.reason)
    assert v.backend.startswith("local")  # the offline keyword check scored it


@pytest.mark.parametrize(
    "line, targets, why",
    [
        ("click 105 78", [SEND_BUTTON], "the Send button"),
        ("press return", [BODY], "Return in a text area may send"),
        ("press return", [], "Return with unknown focus"),
        ("press space", [SEND_BUTTON], "Space on the Send button"),
        ("press cmd+return", [BODY], "the send shortcut (Mail, Gmail)"),
        ("press cmd+shift+d", [], "Mail's send shortcut"),
        ("click 105 78", [], "a pixel click with no known target may hit Send"),
        ("hold mouse", [], "a button press with no known target"),
        ('type "Q4 plan"', [], "a space with unknown focus may press a focused button"),
        ('type "Q4\\nplan"', [BODY], "a line break presses Return"),
        ('type "please delete the old draft"', [BODY], "risky typed text"),
        ("click 30 30", [{"role": "AXButton", "title": "Delete"}], "a Delete target"),
        ("click 30 30", [{"role": "AXButton", "title": "Pay now"}], "a Pay target"),
        ("click 30 30", [{"role": "AXButton", "title": "Buy"}], "a Buy target"),
        ("click 30 30", [{"role": "AXButton", "title": "Submit"}], "a Submit target"),
    ],
)
def test_sends_deletes_and_payments_still_ask(offline, line, targets, why):
    assert check(offline, line, targets).action == "confirm", why


@pytest.mark.parametrize(
    "line, targets, reads",
    [
        ("click 10 10", [], True),
        ("double 10 10", [], True),
        ("drag 1 1 9 9", [], True),
        ("hold mouse", [], True),
        ("release mouse", [], True),
        ("release all", [], True),
        ("press return", [BODY], True),
        ("press space", [], True),
        ("hold return", [], True),
        ("click 10 10", [TO_FIELD], False),
        ('type "hello"', [], False),
        ('type "hello there"', [BODY], False),
        ("press cmd+i", [], False),
        ("hold shift", [], False),
    ],
)
def test_reads_task_only_where_the_target_is_unknown(line, targets, reads):
    gate = SafetyGate(None, platform="macos")
    cmd = parse_line(line)
    assert reads_task(cmd, gate._describe(cmd, "", targets)) is reads


def test_a_neutral_task_still_lets_unknown_pixel_clicks_run(offline):
    assert check(offline, "click 10 10", context="Task: tidy the desktop").action == "allow"


def test_a_model_decider_still_reads_the_whole_context():
    # Only the offline keyword check changed: a decider that answers sees the task as before.
    d = FakeDecider({"risk": 0})
    check(SafetyGate(d, platform="macos"), "click 44 10", [TO_FIELD])
    assert "Task: Write an email and send it to marketing" in d.calls[0]["text"]


EMAIL = [el(1, "AXTextField", "To", 4, 4, h=12), el(2, "AXTextField", "Subject", 4, 20, h=12), SEND]


def test_writing_an_email_asks_once_at_send_with_the_offline_check(monkeypatch):
    # The app's brain with no decider key (decider = "local"). Before: it asked at the first click.
    script = ['click 44 10\ntype "marketing@example.com"\nclick 44 26\ntype "Q4 plan"\nclick 105 78\ndone "sent"\n']
    ran, asked = asyncio.run(
        chat_replay(monkeypatch, EMAIL, script, task="Write an email and send it to marketing", decider="local")
    )
    assert asked == [(4, "click 105 78")]  # only the Send button, and it never ran unconfirmed
    assert ran == ["click 44 10", 'type "marketing@example.com"', "click 44 26", 'type "Q4 plan"']


# ------------------------------------------------------------------ 3. doctor
def test_doctor_lists_the_nvidia_key(monkeypatch, capsys):
    for env in list(cli.KEY_ENV_FOR.values()) + ["NVIDIA_API_KEY", "OPENAI_COMPATIBLE_API_KEY"]:
        monkeypatch.delenv(env, raising=False)
    cfg = Config(provider="nvidia:nvidia/nemotron-3.5-bolt-e4b", decider="local")
    monkeypatch.setattr(cli, "_config_from_args", lambda args: cfg)
    monkeypatch.setattr(cli, "_perm_checks", lambda: [])
    monkeypatch.setattr(cli, "_local_servers", AsyncMock(return_value=[]))
    monkeypatch.setattr(cli, "_port_open", lambda *args: True)
    monkeypatch.setattr(cli, "app_selection", lambda: (None, None))
    monkeypatch.setattr(cli, "agent_accounts_check", lambda: [])
    for name in ("pointer_check", "voice_check", "chatgpt_plan_check"):
        monkeypatch.setattr(cli, name, lambda cfg: ("ok", None))
    from freefall.capture import displays

    monkeypatch.setattr(displays, "list_displays", lambda: [])
    monkeypatch.setattr(displays, "cursor_position", lambda: (0, 0))

    assert cli.main(["doctor"]) == 0
    out = capsys.readouterr().out
    line = next(x for x in out.splitlines() if x.strip().startswith("nvidia "))
    assert "missing (NVIDIA_API_KEY)" in line
    assert "No model is reachable" in out

    monkeypatch.setenv("NVIDIA_API_KEY", "nvapi-test")
    assert cli.main(["doctor"]) == 0
    out = capsys.readouterr().out
    assert "found in $NVIDIA_API_KEY" in next(x for x in out.splitlines() if x.strip().startswith("nvidia "))
    assert "nvapi-test" not in out  # the value is never printed
    assert "No model is reachable" not in out  # an NVIDIA key alone is a usable model


# ------------------------------------------------------------------ 4. a shorter wait after keys
def test_key_only_turns_wait_at_most_key_settle_s():
    brain, provider, _, _ = make(
        ['press left\ntype "hi"\n', "click 10 10\n", "press right\n", 'done "ok"\n'],
        dry_run=False,
        max_turns=5,
        app_response_timeout_s=1.5,
        early_done_threshold=None,
    )
    waits = []

    async def wait_change_after(t, timeout, **kw):
        if "client_t" in kw:  # _settle's wait (the app-response watch passes none)
            waits.append(timeout)
        return None

    brain.ring.wait_change_after = wait_change_after
    result = asyncio.run(brain.run("play"))
    assert result.status == "done"
    # keys and typing, a click, a key: the click keeps the whole app_response_timeout_s.
    assert waits[:3] == [0.5, 1.5, 0.5]


@pytest.mark.parametrize("script", ["press return\n", "press space\n", 'type "a\\nb"\n', "press cmd+return\n"])
def test_return_keeps_the_whole_wait(script):
    brain, *_ = make([script, 'done "ok"\n'], dry_run=False, app_response_timeout_s=1.5, early_done_threshold=None)
    waits = []

    async def wait_change_after(t, timeout, **kw):
        if "client_t" in kw:
            waits.append(timeout)
        return None

    brain.ring.wait_change_after = wait_change_after
    asyncio.run(brain.run("search"))
    assert waits and waits[0] == 1.5
