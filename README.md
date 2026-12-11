# HAConfigs

Home Assistant voice commands and related configuration, shared by all the voice satellites in my house (a [Waveshare ESP32-P4 touch panel](https://github.com/ggalt/waveshare-esp32-p4-7b) and an HA Voice PE).

| Folder | What it is | Goes to (on the HA server) |
| --- | --- | --- |
| `voice_commands/` | Conversation-trigger automations: music (Lyrion and Music Assistant), Pandora, radio, AnyList lists, web search, reminders, ... | `/config/automations/voice_commands/` |
| `packages/` | HA packages: integration YAML such as the `rest_command` the web search uses, and the reminder announcement (`reminders.yaml`) | `/config/packages/` |
| `custom_sentences/` | Extra phrasings for HA's built-in intents (timers) | `/config/custom_sentences/` |
| `custom_templates/` | Jinja macros used by the automations (`music.jinja`, `reminders.jinja`) | `/config/custom_templates/` |
| `scripts/` | `ha-voice-sync.sh` deploys the folders over SSH; `fix-album-tags.py` repairs MP3 album tags | -- |

Your `configuration.yaml` needs `automation: !include_dir_merge_list automations/` so HA loads the automations from the `automations/` folder, and

```yaml
homeassistant:
  packages: !include_dir_named packages
```

for `packages/`. Packages that need a host or a token read them from Home Assistant's `secrets.yaml` (on the server, next to `configuration.yaml`; never in this repo). The web search package (`packages/web_search.yaml`, for [voice-assistant-llm](https://github.com/ggalt/voice-assistant-llm)) needs:

```yaml
web_search_url: "http://<search-service-host>:8765/search"
search_service_auth: "Bearer <SEARCH_TOKEN from the search server's .env>"
```

The reminders (`voice_commands/reminders.yaml`, `packages/reminders.yaml`, `custom_templates/reminders.jinja`) need the [Home Tasks](https://github.com/L3t4l3s/home-tasks) integration (Settings → Marketplace) with a native list named **Reminders**. `packages/reminders.yaml` names its satellites, phone (`notify.mobile_app_statler`) and voice: change those to yours. See [REMINDERS_PLAN.md](REMINDERS_PLAN.md) for what it does.

You may not wish to use these as they are, but they should give you a starting point for similar commands.

## Helpers

The music commands need a few HA helpers, all exposed to the voice assistants:

| Name | Entity ID | Type | Size |
| --- | --- | --- | --- |
| Album Search Trigger | input_text.album_search_trigger | input text | 255 |
| last_album_search_ids | input_text.last_album_search_ids | input text | 255 |
| last_music_search_artist | input_text.last_music_search_artist | input text | 255 |
| lms_server_ip | input_text.lms_server_ip | input text | 100 |

## Deploying

`scripts/ha-voice-sync.sh status | pull [--apply] | push [--force]`.

One-time setup:

1. Key-based ssh to HA's "Terminal & SSH" add-on (user `root`), ideally as a host alias in `~/.ssh/config`:
   ```
   Host ha
       HostName <home-assistant-ip>
       User root
   ```
2. A long-lived access token (Profile → Security) saved to a file, e.g. `~/.config/ha-voice-sync/token`, `chmod 600`. Optional: without it you reload by hand.
3. The local settings file, which is gitignored:
   ```bash
   cp .env.example .env && chmod 600 .env
   $EDITOR .env    # HA_URL, HA_SSH_HOST, HA_TOKEN_FILE: replace every <placeholder>
   ```
   The script stops and names any setting that is missing. A variable set in the environment overrides `.env`.
4. The pre-commit check, which refuses commits containing tokens, API keys or private IP addresses:
   ```bash
   git config core.hooksPath .githooks
   scripts/check-secrets.sh --all
   ```

 `push` deploys the committed HEAD only, backs up the server copy, runs `ha core check` (rolling back on failure) and reloads.

## License

MIT; see [LICENSE](LICENSE).
