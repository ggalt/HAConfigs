# Voice reminders: plan

Goal: Alexa-style reminders on the Home Assistant voice satellites (Kitchen Echo,
Waveshare panel). Plan written 2026-12-11. Phases 0 to 5 done the same day; the Phase 6 options chosen ("about" read-back, pausing the panel's music, asking "When should I remind you?") done by 2026-12-12.

**Where things stand (paused 2026-12-12):** everything is deployed and pushed. Waiting on the user's live tests:
- "Alexa, remind me to call mom" → answer the question (the answer path has not been heard live yet).
- A panel reminder while music plays (pause and resume).
- A real arrival home with a pending "when I get home" reminder.
- The restart catch-up (needs an HA restart; ask first).

Nothing else is planned. Possible next items: "skip the next one" for repeating reminders, and "when I leave".

## 1. Decisions (2026-12-11)

| Question | Decision |
|---|---|
| Who reminders are for | One shared household list. No "remind Jen to…" |
| Where a timed reminder goes off | The satellite that heard the request |
| Fallback | That satellite unavailable → the other satellite. Nobody home → phone notification (`notify.mobile_app_statler`) instead |
| How it sounds | A chime, then the reminder spoken twice (Alexa style) |
| Features | One-time (absolute and relative times), recurring, list / cancel / change, snooze ("remind me again in 10 minutes"), location-based ("when I get home") |
| "When I get home" | Phone notification on arrival, then an announcement on the Kitchen Echo a minute or two later |
| Home zone | Fix `zone.home`, which is in the wrong place (see Phase 0). It is not the custom "AtHome" zone |
| Approach | **Home Tasks** (Marketplace) stores and schedules reminders. Our own sentences and automations in this repo provide the voice side, deterministically, like every other voice command here. No LLM in the path |

## 2. What exists today

- **Home Assistant 2026.12 has no native reminders.** Built-in timers live on the satellite and are lost on restart. The to-do intents (`HassListAddItem`) take no due date; community posts say a core PR to add one was closed.
- **What happens now:**
  - "remind me to call mom in 20 minutes" matches the built-in `HassStartTimer`. It becomes a timer that, when it ends, runs "remind me to call mom" as a command.
  - "remind me to take out the trash at 5 pm" and "what are my reminders" match nothing locally, so they go to the Groq agent, which can't do them.
- **Satellites:** both support `ANNOUNCE` and `START_CONVERSATION` (supported features 3).
- **People and presence:** one person, `person.george_galt`, tracked by `device_tracker.ggiphonexs` (Statler, GPS) and the iPad.
  - It has shown `not_home` since 2026-12-09, because `zone.home` holds nobody.
  - The custom zone "AtHome" (`zone.home_2`) does see the phone.

### Options considered

| Option | Verdict |
|---|---|
| **Home Tasks** (L3t4l3s/home-tasks, v2.5.3, Marketplace default catalog, ~2,000 downloads, updated 2026-11) | **Chosen** as the store and scheduler, for the reasons below |
| **Fiendishly Good Reminders** (fiendishly-delicious) | The closest match to Alexa: deterministic, with snooze, skip and cancel confirmation. But one release (2026-09-07), 2 stars, no license, and no commits since. Too risky to depend on; its sentence and response design is a good reference |
| **Alarms & Reminders** (dalekcoffee) | v0.2, 0 stars, and the conversation agent does the work through LLM tools. Rejected: it fails when Groq is down, and LLM time arithmetic is unreliable |
| **Build the store ourselves** (a to-do list plus our own timers) | Possible, but persistence, recurrence and restart handling are what Home Tasks already does well |
| **LLM tool on the Groq agent** | Rejected as the main path (as above). Possible later as a fallback for unusual phrasings (Phase 6) |

Why Home Tasks:
- `todo.*` entities and a dashboard card.
- Recurrence: every N days or weeks, weekdays, the nth weekday of the month, yearly, with an end date or count.
- `home_tasks.add_task_from_text` parses "tomorrow at 5 p.m.", "on Friday at 9", "next Monday", "in 3 days", "at noon" and "on 5 October" off the end of a sentence.
- A `home_tasks_task_reminder` event fires at the exact moment, from an `async_call_later` timer per reminder.
- `get_tasks`, `update_task` and `complete_task` actions.

### Home Tasks gaps we must cover (from its v2.5.3 source)

1. **Missed reminders are dropped silently.** A timer whose moment passes while HA is down is skipped ("already past — silent miss"). We add a catch-up on startup.
2. **No minutes or hours in the parser.** It reads days, weeks, months and years ("in 3 days") but not "in 20 minutes" or "in 2 hours". We work those out ourselves.
3. **No recurrence in the parser.** "Every Sunday at 9 pm" has to be read by our sentences and passed as `recurrence_*` fields.
4. **A bare hour is read as 24-hour time.** "At 7" means 07:00. Alexa means the next 7 o'clock, so we resolve am/pm ourselves when it isn't given.
5. **It has no idea of location or of which satellite asked.** We keep both in the task's notes, or as a tag.

## 3. Design

```
voice ──▶ voice_commands/reminders.yaml (conversation triggers, local)
              │ parse: custom_templates/reminders.jinja
              ▼
          script.reminder_add (packages/reminders.yaml)
              ▼
          Home Tasks list "Reminders" (todo.reminders)
              │ home_tasks_task_reminder event, at the due moment
              ▼
          automation "Reminder: announce" (packages/reminders.yaml)
              ├─ satellite from notes, available? → assist_satellite.announce
              │   (chime + "Reminder: X. Reminder: X.")
              ├─ unavailable → the other satellite
              ├─ nobody home → notify.mobile_app_statler
              └─ one-off → complete the task. Recurring → complete, which
                 advances it to the next occurrence
```

- **List:** a native Home Tasks list named "Reminders", not linked to AnyList. Default reminder offset `0` (at the due moment), so every task with a due time fires an event.
- **Task fields:**
  - **title:** the reminder text, turned round ("my pills" → "your pills"), as Alexa reads it back.
  - **due_date / due_time:** when it goes off.
  - **recurrence_\*:** repeating reminders, with `recurrence_anchor: due` so a late completion doesn't shift the series.
  - **notes:** `satellite: assist_satellite.…` (the device that heard it). A tag `on_arrival` marks location reminders, which have no due date.
- **State helpers** (`packages/reminders.yaml`): `input_text.reminder_last_title` and `input_text.reminder_last_satellite`, for "remind me again".
- **The Groq agent:** add "reminders" to the system prompt's list of things it can't do (voice-assistant-llm `ha/system_prompt.jinja`). A reminder phrasing we don't match then gets "Sorry, I didn't catch that. Please try again." rather than an invented answer.

### Sentences (first draft; conversation-trigger wildcards)

| Feature | Examples |
|---|---|
| Set, absolute | "remind me to {task} at 5 pm", "… tomorrow at 9", "… on Friday at 6:30", "… on December 20th at noon", "remind me at 5 pm to {task}", "set a reminder to {task} at …" |
| Set, relative | "remind me to {task} in 20 minutes / in an hour / in half an hour / in 2 hours / in 3 days" |
| Set, recurring | "remind me to {task} every day / every weekday / every weekend / every Sunday / every Monday and Thursday at …", "… on the 1st of every month at …", "… every other week…" |
| Set, location | "remind me to {task} when I get home" |
| No time | "remind me to {task}" → "When should I remind you?". This needs a follow-up turn (Phase 6); until then it answers "Sorry, I need a time, like: remind me to call mom at 5 pm." |
| List | "what are my reminders", "what reminders do I have [today / tomorrow / this week]", "do I have any reminders" |
| Cancel | "cancel / delete / remove my {name} reminder", "cancel the reminder to {name}", "cancel all my reminders" |
| Change | "change / move my {name} reminder to {when}" |
| Snooze | "remind me again in 10 minutes", "snooze [for N minutes]" (defaults to 10 minutes, and to the last reminder that went off) |

- **How a request is parsed:** our trigger takes `{task}` and `{when}` apart. Times in minutes or hours, recurrence and am/pm are resolved in `reminders.jinja`. Absolute dates are left to `add_task_from_text`, which reads them off the end of "task + when".
- **Speech-to-text variants to accept:**
  - "remind me too", "remind me 2"
  - "5 p.m.", "5.30 pm", "five o'clock"
  - "everyday" as one word
- **Clashes to check:**
  - "remind me to … in N minutes" must win over the built-in `HassStartTimer` sentence. It will: conversation triggers run first.
  - "snooze" and "stop" mustn't collide with `music_playback.yaml`. They don't today: "stop" is the music stop, and reminders don't need it, since an announcement is short.

## 4. Phases

### Phase 0: Prerequisites (done 2026-12-11, except the card)
- [x] **Fixed `zone.home`.** HA's home location was about 7 km from the house; the custom "AtHome" zone was right but **passive**, so it never marked anyone home.
  - Moved the home location to AtHome's position (websocket `config/core/update`), radius 100 m. No restart needed.
  - Deleted "AtHome" (`zone.home_2`); nothing used it.
  - `person.george_galt` now shows `home` (2026-12-11).
- [x] **Installed Home Tasks** v2.5.3 from the Marketplace (websocket `marketplace/repository/install`). No restart was needed. Read the release notes before any update.
- [x] **Created the native list "Reminders"** (config entry `01M9K88BYE2GB6C6VFVQ719TAZ`). Entities: `todo.reminders`, `calendar.reminders_calendar`, `sensor.reminders_open_tasks`, `binary_sensor.reminders_overdue`.
  - No list-wide default reminder was set: it is only in the card editor. `script.reminder_add` passes `reminders: "0"` on every task instead.
- [x] **Tested the event.** A task due 2 minutes ahead with `reminders: "0"` fired `home_tasks_task_reminder` at exactly the due second (14:13:00).
  - Payload: `entry_id`, `task_id`, `task_title`, `list_name`, `due_date`, `due_time`, `notes` (with our `satellite: …` line intact) and `reminder_offset_minutes`.
- [x] **Tested the parser.** `add_task_from_text` "take out the trash tomorrow at 5 p.m." returned title "Take out the trash", due tomorrow 17:00, `details` "due tomorrow at 17:00".
  - It capitalizes the title, so lowercase it before speaking.
  - Its `details` uses 24-hour time, so build our own spoken confirmation.
- [x] **Cleanup.** Home Tasks has no delete action: remove tasks with `todo.remove_item` (by uid or title).
- [ ] Decide where the dashboard card goes: an HA dashboard, and optionally the Waveshare panel later.

### Phase 1: One-time reminders and the announcement (done 2026-12-11)
- [x] `custom_templates/reminders.jinja`, `reminder_parse(request, now_iso)`:
  - reads "in N minutes/hours/days", "in an hour and a half", times ("at 5", "5:30 p.m.", "17:30", "noon"), parts of the day, days and dates, in either order and before or after the task;
  - turns the wording round;
  - formats the reply ("today at 5 PM", "on Friday, December 18 at 9 AM").
  - The bare-hour rule changed after testing: a bare 12 or 1-5 is always noon/PM ("at 2" said at 3 PM is 2 PM tomorrow, not 2 AM).
  - Tested with ~40 sentences at three times of day through `POST /api/template`.
- [x] `packages/reminders.yaml`: `script.reminder_deliver`, the two `input_text` helpers, "Reminder: announce" and "Reminder: catch up after a restart".
- [x] `voice_commands/reminders.yaml`: one automation for all "remind me …" / "set a reminder …" requests.
- [x] The Groq agent's prompt lists reminders as handled locally (voice-assistant-llm 849640b).
- [x] Docs: CLAUDE.md, README.md.
- [x] Tested on both satellites (2026-12-11):
  - 1-minute reminders from the Kitchen Echo and the Waveshare panel went off at the exact second on the device that set them, and were completed.
  - "remind me to call mom" gives the "I need a time" statement and creates nothing.
  - An unavailable satellite falls back to the other one (logged).
  - **Found:** the panel can't play `assist_satellite.announce` (silent; the media player goes playing → idle in the same second). It now gets `tts.speak` on its media player, without a chime.
- [ ] Not yet tested:
  - the away path (phone notification). It needs `zone.home` empty; try it the next time you're out.
  - the catch-up after a restart. It needs an HA restart, which also clears voice timers; do it when convenient.
- [x] Feedback from the user (2026-12-11), fixed the same day:
  - **Repeat too soon.** The reminder is now said, then said again after 8 seconds (`gap` in `reminder_deliver`).
  - **No chime on the panel.** It now plays HA's announcement chime file on its media player before speaking.
  - **"at 3:55" without am/pm failed.** Whisper writes it "355"; "355", "3 55" and "1130" are now read as times.
  - **Found while testing:** reminders due together on both satellites played one after the other (queued mode). The script and automation now run in parallel; checked with two reminders due the same second.

### Phase 2: List, cancel, change (done 2026-12-11)
- [x] "What are my reminders [today / tomorrow / this week]", "what's my next reminder": up to five, soonest first, then "and N more" (`reminder_list_text`). Location reminders will be added with Phase 5.
- [x] Cancel by name (`reminder_find`):
  - matching: exact words > all words > first three letters (so "dennist bill" finds "pay the dentist bill") > any word except common verbs;
  - one match is removed and named;
  - several are named, with "say more of the name";
  - "cancel all my reminders" asks for "yes, cancel all my reminders" within 60 seconds (`input_text.reminder_confirm`).
  - The plan said an `input_boolean`; a timestamp in an `input_text` needed no timer.
- [x] Change: "move / change / reschedule my X reminder to <when>" and "… the reminder to/about X to <when>" (`reminder_reparse`, `home_tasks.update_task`). Only a day keeps the old time; only a time keeps the old day.
- [x] Tested end to end through "Local + LLM" as the Kitchen Echo: list, tomorrow, next, ambiguous cancel, misspelled cancel, move to a time, move to a day, cancel all with confirmation. A moved reminder went off once, at its new time.
  - Bugs found and fixed: Jinja turned `'\b'` into a backspace; an automation variable lost its datetime type; "the reminder to X to Y" split wrongly.
- [x] **Presence (found and fixed 2026-12-11):** `person.george_galt` also followed `device_tracker.george_galts_ipad`, which reports from ~3,900 km away, so each iPad update marked the person away and reminders went to the phone. The user had the iPad removed from the person (websocket `person/update`); only `device_tracker.ggiphonexs` (Statler) counts now, and the person shows `home`.

### Phase 3: Recurring
- [x] Parse every day / weekday / weekend, one or more named days ("every Monday, Wednesday and Friday", "on Sundays"), every other week / Tuesday, every N days / weeks / months, every morning / night, the Nth or last day of the month, the first Thursday of the month, and "every year on March 14" / "every December 20th" into `recurrence_*` fields. Default time 9:00 AM (Alexa asks; Phase 6). A bare hour follows the with-a-day rule (7-11 AM, 12-6 PM). A start day ("every Monday starting next week") is refused for now.
- [x] Optional end: "for 6 weeks" → `recurrence_end_date` (a month counts as 30 days), "10 times" → `recurrence_max_count`, "until March 1" → `recurrence_end_date`.
- [x] Completing an occurrence moves it to the next one and re-arms the reminder (tested with an hourly series).
- [x] List and cancel say "every Sunday at 9 PM" (kept in the task's notes as `repeat: ...`); "what's my next reminder" gives the next date. Cancel removes the series. "move my X reminder to 9:30" keeps the days and changes the time.
- [ ] "skip the next one": not done (optional).

**How a series runs in Home Tasks (v2.5.3):**
- Tasks are created with `recurrence_anchor: due` (the next occurrence is on the due grid, not counted from when it was completed) and `recurrence_time`.
- Completing a repeating task moves `due_date` to the next occurrence at once, but the task stays `completed` until it reopens at that moment. Its reminder is scheduled for the new due date, and fires even while the task is completed.
- `reminder_announce` completes the task after announcing it. If the reopen and the reminder fired at the same moment, our completion could hit a task that is still completed (a no-op: the series would reopen and stop advancing). So tasks get `recurrence_reopen_lead: 1`: they reopen a minute before they're due, and our completion advances them.
- `get_tasks` with `status: open` leaves out a completed repeating task, so list, cancel and change read `status: all` and keep tasks that are open or repeating (`_upcoming`).
- `get_tasks` (the service) returns only `recurrence_enabled`; the websocket `home_tasks/get_tasks` with `list_id` returns every `recurrence_*` field.
- `todo.remove_item` refuses a repeating task: switch `recurrence_enabled` off with `update_task` first.
- After a restart, Home Tasks skips missed reminders. The catch-up announces those due in the last 70 minutes and completes every older overdue repeating task, which moves it to its next future occurrence (due-anchored: missed slots are skipped).

### Phase 4: Snooze
- [x] The announcement stores the title, satellite and time (`input_text.reminder_last_title` / `_satellite` / `_at`). "snooze [it] [for 20 minutes]" (`voice_snooze_reminder`) or "remind me again [in an hour | later | at 5 pm]" (`voice_set_reminder`, a request starting with "again") within 30 minutes adds a one-off reminder, 10 minutes from now by default, via `script.reminder_snooze`. It goes to the satellite that heard "snooze", else the one where the reminder went off. If none went off in that time: "There's no reminder to snooze."
- [x] Snoozed tasks carry `snoozed: yes` in their notes; a second snooze removes the first one's pending reminder (no stacked copies).
- [ ] Not done: "snooze" while the reminder is still being said (the satellite isn't listening then; say the wake word first).

### Phase 5: "When I get home"
- [x] "remind me to X when I get home / when I'm home / as soon as I get home / when I get back" and "when I get home, remind me to X" create a task with no due date, notes `on_arrival: yes` (`reminder_parse` returns `arrival: 1`).
- [x] `automation.reminder_when_i_get_home` (`reminder_on_arrival`), on `person.george_galt` → `home`:
  - sends every open `on_arrival` task to `notify.mobile_app_statler` in one notification ("Welcome home. Reminders: ...");
  - waits 2 minutes, then says them on the Kitchen Echo (`script.reminder_deliver`);
  - completes them.
- [x] Guard against GPS flapping: only after at least 10 minutes away (from `unknown`/`unavailable` doesn't count, so not after a restart); mode `single`, so at most once per arrival.
- [x] Lists name them last ("... and call mom when you get home"); cancel finds them; "move" refuses them (cancel and set a new one).
- [ ] "when I leave": add only if wanted.

### Phase 6: Later options (separate decisions)
Chosen 2026-12-11: "ask When?" and "pause music", plus a fix to the "about" read-back. Not wanted: the panel screen, the LLM fallback tool and per-person lists (one person in HA).
- [x] **"about" read-back:** "remind me about the dentist" keeps its "about" in the title ("About the dentist"), so replies say "remind you about the dentist", lists say "about the dentist tomorrow at 9 AM", and announcements drop it ("Reminder: the dentist.").
- [x] **Pause music on the panel:** the panel speaks on its own media player while its music plays on the LMS player from `music_target` (piCorePlayer "Office"), which nothing lowers. `reminder_deliver` pauses that player if it is playing and resumes it afterwards. The Kitchen Echo lowers its own music during `announce`.
- [x] **A reminder with no time** (built 2026-12-12) ("remind me to call mom" → "When should I remind you?" → "at 5"). Blocked:
  - A reply from a sentence trigger or local intent never keeps the mic open: the pipeline builds its `ConversationResult` without `continue_conversation` (HA 2026.12.2 `assist_pipeline`), even when it ends in "?".
  - **Resolved 2026-12-12: `assist_satellite.ask_question` works on the Kitchen Echo.** The first test sent an empty question; its TTS failed and jammed the Echo's announcement player (firmware: ESPHome 2026.11.3, Voice PE package with the `speaker_source` media player). From then on, every announcement there was silent, ended by the 15-second playback-start timeout, and the firmware skips the follow-up listen when playback never started. So the later tests with a real question looked like "speaks but doesn't listen". Reminders on the Echo were silent from 19:00 on 2026-12-11 until the device was restarted at 07:27 on 2026-12-12 (none were due). After the restart: question spoken, mic opened at once, 15 s of listening, STT text returned to HA (run from stt to stt, not acted on).
  - Lessons: never send an empty message to `announce` / `ask_question`; reloading the ESPHome entry doesn't clear the jam, restarting the device does; the sign is the Echo's media player staying `idle` while its satellite is `responding`.
  - Built: `voice_set_reminder` replies "Okay, a reminder to X." (or "Okay." for "set a reminder" alone) and starts `script.reminder_ask`. Once the satellite is idle, it asks "When should I remind you?" (or "What's the reminder for?", then `script.reminder_ask_next` continues, asking "When?" if still needed). It parses the answer ("5 pm" counts as "at 5 pm") and creates the reminder through `script.reminder_add`, then announces "Okay, I'll remind you to X at 5 PM.", or the parse error plus "The reminder wasn't set.". Silence ("You"), "never mind", "cancel" etc.: "Okay, no reminder." Only on satellites that can listen (`can_ask`: not the panel, which keeps "I need a time as well").

## 5. Risks and open questions

1. **Home Tasks is a single-developer custom integration.** We pin the version; our sentences only use its public actions and events, so replacing it later is contained.
2. **The restart window.** Catch-up covers reminders missed by up to 60 minutes. Recurring reminders missed during downtime need a test (does Home Tasks advance them?).
3. **Conversation-trigger wildcards are greedy.** "remind me to {task} at {when}" with a task that contains "at" ("look at the mail at 5") must split on the last "at". Test it.
4. **The panel drops off the network.** Covered by the fallback. The announcement reports where it was delivered in the logbook.
5. **An announcement during music.** The Kitchen Echo ducks its own media. The panel's music plays on LMS / Music Assistant players, not on the satellite. Check whether it should pause and resume.
