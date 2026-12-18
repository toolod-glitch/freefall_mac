"""Outskill fix (18 Dec 2026): arrow call-outs are separate presses, in order."""

from freefall import instant


def lines(text):
    intent = instant.match(text, platform="macos")
    return None if intent is None else instant.plan(intent, 1280, 800)


def test_demo_callout_is_four_presses():
    assert lines("left, down, left, up") == ["press left", "press down", "press left", "press up"]


def test_press_with_arrows_is_a_sequence_not_a_chord():
    assert lines("press left down left up") == ["press left", "press down", "press left", "press up"]


def test_and_then_and_punctuation():
    assert lines("Left and then down.") == ["press left", "press down"]
    assert lines("up") == ["press up"]


def test_real_chords_stay_chords():
    assert lines("press cmd+left") == ["press cmd+left"]
    assert lines("press shift+up") == ["press shift+up"]
    assert lines("press left") == ["press left"]


def test_other_words_go_to_the_model():
    assert instant.match("left the meeting", platform="macos") is None
    assert instant.match("go down to the bottom", platform="macos") is None
    assert instant.match(" ".join(["left"] * 31), platform="macos") is None


# Outskill fix (18 Dec 2026): the keyboard tip when the game is on screen but not named in the task.
from freefall.brain import prompt  # noqa: E402
from freefall.types import Frame  # noqa: E402


def _frame(meta):
    return Frame(jpeg=b"", width=1280, height=800, t=0.0, meta=meta)


def test_game_window_title_triggers_keyboard_tip():
    f = _frame({"windows": [{"app": "Google Chrome", "title": "2048 • Play the Free Online Game"}]})
    assert prompt._game_on_screen(f, None)


def test_window_bounds_of_2048_pixels_do_not_count():
    f = _frame({"windows": [{"app": "Finder", "title": "Downloads", "bounds": [0, 0, 2048, 1152]}]})
    assert not prompt._game_on_screen(f, None)


def test_recent_words_naming_the_game_count():
    assert prompt._game_on_screen(_frame({}), ["Can you go to 2048 and follow my instructions?"])
    assert not prompt._game_on_screen(_frame({}), ["Open Gmail and write to marketing"])


# Outskill fix (18 Dec 2026): a model's `open "play2048.co"` is SENT to the app as the https page,
# not as an app called play2048.co. The parser itself stays as upstream (Rust parity fixture).
from freefall.commands import LineParser  # noqa: E402
from freefall.server.dispatch import open_line  # noqa: E402


def _sent(line):
    cmds = [c for c in LineParser(1280, 800).feed(line + "\n") if getattr(c, "verb", None)]
    return open_line(cmds[0])


def test_bare_domain_is_sent_as_https_link():
    assert _sent('open "play2048.co"') == 'open "https://play2048.co"'
    assert _sent('open "mail.google.com/mail/u/0/#inbox"') == 'open "https://mail.google.com/mail/u/0/#inbox"'


def test_apps_files_full_links_and_other_verbs_unchanged():
    assert _sent('open "Safari"') == 'open "Safari"'
    assert _sent('open "Notes.app"') == 'open "Notes.app"'
    assert _sent('open "invoice_07.pdf"') == 'open "invoice_07.pdf"'
    assert _sent('open "https://example.com"') == 'open "https://example.com"'
    assert _sent("press left") == "press left"
