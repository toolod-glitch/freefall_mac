# Changelog

All notable changes to freefall_mac, Outskill's fork of [Freefall](https://github.com/walidboulanouar/freefall). For Freefall's own release history, see the [upstream releases](https://github.com/walidboulanouar/freefall/releases).

## freefall_mac 0.3.0-outskill.1 (18 December 2026)

First release of the fork, based on Freefall 0.3.0 (upstream commit `8fc22dd`). Every change below has tests: `tests/test_outskill_*.py`, `tests/test_motion_frames.py`, and the new Swift test files under `app/Tests`.

### Setup and permissions

- NVIDIA is a provider in onboarding, with `nvidia/nemotron-3.5-super-vl-120b-a12b` filled in. The key is stored in the login Keychain as `NVIDIA_API_KEY` and passed only to the brain the app starts.
- With NVIDIA in the list, a free key works from the first screen, so there is no need to Skip into Demo mode, where nothing is clicked.
- All permissions are on one page. When macOS needs the app restarted, **Restart Freefall now** reopens it on the same step instead of the app closing.
- Optional Input Monitoring, so a run stops the moment you move the mouse or press a key.
- Drive mode asks for consent the first time it is chosen.
- When macOS refuses a permission after a rebuild although its switch looks on, the permissions page can reset it (`PermissionReset`).

### Model choice

- Whichever key you paste, the app picks the model that did best in our tests. For the free NVIDIA key that is Nemotron 3.5 Super VL, which finished 25 of 25 test tasks.
- Connections to the model servers are opened when a session starts and when you start to talk, which saves about 0.1 to 0.2 s on the first step (`providers/warmup.py`).

### Voice

- The voice step checks for an on-device speech model already on the Mac and says when it is ready.
- Live voice keeps going between steps, ignores short fillers such as "mm-hm", and switches task on corrections such as "no wait, the other one". Saying only "stop" stops the work, like Esc twice.
- Spoken key presses and scrolls run as instant commands, and the same action is not run twice within 1.5 s.

### Drive

- Called-out moves are pressed exactly once, in order: 11 moves in about 0.4 s in our test, where 0.3.0 repeated them for about half a minute.
- Clicks land on busy web pages (`WebClick`). On pages with animated ads, clicks are no longer refused as stale: only changes under the pointer block a click.
- When the screen moved in the last second, the planner also gets one or two earlier frames, so it can tell which way things are moving. A still screen costs nothing extra (`brain/motion.py`).

### Guide

- Numbered step badges on every visible target the answer mentions, and several pointers at once.
- Guide marks and the companion overlay show up in screen recordings. On by default; `defaults write ai.freefall.app overlayInRecordings -bool false` hides them again.

### App

- A minimized window comes back with one click on the menu-bar icon.
- The command box can be resized, sits in the top-right corner of the screen, and gives keyboard focus back to the app you were using.
- The app is named freefall_mac; the bundle id stays `ai.freefall.app`, so permissions already granted keep working.
- Optional demo typing for screen recordings, off by default (`defaults write ai.freefall.app demoTyping -bool true`).

### Updates

- The built-in update check is off, because the official Freefall installer would replace the fork. "Check for Updates" says that new versions come from [github.com/toolod-glitch/freefall_mac](https://github.com/toolod-glitch/freefall_mac).

### Documentation

- New README for the fork, with Freefall's documentation kept as a reference section.
- `.env.example` lists `NVIDIA_API_KEY` first and explains that the app keeps keys in the Keychain and that `.env` is never committed.

### Known limitations

- Gmail and other busy web apps: compose can reopen instead of filling in the recipient.
- Multi-step browsing on GitHub Trending can loop back to the list.
- Playing 2048 on its own stalled at about 120 points in our test.
- Guide marks can land one row off.
- macOS may ask more than once for access to the saved key.
