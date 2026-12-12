# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Home Assistant configuration that isn't tied to one device: voice commands, Assist custom sentences, Jinja macros, and helper scripts. It serves every voice satellite in the house (the Waveshare ESP32-P4 panel, the Kitchen Echo / HA Voice PE, ...).

- **`voice_commands/`** -- conversation-trigger automations, deployed to `/root/config/automations/voice_commands/`
- **`custom_sentences/`** -- Assist custom sentences (`<lang>/*.yaml`) that add phrasings to HA's *built-in* intents, deployed to `/root/config/custom_sentences/`
- **`packages/`** -- HA packages (YAML integration config, e.g. `rest_command:`), deployed to `/root/config/packages/` and loaded by `homeassistant: packages: !include_dir_named packages` in the server's `configuration.yaml`. Secrets go in the server's `secrets.yaml` via `!secret` (this repo is public)
- **`custom_templates/`** -- HA custom Jinja macros (`*.jinja`) imported by the automations (`{% from 'music.jinja' import music_target %}`), deployed to `/root/config/custom_templates/`
- **`scripts/ha-voice-sync.sh`** -- deploys the four folders to the HA server (see below)
- **`scripts/fix-album-tags.py`** -- fixes ALBUMARTIST/album-title tags in the MP3 library (see its docstring)

The ESPHome firmware for the Waveshare panel is a separate repo, `~/HAProjects/waveshare-esp32-p4-7b` (github.com/ggalt/waveshare-esp32-p4-7b). Device-side pieces those docs mention (e.g. its `timers.yaml`, the `player_entity` sensor, the Music display page) live there. These files were split out of it on 2026-12-09 with their git history; commits before that date also exist there under other hashes.

The server is Home Assistant; its URL and ssh target are local settings in `.env` (`HA_URL`, `HA_SSH_HOST`, `HA_TOKEN_FILE`; gitignored, fields in `.env.example`, loaded by `scripts/localenv.sh`). Never commit tokens, `secrets.yaml`, IP addresses or usernames: this repo is public. HA YAML that needs a host or token uses `!secret` (server `secrets.yaml`, documented in README); scripts use `.env`. The pre-commit hook `scripts/check-secrets.sh` (enable once: `git config core.hooksPath .githooks`) refuses secrets and private IPs; it's shared with voice-assistant-llm, so keep the copies (also in waveshare-esp32-p4-7b) and `localenv.sh` in sync.

## Voice Commands

`voice_commands/*.yaml` are HA automations (`trigger: platform: conversation`) that handle voice requests from any Assist satellite. HA loads them from `/root/config/automations/voice_commands/` via `automation: !include_dir_merge_list automations/` (recursive -- anything `.yaml` under `automations/` is loaded).

- **Git is canonical.** Edit locally, commit, then deploy with `scripts/ha-voice-sync.sh push`. Never edit them on the server.
- The script syncs four folders, each with its own marker, backups and reload, in this order: `custom_templates/` → `/root/config/custom_templates/` (`homeassistant.reload_custom_templates`), `packages/` → `/root/config/packages/` (`homeassistant.reload_all`, since a package can hold any integration), `voice_commands/` → `/root/config/automations/voice_commands/` (`automation.reload`) and `custom_sentences/` → `/root/config/custom_sentences/` (`conversation.reload`).
- `scripts/ha-voice-sync.sh status` -- deployed commit vs. HEAD, and server drift
- `scripts/ha-voice-sync.sh pull [--apply]` -- diff (or copy) the server's files into the local folders
- `push` deploys the committed HEAD only (refuses with uncommitted changes in either folder), refuses if the server changed since the last push (`--force` overrides), backs up to `/root/config/<folder>_backups/` (outside `automations/` so backups aren't loaded), runs `ha core check` with automatic rollback, records the commit in `<remote dir>/.deployed-commit`, and reloads.
- **Automation vs. custom sentence:** a conversation-trigger automation *overrides* any built-in intent its sentence matches, and can't see device-scoped state like voice timers. To add phrasings or change the reply of a built-in intent, use `custom_sentences/` instead.
- Each `voice_commands/` file is a YAML list of automations; every entry needs a unique `id:` (the script warns if missing).
- Access: `ssh $HA_SSH_HOST` (an alias in `~/.ssh/config`) → HA "Terminal & SSH" add-on. The SSH key has a passphrase -- if ssh fails with `Permission denied (publickey)`, the user must run `ssh-add` in their own terminal.
- The automation reload needs a long-lived HA token in the file `HA_TOKEN_FILE` (the add-on's own token can't call the Core API); without it, reload by hand in Developer Tools → YAML → Automations.
- **Test a command without the device:** `POST /api/conversation/process` with `{"text": "...", "language": "en"}` and the token above returns the spoken reply. Commands that add or check off items change the user's real lists -- only test read-only ones unless asked.

### LLM fallback (pipeline "Local + LLM")

Since 2026-12-09 both satellites (Kitchen Echo and Waveshare panel) use the pipeline **"Local + LLM"**: same STT, TTS and wake word as "Local", but sentences nothing local matches go to a Groq-backed LLM agent (`conversation.extended_openai_conversation`) with a web search tool. That agent and its search backend live in `~/HAProjects/voice-assistant-llm` (see its `ha/pipeline.md`). Order in HA 2026.12: **conversation-trigger automations first, then local intents (built-in + `custom_sentences/`), then the LLM.**

- A new automation or custom sentence takes its phrasing away from the LLM, so a broad wildcard (`{anything}`) can swallow general questions.
- A mis-heard command that matches nothing now reaches the LLM instead of "Sorry, I couldn't understand that". The agent has no device access and is told to answer "I didn't catch that".
- Rollback per satellite: set its `select.*_assistant` back to `Local`.
- **Explicit web search** (`voice_commands/web_search.yaml`): "search the web / the internet / online for X", "check the web for X", "look up X", "google X". It calls `rest_command.web_search` (`packages/web_search.yaml`; URL and token = `web_search_url` / `search_service_auth` in the server's `secrets.yaml`) directly, without the LLM agent, and speaks its `message`. It still answers from the top result if Groq is down. Don't add a bare "search for {query}": `music_search.yaml` has "search [those] [albums] for {term}".

### Voice reminders (`reminders.yaml` ×2, `custom_templates/reminders.jinja`)

Alexa-style reminders; design, decisions and phases in `REMINDERS_PLAN.md` (keep its checkboxes current). Phases 1 (one-time reminders), 2 (list, cancel, change), 3 (repeating), 4 (snooze) and 5 (when I get home) are live since 2026-12-11.

- **Store and timer:** the Home Tasks integration (Marketplace, v2.5.3), native list "Reminders" (`todo.reminders`). Tasks are created with `home_tasks.add_task` (`reminders: "0"`, notes `satellite: <assist_satellite entity>`); Home Tasks fires `home_tasks_task_reminder` at the due second. It has no delete action: use `todo.remove_item`.
- **Voice** (`voice_commands/reminders.yaml`): one automation, "remind me {request}" and "(set|create|add|make) a reminder {request}". It takes every reminder request, so none reach the LLM or the built-in timer ("remind me to X in N minutes" is a `HassStartTimer` sentence). Errors are plain statements.
- **Parsing** (`reminder_parse` in `reminders.jinja`): "to X at 5 pm", "at 5 pm to X", "in 20 minutes", "in an hour and a half", "tomorrow morning", "tonight", "on Monday at 9", "next Friday", "on December 20th", "on the 1st at noon". Speech-to-text writes "3:55" as "355" or "3 55" (and "3.40 p.m." with am/pm); all are read. A bare hour is the next one to come, but 12 and 1-5 are always noon/PM; with a day, 7-11 AM and 12-6 PM. Relative times round up to the next whole minute. **Test it without creating anything** by rendering it through `POST /api/template` with a fixed `now_iso` (the macro's second argument).
- **Delivery** (`packages/reminders.yaml`): `script.reminder_deliver` says it (chime, the reminder, an 8-second pause (`gap`), the reminder again) on the satellite that set it, else another available one, and sends it to `notify.mobile_app_statler` when `zone.home` is empty. `automation.reminder_announce` then completes the task; `automation.reminder_catch_up_after_a_restart` says one-off reminders Home Tasks skipped while HA was down (due in the last 70 minutes). Each delivery is in the logbook under "Reminders". The script and the announce automation run in `parallel` mode: queued, reminders due together on two satellites played one after the other.
- **The Waveshare panel can't play `assist_satellite.announce`**: it returns at once and the panel's media player goes playing → idle in the same second, silently. So the script plays HA's chime there itself (`media_player.play_media` of `/api/assist_satellite/static/preannounce.mp3`, the file `announce` uses) and speaks with `tts.speak` on `media_player.waveshare_esp32_p4_wifi6_touch_lcd_7b_media_player` (the `tts_players` map; voice `en_GB-alba-medium` like the pipeline), waiting for the player to go playing → idle between steps. The Kitchen Echo uses `announce` with HA's chime. A new satellite: check with a test announcement and watch its media player's state.
- **List, cancel, change** (Phase 2, same file):
  - "what are my reminders [today|tomorrow|this week]" and "what's my next reminder" read up to five, soonest first (`reminder_list_text`).
  - "cancel my X reminder" / "cancel the reminder to X" match by words with `reminder_find`: exact > all words > first three letters (STT misspellings) > any word except common verbs. One match is cancelled (`todo.remove_item`); several are named. A plain statement, never a question.
  - "cancel all my reminders" stores the time in `input_text.reminder_confirm`, and "yes, cancel all my reminders" within 60 seconds does it.
  - "move/change my X reminder to <when>" uses `reminder_reparse`: only a day keeps the old time, only a time keeps the old day. `home_tasks.update_task` re-arms the reminder (tested: it went off once, at the new time).
  - "the reminder to X to Y" can match "{name} reminder to {when}" with name "the": the automation then splits `when` at its last " to ".
- **Repeating** (Phase 3): "every day / weekday / weekend / Sunday / other Tuesday / 3 months at ...", "on Sundays", "the 1st / last day / first Thursday of every month", "every year on March 14", with "for 6 weeks", "10 times", "until March 1". `reminder_parse` returns `rec` (the `recurrence_*` fields, passed to `add_task`) and `repeat` (stored in the notes as `repeat: every Sunday at 9 PM`, which lists and cancels read). How Home Tasks runs a series, and why tasks reopen a minute early (`recurrence_reopen_lead: 1`), is in `REMINDERS_PLAN.md` Phase 3. Key points: a completed repeating task stays completed until its next occurrence, so read with `get_tasks` `status: all`; `todo.remove_item` refuses a repeating task until `recurrence_enabled` is false; the websocket `home_tasks/get_tasks` (`list_id`) shows the recurrence fields the service hides.
- **Snooze** (Phase 4): "snooze [it] [for 20 minutes]" and "remind me again [in N minutes]" call `script.reminder_snooze` (packages), which returns `{speech}`. It works for 30 minutes after a reminder went off (`input_text.reminder_last_at`), defaults to 10 minutes, and replaces an earlier snooze of the same reminder (notes `snoozed: yes`).
- **When I get home** (Phase 5): "remind me to X when I get home" (or "when I get home, remind me to X", a second trigger with id `home`) adds a task with no due date and notes `on_arrival: yes`. `automation.reminder_when_i_get_home` runs when `person.george_galt` turns `home` after 10+ minutes away: phone notification, then the Kitchen Echo 2 minutes later, then it completes them. Test it with `automation.trigger` and `skip_condition: true` (it blocks for the 2-minute wait).
- **Phase 6:** "about X" stays in the title and replies; the panel's LMS music pauses while a reminder is said there. **`assist_satellite.ask_question` works on the Kitchen Echo** (it speaks, then listens; the answer's STT text comes back and is not run as a command; silence comes back as Whisper's "You"). **Never send it, or `announce`, an empty message:** the TTS fails and the Echo's announcement player jams. From then on every announcement there is silent and takes 15 s (the firmware's playback-start timeout), and `ask_question` never listens. Reloading the ESPHome entry doesn't help; restart the device (`button.home_assistant_voice_09dcab_restart`). Symptom to check: `media_player.home_assistant_voice_09dcab_media_player` stays `idle` while the satellite is `responding`. A sentence-trigger reply never keeps the mic open, even ending in "?".
- **Jinja string escapes:** in a `.jinja` file, `'\b'` in a string literal becomes a backspace and `'\1'` a control character before the regex sees them. Write `'\\b'` and `'\\1'`, and `'\\g<1>'` when a digit follows (`'\\1' ~ '9:30'` is group 19). `'\d'` and `'\s'` survive only because they aren't string escapes.
- **Automation variables are stored as strings:** compute a datetime and use it in the same template; one variable can't hand a datetime to the next.
- **Testing:** `test-pipeline.py` (voice-assistant-llm) creates real reminders; a 1-minute one goes off on the device it came from. Remove leftovers with `todo.remove_item`.

### Voice timers (`timers.yaml`, `custom_sentences/en/timers.yaml`)

Voice timers are HA's **built-in Assist timers** (`HassStartTimer`, `HassCancelTimer`, `HassTimerStatus`, ...), not `timer.*` helper entities. HA keeps them per satellite (in memory -- lost on HA restart) and sends start/update/cancel/finish events to the device that set them; the `voice_assistant: on_timer_*` triggers in `timers.yaml` are what advertise timer support. The alarm announces finished timers by name ("Your pizza and pasta timers have finished") via `tts.speak`, and saying the wake word dismisses it.

- Built-in sentences: "set a [pizza] timer for 5 minutes", "cancel the pizza timer", "cancel all timers", "pause/resume timer", "add 5 minutes to the pizza timer", "timer status", "how much time is left on the pizza timer". Built-in "timer status" only reports the timer that finishes first.
- Built-in `HassStartTimer` only takes a name as "timer named/called X for 5 minutes" or "5 minute timer for X"; for "set an apple timer for 5 minutes" it silently drops the name. `custom_sentences/en/timers.yaml` adds that form (article required, so the unnamed "set a timer for..." still goes to the built-ins). Custom sentences can use the built-in lists (`{timer_minutes:minutes}`) and expansion rules (`<timer_set>`).
- `custom_sentences/en/timers.yaml` also adds "what timers do I have", "list my timers", "do I have any timers", "how many timers are running", ... to `HassTimerStatus` with a `list_timers` response that names every timer and its time left.
- Never add a conversation-trigger automation for timer sentences: it would override the built-in intent.
- **Check sentence matching without running anything:** websocket `conversation/agent/homeassistant/debug` with `{"sentences": [...], "language": "en"}` returns the matched intent, slots and `source` (`custom`/`builtin`) for each sentence.
- **Testing:** `POST /api/conversation/process` with `"device_id"` = the satellite's device (`{{ device_id('assist_satellite.waveshare_esp32_p4_wifi6_touch_lcd_7b_assist_satellite') }}`) runs timer commands as that device. Status queries are read-only; starting a timer will ring on the real device.

### AnyList commands (`voice_commands/anylist_commands.yaml`)

AnyList lists are to-do entities from HA's **built-in `any_list` integration**, driven with `todo.*` actions (`add_item`, `get_items`, `update_item` with `status: completed` = checked off in AnyList). The old custom `anylist` integration (kevdliu, `anylist.*` actions) is defunct -- don't use it.

| Command | Sentences (`{list_name}` optional) |
|---|---|
| Add | `add {item} to (the\|my) [{list_name}] list`, `put {item} on ...` |
| Read unchecked items | `what's on / what is on / read (the\|my) [{list_name}] list` |
| Check off | `(remove\|delete) {item} from ...`, `(check\|cross\|take) {item} off ...`, `(check\|cross) off {item} (from\|on) ...` |
| List the lists | `what lists do I have`, `what are my lists`, `(list\|name\|read) [all] [of] my lists`, ... |

- No list name (or "shopping") = default list `todo.alexa_shopping_list_2` ("Alexa Shopping List"). The other lists are Cabin Shopping List, Hardware, Penzey's, Pittsfield Groceries, Twain Harte Hardware and Twain Harte To Do (entity ids end in `_2`).
- **Spoken name → entity map** is the `anylist_lists` YAML anchor in the first automation, reused by the others via `*anylist_lists`. Keys are normalized spoken names (lowercase, letters/spaces; the `anylist_resolve` step also fixes STT variants -- "Twain Harte" is heard as "Twayne Hart"/"Twin Heart"/"Twainheart", Penzey's as "Penzies"/"Pansy's", etc. -- one regex per name; also "grocery", "todo", hyphens). To add a list or alias, add one line there.
- Each command handles both the default and named-list sentences in **one automation**. Don't split named lists into separate automations: `{list_name}` is a wildcard, so it would also match "the shopping list" and two automations would compete.
- "List the lists" reads lists from `integration_entities('any_list')`, so new AnyList lists appear there automatically (by friendly name) before they're added to the map.
- Item cleanup: trailing punctuation and a leading "the/some/a/an" are stripped; added items are capitalized; check-off matches case-insensitively against unchecked items.

### Music commands (`music_search.yaml`, `music_streaming.yaml`, `music_playback.yaml`)

Music plays on the **speaking device's music target**, from `music_target(trigger.device_id)` in `custom_templates/music.jinja`. Every music automation starts with `music: "{% from 'music.jinja' import music_target %}{{ music_target(trigger.device_id) }}"` and `player_entity: "{{ music.player }}"`, then branches on `music.backend` where the systems differ.

| Device (HA device name) | Backend | Player | Screen (`display`) |
|---|---|---|---|
| Waveshare ESP32-P4 Touch LCD 7B | `lms` | `sensor.waveshare_esp32_p4_touch_lcd_7b_player_entity` (`media_player.picoreplayer_5`, "Office") | `select.office_waveshare_..._display_page` |
| Kitchen Echo (HA Voice PE) | `ma` | `media_player.kitchen_echo` (Music Assistant, Sendspin) | none |

- **Add a device:** one row in the `devices` map in `music_target` (key = device name lowercased, spaces/hyphens → `_`). An unlisted device that publishes `sensor.<name>_player_entity` is treated as `lms`. With no player, or an unavailable one, `music.error` is a sentence that each automation speaks and stops (`*need_player`).
- **`lms`** (Lyrion, server `ip:port` in `input_text.lms_server_ip`): `squeezebox.call_query` / `call_method`, LMS album ids, favorites radio, Pandora (Pyrrha), LMS mixer volume.
- **`ma`** (Music Assistant): `music_assistant.search` (needs `config_entry_id` = `music.config_entry`; `response_variable`, results in `.albums` / `.artists` / `.radio` with `uri`, `name`, `artists[].name`) and `music_assistant.play_media` with the `uri`; volume/mute via `media_player.*`; radio searches TuneIn. **Pandora on MA** comes from MA's Pandora provider (added 2026-12-08): it syncs the user's stations into MA's library radio (`music_assistant.get_library` `media_type: radio`, ~244 items, plus TuneIn favourites like WAMU), which `voice_play_pandora` ranks like the Pyrrha list and plays with `play_media` (`media_type: radio`); a playing Pandora station shows `media_content_id: pandora--…://radio/…`. The streaming test is Lyrion-only. "Show albums" needs the panel's screen (its popup queries LMS), so other devices are told to say "list albums by ...".
- **MA's "Various Artists" problem:** Music Assistant credits every album without an ALBUMARTIST tag to "Various Artists" (295 of 740 albums, e.g. Pink Floyd's *Meddle*; LMS falls back to the track artist and has only 21 real compilations). So "albums by an artist" on MA must search `media_type: [album, track]` (limit 500) and merge both with `albums_by` (album artist **or** track artist); searching albums alone finds ~half. Adding ALBUMARTIST tags to the files and rescanning MA would fix it at the source.
- **MA album titles:** MA moves edition suffixes into a separate `version` field ("Wish You Were Here" + "50th Anniversary Commemorative Edition"), and untagged albums can end up with identical titles (Pink Floyd's "The Dark Side Of The Moon - Live At Wembley 1974" is a second "The Dark Side Of The Moon", credited to Various Artists). So `pick_album` matches on name + version (`_full_name`), breaks ties in favour of a real album artist (not Various Artists, not found only through tracks), and the MA title search retries on the first three words when a long title finds nothing.
- Transport (skip, pause, stop, resume, current song) is `media_player.*` for both. The panel's Music page is selected only when `music.display` is set (`*show_music_page`).
- `input_text.last_album_search_ids` (max 255 chars) holds the last numbered album list: LMS ids, or `ma:` + Music Assistant library album numbers (`library://album/<n>`). "Play number N" refuses a list made on the other backend.
- `music_target` and the pickers return JSON; keep values strings/numbers (a JSON `true`/`null` makes HA keep the result as a plain string).
- **Fallback:** the LMS-only version is git tag `music-lms-only`. To go back: `git checkout music-lms-only -- voice_commands/music_*.yaml`, commit, push (the unused `custom_templates/music.jinja` can stay).
- **Never take the first search hit** (LMS or MA). Both searches are substring-based ("Dark Side of the Moon" also returns "Dark Side of the Moon Bounce"). Fetch many results and rank with `pick_album` / `pick_artist` in `music.jinja` (they read both result shapes): exact > starts with > contains, on normalized names (lowercase, punctuation stripped, leading "the" ignored), ties to the shortest.
- **Play album** (`voice_play_album_by_title`) is one automation for "play the album X" and "X by Y" (both sentences can match "X by Y"): artist-filtered search first (whole-word artist match), then the whole phrase as a title, then an exact title by anyone. It replies when nothing is found.
- **Pandora** (`voice_play_pandora`; Lyrion's Pyrrha plugin with 250 stations on `lms`, MA's library radio on `ma`) adds a sound-alike fallback (consonant skeleton) because STT misspells artist names ("Bob Sager" → "Bob Seger Radio"). It only plays existing stations.
- **Debugging voice failures:** the Assist pipeline debug log (websocket `assist_pipeline/pipeline_debug/list` / `get`) shows what STT heard and the reply; automation traces (`trace/list` / `trace/get`, last 5 runs only) show slots and variables. Ask the user to report failures promptly.
- **Testing without playing:** run an automation's action steps over the websocket `execute_script` command with a stubbed `trigger.slots` and `trigger.device_id` (picks the backend), dropping the play step (`call_method` / `music_assistant.play_media`) and the display-page `select_option`, and return the chosen item with `stop` + `response_variable`. `call_query` and `music_assistant.search` only read.

