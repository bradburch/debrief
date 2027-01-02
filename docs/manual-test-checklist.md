# Debrief manual verification checklist

Run after any change to CaptureKit or the coordinator. Build: `./scripts/make-app.sh && open Debrief.app`.

1. **Permissions**: first launch prompts for Microphone and Notifications; starting a
   recording may prompt to record system audio — System Settings lists this under
   Privacy & Security > Screen & System Audio Recording (grant, relaunch).
2. **Detection**: start a test meeting (meet.google.com in a browser, mic on). Within ~15s
   the menu-bar icon becomes a phone, the popover shows "Call detected", and a
   notification pops up (first run: grant the notification permission prompt). Clicking
   the notification's **Record** button starts recording; clicking the notification body
   does NOT. Leaving the meeting without recording clears the notification.
3. **Recording**: click Record. Speak; confirm the "You" level bar moves. Have the other
   side speak (or play audio); confirm the "Them" bar moves. Both bars moving = both
   streams healthy.
4. **Silent stream warning**: mute system audio for 60s+ while recording; a yellow warning
   appears in the popover.
5. **Auto-stop on call end**: while recording a detected call, leave the meeting (close the
   tab / hang up) without touching Debrief. Within ~15s the recording stops and finalizes
   on its own. Conversely, staying in the call must NOT auto-stop (the per-process mic
   probe must not count Debrief's own capture). Metadata typed into the stop form after
   hanging up may be cut short by auto-stop (~10-15s window); sessions can be renamed
   afterwards.
6. **Stop & Debrief**: fill Company/Round, click Stop & Debrief. Recording goes idle at once
   and a job row runs Transcribing → Saving → Coaching before reporting the finished debrief
   (dismissable). Session appears in the main window with a transcript where your words are
   YOU and theirs are THEM, with sane timestamps.
7. **Debrief**: with a valid API key in Settings, the debrief appears with scores, tags,
   highlights (click one — transcript scrolls), and action items.
8. **No key**: remove the API key; record a short session; it stays "coaching…/failed" and
   Settings → Retry pending debriefs completes it after re-adding the key.
9. **Crash recovery**: start a recording, `kill -9` the Debrief process mid-call, relaunch.
   The popover offers recovery; recovering produces a session from the partial audio.
10. **Audio deletion**: with "Keep raw audio" off, confirm the recordings folder (default
    `~/Library/Application Support/Debrief/recordings/`, or wherever Settings → Data
    locations points it) is empty after a successful debrief. Then, with "Keep raw audio" on
    (relaunch) and an export folder set, record again and delete that session: its recording
    folder and its exported `.md` both go, and every other session's stay.
11. **Regenerate with criteria**: open a session, paste text into "Grading criteria for
    this interview", click Regenerate; the new debrief reflects the criteria. Reopen the
    session — the criteria text is still there.
12. **Local LLM provider**: Settings → provider "Local / OpenAI-compatible" + running
    Ollama: debrief completes; stop Ollama: session marks failed, retry works after restart.
13. **Custom round type**: drop `take_home_review.md` into the prompts folder: "Take Home
    Review" appears in the round picker; delete the file: existing sessions of that type
    still debrief (base rubric only).
14. **Calendar pre-fill**: Settings → Calendar pre-fill: with no calendar selected
    (or access not yet granted), Debrief falls back to `upcoming.json` — with an
    `upcoming.json` in Application Support, start a recording: "From calendar" lists
    the entries, and choosing one fills company, round type, and notes. With both the
    file absent and no calendar selected, the menu is hidden and typing a company by
    hand works as before.
15. **Calendar grant + picker**: Settings → Calendar pre-fill, click "Grant calendar
    access": macOS shows its own permission dialog listing every calendar on the Mac
    (including a Google account added in System Settings, if any). After allowing,
    the section switches to a calendar Picker and a status line ("Granted"); pick a
    calendar with an upcoming interview on it and the status line reports how many
    are visible. Start a recording: "From calendar" now lists entries sourced from
    the chosen calendar (title, notes, and any recognizable round type), with no
    network activity involved — this is a local read of macOS Calendar. Denying the
    prompt (or Privacy & Security > Calendars later) leaves the section showing
    "Denied" and Debrief keeps using `upcoming.json`.
16. **Continuity/cellular calls** — *root cause found and fixed 2026-07-29; this item is
    now a regression test.* History: during a Continuity cellular call (an iPhone call
    answered on the Mac) the "Them" bar never moved and the caller was absent from the
    transcript, while Zoom/Meet/browser calls captured fine. Diagnosis from a live call:
    ScreenCaptureKit delivered `sys-*.wav` chunks at full rate and correct length, every
    sample bit-exact zero. The control was free — of 26 recordings on disk, 20+ had
    healthy `sys` RMS (0.03–0.09) and only the Continuity ones were silent, so capture
    was not broken generally.

    The cause was structural, not a bug: `SCContentFilter(display:excludingWindows:)`
    scopes capture to audio from *windows on that display*, and a Continuity call is
    voiced by a windowless system daemon. It was never in the mix SCK was faithfully
    delivering. No `SCStreamConfiguration` change reaches it. `SystemAudioRecorder` now
    uses a **CoreAudio process tap** instead, which scopes by what reaches the output
    device; against the same live call it tracked speech at -15 dB and gaps at -80 dB
    while SCK wrote zeros.

    To regression-test, record a Continuity cellular call and confirm the "Them" bar
    moves and the caller appears in the transcript. If it looks silent again, the
    fastest triage is the chunks themselves rather than the UI — a full-length `sys`
    chunk of pure zeros means the tap is delivering but empty, a missing or short chunk
    means it isn't delivering at all:

    ```sh
    python3 - <<'EOF'
    import array, glob, math, os, wave
    d = max(glob.glob(os.path.expanduser(
        "~/Library/Application Support/Debrief/recordings/*")), key=os.path.getmtime)
    for f in sorted(glob.glob(os.path.join(d, "*.wav"))):
        w = wave.open(f, "rb"); n, sw = w.getnframes(), w.getsampwidth()
        a = array.array({2: "h", 4: "f"}[sw]); a.frombytes(w.readframes(n))
        rms = math.sqrt(sum((v / (32768.0 if sw == 2 else 1.0)) ** 2 for v in a) / len(a)) if len(a) else 0
        print(f"{os.path.basename(f):14s} {n/w.getframerate():5.1f}s "
              f"{'SILENT' if rms == 0 else f'rms={rms:.5f}'}")
    EOF
    ```

    Also worth checking here, since the tap replaced SCK: **auto-stop still works.** The
    old SCK path ran through `com.apple.replayd`, which held mic input for the whole
    recording and had to be denylisted in `DetectionProbes` or `callLikelyEnded` never
    fired. The tap runs in-process, so `getpid()` self-exclusion covers it — confirm a
    call still auto-stops after it ends rather than recording indefinitely.
17. **Interview types (Settings)**: the pane lists every round type, with "Transcript only"
    under `Mock Interview`. Check each path the unit tests can't reach:
    - **New type…** → name it "Take Home Review", confirm the caption reads "Saved as
      take_home_review.md", save, and confirm it appears in the picker when tagging a
      recording. Re-open **New type…** and type the same name: Save must stay disabled
      (collision), as it must for a name with no usable characters ("!!!").
    - **Duplicate** a scored type, save, and confirm the copy is independently editable.
    - **Delete** an unused type: confirms, then disappears. Delete one that a recording
      uses: blocked with a count, and the type survives. Deleting is only ever a prompt
      file — recordings already tagged with it keep their tag.
    - **Transcript only** checkbox: tick it on a scored type, save, reopen — the marker
      persists and is not duplicated in the prompt text. Untick it and the body survives.
    - Record a short session tagged `Mock Interview`: it transcribes, the session shows
      "transcript only" instead of a debrief, and **no API call is made** (watch the
      Pipeline tab, and confirm Settings > "Retry pending debriefs" reports "All caught
      up" rather than queueing it). "Re-run debriefs on current rubric" must skip it too.
18. **Claude subscription provider**: Settings > Coaching model > "Claude subscription
    (Claude Code CLI)". The pane should confirm the resolved binary path in green; if it
    shows the orange not-found warning, set the path explicitly. Then record a short
    session and confirm a debrief appears with scores on the round's real dimensions.
    Specific things to check, because the CLI path has no JSON schema behind it:
    - **Scores use the round type's dimensions**, not invented keys. Wrong keys mean the
      prose contract failed and the session should have been left `failed`, not stored.
    - **Launch the app from Finder, not a terminal**, at least once. A Finder-launched app
      inherits a minimal PATH, so a CLI found via a shell may be invisible to the bundle —
      that is exactly the failure `ClaudeCodeCLIClient.defaultSearchPaths()` guards.
    - **"Re-run debriefs on current rubric" across several sessions** — subscription rate
      limits are session-windowed, so watch for throttling that the metered API wouldn't hit.
      Failures here should leave sessions retryable, never block finalize.
    - **No new session file** for the debrief under `~/.claude/projects`: the CLI must not
      keep its own copy of the transcript.
    - Sign out of the CLI (`claude` logout) and confirm a debrief fails cleanly and stays
      retryable rather than hanging.
19. **Record while the last debrief is still running** — the concurrency change, and the one
    thing unit tests can only approximate. Record a short call, click Stop & Debrief, and
    **immediately start a second recording** while the first still shows a job row
    ("Acme — Transcribing…") in the popover and the main-window bar. Both surfaces must show
    the recording state and the job at the same time; the menu-bar icon stays the red record
    dot while recording and falls back to the hourglass once you stop with a job still going.
    Then check what actually matters:
    - **The two transcripts are not swapped.** Say something unmistakable and different in
      each call ("banana banana" in the first, "helicopter helicopter" in the second) and
      confirm each phrase lands in its own session, on the right speaker track. Both sessions
      have a `mic-0000.wav`, so a cache regression shows up exactly here.
    - **The first session's tail does not contain the second's opening.** Start the second
      call the instant the first stops, and have the *other side* speak first in it. Then read
      the END of session one's transcript: any of the second call's THEM audio appearing there
      means a second capture opened while the first was still being torn down — the failure
      mode that ordering `recordingPhase = .idle` after the recorder stops exists to prevent,
      and the one a swapped-transcript check alone would not catch.
    - Both sessions appear in Sessions with their own company, duration, and debrief, and the
      list refreshes on its own as each job finishes.
    - Recover an old directory from the recovery prompt *while* a recording is in progress:
      allowed now, and it must not disturb the live recording. The prompts stay in the popover
      while recording — they are rendered above the recording/idle branch, not inside the idle
      one, so hitting Record must not make them disappear.
20. **Quit with work in flight**: both states now prompt, and they are different prompts.
    - *Mid-debrief*: stop a recording and quit (popover Quit, ⌘Q from the main window, or the
      Dock) while the job is still running. Debrief must ask before quitting; "Wait" cancels
      the quit, "Quit anyway" exits and the next launch offers the audio for recovery rather
      than losing it. Quitting with only *finished* job rows showing must not prompt.
    - *Mid-recording*: quit while a recording is in progress, without stopping it. The alert
      must say a recording is in progress and offer "Keep recording" / "Quit anyway" — this
      quit loses the chunk still buffered in memory (up to ~30s) and the typed company/notes,
      so a silent exit is the expensive one. "Quit anyway", then relaunch: the chunks already
      flushed must be offered for recovery.
    - *Both at once*: start a second recording while the first is still finalizing, then quit.
      One combined alert, naming both.
    - Finally: after a debrief that has already landed in the DB, relaunch and confirm the
      session is **not** offered for recovery a second time (the session id stamped into
      `manifest.json` is what prevents the duplicate). This part needs **Settings → Audio →
      "Keep raw audio after transcription"** on (and a relaunch to take effect) — with it off
      the whole session directory is deleted on success, so there is nothing left to re-offer
      and the stamp is never exercised.
21. **Idle level meters in the popover**: the menu-bar popover now shows detection state and
    both level meters in *every* phase, not just while recording — the point is to catch a
    dead capture path before an interview rather than after one.
    - With nothing recording, open the popover and speak. "You" must move within a second or
      so, and the header must read "No call detected" (or "Call detected" if one is live) —
      never a blank space, which is ambiguous between no call and broken detection.
    - Play audio through the output device. "Them" must move. This is the meter that matters:
      a system tap that runs and delivers digital silence is the failure that shipped, and a
      flat "Them" bar against audible sound is exactly what it looks like.
    - **Close the popover and confirm the macOS mic indicator goes out.** Monitoring holds the
      real input device, so a stuck indicator means the streams were not released — check for
      an orange dot in the menu bar with the popover shut and nothing recording.
    - Press Record straight from the popover (the case where the monitor and the real
      recorders race for the same device): recording must start normally, the meters must keep
      moving, and the resulting `mic-*.wav` / `sys-*.wav` must contain real audio, not zeros.
      Item 16's RMS script is the check.
    - Confirm no session directory appears under `recordings/` from monitoring alone, and that
      the next launch offers no recovery prompt for a call that never happened.
    - **Stop a recording from inside the popover, without closing it.** The meters must come
      back to life within a second or so. They are fed by the session while recording and by
      the monitor while idle, and nothing but the popover's own tick hands them back — this
      is the case where they used to go dark until the popover was closed and reopened.
    - Deny **Microphone only** in System Settings, relaunch, and open the popover. The
      message must name just that half — "Mic level unavailable — check Microphone
      permission" — and **"Them" must still move** when audio plays: the two streams are
      separate permissions, and a refused mic must not blind the system meter. Deny both to
      see the combined message. In every case `recordingPhase` must stay idle — opening the
      popover must never report a *recording* failure.
    - With a permission still denied, leave the popover open for a minute. There must be no
      repeated permission prompts or device churn: one attempt is made per popover open.
      Grant the permission, close the popover and reopen it — the meter must now work, and
      the message must be gone.
    - Play audio, then stop it abruptly, and watch "Them" with the popover still open. It
      must fall back to zero within a couple of seconds (the 0.75s threshold is sampled on a
      1s tick, so ~1.75s is the honest worst case) rather than staying stuck at its last
      reading — the tap stops delivering callbacks entirely when the output goes quiet, so a
      latched bar claims audio that is not playing.
    - **The same check while recording, on both surfaces.** Start a recording, play audio,
      stop it, and watch "Them" in the popover *and* in the main window's recording bar. Both
      must fall back to zero on the same timing. This is the case that matters most — it is
      mid-interview that someone glances at "Them" to confirm the other side is still being
      captured — and neither view can correct itself, because the failure is the absence of
      the callbacks that would make it redraw.
    - "You" must NOT drop to zero when you stop talking: the mic streams continuously, so a
      quiet room is a low bar, not a stale one. A "You" bar that snaps to zero in silence
      means the expiry was wrongly applied to the mic.
22. **Input device changes mid-call**: start a recording on the built-in mic and speak, then
    connect AirPods (or plug in a USB mic and make it the default input) and keep speaking,
    then disconnect them and speak again. "You" must recover within a second or two of each
    switch. After stopping, run item 16's script: the `mic` chunks must add up to the same
    length as the `sys` chunks to within about a second, and speech from after each switch
    must appear in the transcript at the right time relative to "Them". Then repeat on a Mac
    with no other input by unplugging the only mic: "You" drops to zero, "No audio on mic
    stream for 60s" appears after a minute, and plugging it back in resumes the track. The
    unit tests drive this logic with a fake input; only this checks that macOS really
    announces the change and that the reopened engine is on the new device.
