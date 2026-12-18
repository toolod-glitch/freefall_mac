"""Outskill fix (18 Dec 2026): a moving screen reaches the planner as a short clip (brain/motion.py)."""

import asyncio
import io

import pytest
from PIL import Image, ImageDraw

from freefall.brain import BrainConfig
from freefall.brain.loop import Brain
from freefall.brain.motion import (
    changed_cells,
    clip_images,
    motion_note,
    pick_earlier,
    shrink,
    takes_several_images,
)
from freefall.brain.prompt import build_context
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.config import Config, ConfigError, load_config
from freefall.providers import get_provider
from freefall.providers.fake import FakeProvider
from freefall.safety.gate import SafetyGate
from freefall.types import DisplayGeometry, Frame

from brain_host import as_brain_host
from test_guide import Recorder

W, H = 640, 400


@pytest.fixture(autouse=True)
def _mac_brain(monkeypatch):
    as_brain_host(monkeypatch, "macos")


def shot(ball_x=None, caret=False, size=(W, H)):
    img = Image.new("RGB", size, "white")
    d = ImageDraw.Draw(img)
    d.rectangle((20, 20, 200, 60), fill=(60, 90, 200))  # a still title bar
    if ball_x is not None:
        d.ellipse((ball_x, 180, ball_x + 40, 220), fill=(220, 40, 40))
    if caret:
        d.rectangle((300, 300, 301, 318), fill="black")
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=70)
    return buf.getvalue()


def ring_of(*frames):
    ring = FrameRing(8)
    for f in frames:
        ring.push(f)
    return ring


def moving(n=4, step=0.25, t=5.0):
    """A ball moving right, one frame every `step` seconds, the newest at t."""
    return [Frame(shot(100 + 60 * k), W, H, t - step * (n - 1 - k)) for k in range(n)]


def test_one_frame_when_off_or_still():
    frames = list(ring_of(*moving()).latest(8))
    assert pick_earlier(frames, frames[-1], 1) == []
    still = list(ring_of(*(Frame(shot(100), W, H, 4.0 + 0.5 * k) for k in range(3))).latest(8))
    assert pick_earlier(still, still[-1], 3) == []  # heartbeat repeats of the same pixels


def test_a_blinking_caret_is_not_motion():
    # A full-size frame, as the clients send: a 2 px caret is one or two cells of the change thumbnail.
    big = (1280, 800)
    frames = list(
        ring_of(
            Frame(shot(100, caret=False, size=big), *big, 4.5), Frame(shot(100, caret=True, size=big), *big, 5.0)
        ).latest(8)
    )
    assert 0 < changed_cells(frames[0], frames[1]) < 3
    assert pick_earlier(frames, frames[-1], 3) == []


def test_moving_screen_picks_earlier_frames_oldest_first_about_gap_apart():
    frames = list(ring_of(*moving(n=6)).latest(8))  # t = 3.75 ... 5.0
    picks = pick_earlier(frames, frames[-1], 3)
    assert [f.t for f in picks] == [4.25, 4.5]
    assert len(pick_earlier(frames, frames[-1], 2)) == 1
    assert pick_earlier(frames, frames[-1], 9) == pick_earlier(frames, frames[-1], 4)  # capped at 4 frames


def test_frames_too_old_or_of_another_size_or_display_are_never_picked():
    old = Frame(shot(100), W, H, 3.0)
    other_size = Frame(shot(160, size=(W, H + 10)), W, H + 10, 4.6)
    newest = Frame(shot(220), W, H, 5.0)
    frames = list(ring_of(old, other_size, newest).latest(8))
    assert pick_earlier(frames, frames[-1], 3) == []
    a = Frame(shot(100), W, H, 4.6, display=DisplayGeometry(2, 0, 0, W, H))
    b = Frame(shot(220), W, H, 5.0, display=DisplayGeometry(1, 0, 0, W, H))
    frames = list(ring_of(a, b).latest(8))
    assert pick_earlier(frames, frames[-1], 3) == []


def test_shrink_halves_a_full_frame_and_keeps_its_time():
    f = Frame(shot(100, size=(1280, 800)), 1280, 800, 4.2, seq=7)
    s = shrink(f)
    assert (s.width, s.height, s.t, s.seq) == (640, 400, 4.2, 7)
    assert Image.open(io.BytesIO(s.jpeg)).size == (640, 400)
    assert len(s.jpeg) < len(f.jpeg)


def test_context_numbers_the_clip_and_names_the_image_for_coordinates():
    frames = moving(n=3)
    note = motion_note(frames[:2], frames[2])
    assert "Images 1-2 are the same screen a moment earlier, oldest first" in note
    assert "image 1 0.5 s and image 2 0.2 s before image 3" in note
    assert "write every X Y for image 3" in note and "do not write out positions" in note
    assert "2x smaller" in motion_note(
        [shrink(Frame(shot(100, size=(1280, 800)), 1280, 800, 4.6))],
        frames[2].__class__(frames[2].jpeg, 1280, 800, 5.0),
    )
    ctx = build_context(
        task="t", frame=frames[2], turn=1, max_turns=3, held="none", confirmed=[], feedback=[], earlier=frames[:2]
    )
    assert note in ctx
    plain = build_context(task="t", frame=frames[2], turn=1, max_turns=3, held="none", confirmed=[], feedback=[])
    assert "Motion:" not in plain
    assert "Image 1 is the same screen" in motion_note(frames[1:2], frames[2])


@pytest.mark.parametrize(
    ("spec", "several"),
    [
        ("anthropic:claude-haiku-5-5", True),
        ("gemini:gemini-3.5-flash-lite", False),  # measured: no better with several frames
        ("openai:gpt-6-luna", False),  # not measured
        ("openrouter:anthropic/claude-haiku-5.5", True),
        ("openrouter:google/gemini-3.5-flash", False),
        ("openrouter:qwen/qwen3-vl", False),
        ("nvidia:nvidia/nemotron-3.5-super-vl-120b-a12b", False),
        ("ollama:qwen3-vl:8b", False),
        ("fake:x", True),
    ],
)
def test_only_providers_measured_with_several_images_get_them(spec, several):
    assert takes_several_images(get_provider(spec, Config())) is several


def test_config_default_and_bounds(tmp_path, monkeypatch):
    monkeypatch.delenv("FREEFALL_MOTION_FRAMES", raising=False)
    config = tmp_path / "config.toml"
    config.write_text("", encoding="utf-8")
    assert load_config(config).motion_frames == Config().motion_frames == 3
    for bad in (0, 5):
        config.write_text(f"motion_frames = {bad}\n", encoding="utf-8")
        with pytest.raises(ConfigError, match="motion_frames"):
            load_config(config)


def brain_with(frames, motion_frames=3, frames_per_turn=1, provider=None):
    ring = FrameRing(8)
    for f in frames:
        ring.push(f)
    return Brain(
        provider=provider or FakeProvider(script=['say "OK"\n']),
        decider=None,
        ring=ring,
        executor=Recorder(),
        gate=SafetyGate(None, platform="macos"),
        clock=SessionClock(),
        printer=lambda _: None,
        config=BrainConfig(
            guide=True, dry_run=False, max_turns=1, motion_frames=motion_frames, frames_per_turn=frames_per_turn
        ),
    )


def test_a_turn_on_a_moving_screen_sends_the_clip_newest_last():
    brain = brain_with(moving(n=6))
    asyncio.run(brain.run("Which way does the ball go?"))
    call = brain.provider.calls[0]
    assert call["images"] == 3
    assert "write every X Y for image 3" in call["messages"][1].content


@pytest.mark.parametrize(
    ("frames", "motion_frames"),
    [
        ([Frame(shot(100), W, H, 4.0 + 0.5 * k) for k in range(3)], 3),  # a still screen
        (moving(n=6), 1),  # motion frames off
    ],
)
def test_a_still_screen_or_motion_off_sends_one_frame(frames, motion_frames):
    brain = brain_with(frames, motion_frames=motion_frames)
    asyncio.run(brain.run("Explain the screen"))
    assert brain.provider.calls[0]["images"] == 1
    assert "Motion:" not in brain.provider.calls[0]["messages"][1].content


def test_frames_per_turn_above_one_keeps_its_own_frames():
    brain = brain_with(moving(n=6), frames_per_turn=2)
    asyncio.run(brain.run("Explain the screen"))
    assert brain.provider.calls[0]["images"] == 2
    assert "Motion:" not in brain.provider.calls[0]["messages"][1].content


def test_a_provider_without_several_images_gets_one_frame():
    provider = FakeProvider(script=['say "OK"\n'])
    provider.multi_image = False
    brain = brain_with(moving(n=6), provider=provider)
    asyncio.run(brain.run("Explain the screen"))
    assert provider.calls[0]["images"] == 1


def test_a_frame_that_does_not_decode_keeps_the_turn_on_one_frame():
    frames = moving(n=3)
    frames[0] = Frame(b"not a jpeg", W, H, frames[0].t)
    brain = brain_with(frames)
    asyncio.run(brain.run("Explain the screen"))
    assert brain.provider.calls[0]["images"] == 1


def test_clip_images_caption_each_image_and_leave_a_single_frame_alone():
    frames = moving(n=3)
    assert clip_images([], frames[2]) == [frames[2]] and frames[2].caption == ""
    clip = clip_images(frames[:2], frames[2])
    assert [f.caption for f in clip] == [
        "Image 1: 0.5 s before image 3, same size",
        "Image 2: 0.2 s before image 3, same size",
        "Image 3: the current screen; every X Y is for this image",
    ]
    assert frames[2].caption == ""  # the ring's frame is not changed


def test_providers_send_each_caption_right_before_its_image():
    from freefall.providers import anthropic, gemini, openai_compatible, openai_responses
    from freefall.providers.base import Message

    clip = clip_images(moving(n=3)[:1], moving(n=3)[2])
    msgs = [Message("system", "s"), Message("user", "ctx")]
    blocks = anthropic.build_payload("claude-haiku-5-5", msgs, clip, 100)["messages"][-1]["content"]
    assert [b["type"] for b in blocks] == ["text", "image", "text", "image", "text"]
    assert blocks[0]["text"].startswith("Image 1:") and blocks[-1]["text"] == "ctx"
    parts = gemini.build_payload(msgs, clip, 100, None)["contents"][-1]["parts"]
    assert ["text" if "text" in p else "image" for p in parts] == ["text", "image", "text", "image", "text"]
    parts = openai_compatible.build_payload("m", msgs, clip, 100)["messages"][-1]["content"]
    assert [p["type"] for p in parts] == ["text", "image_url", "text", "image_url", "text"]
    items = openai_responses.inputs(msgs, clip)[-1]["content"]
    assert [p["type"] for p in items] == ["input_text", "input_text", "input_image", "input_text", "input_image"]
    # One uncaptioned frame: the payload is as before.
    one = anthropic.build_payload("claude-haiku-5-5", msgs, [moving(n=3)[2]], 100)["messages"][-1]["content"]
    assert [b["type"] for b in one] == ["image", "text"]
