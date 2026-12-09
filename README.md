# HAConfigs

Home Assistant voice commands and related configuration, shared by all the voice satellites in my house (a [Waveshare ESP32-P4 touch panel](https://github.com/ggalt/waveshare-esp32-p4-7b) and an HA Voice PE).

| Folder | What it is | Goes to (on the HA server) |
| --- | --- | --- |
| `voice_commands/` | Conversation-trigger automations: music (Lyrion and Music Assistant), Pandora, radio, AnyList lists, web search, ... | `/config/automations/voice_commands/` |
| `packages/` | HA packages: integration YAML such as the `rest_command` the web search uses | `/config/packages/` |
| `custom_sentences/` | Extra phrasings for HA's built-in intents (timers) | `/config/custom_sentences/` |
| `custom_templates/` | Jinja macros used by the automations (`music.jinja`) | `/config/custom_templates/` |
| `scripts/` | `ha-voice-sync.sh` deploys the folders over SSH; `fix-album-tags.py` repairs MP3 album tags | -- |

Your `configuration.yaml` needs `automation: !include_dir_merge_list automations/` so HA loads the automations from the `automations/` folder, and

```yaml
homeassistant:
  packages: !include_dir_named packages
```

for `packages/`. The web search package reads its token from `secrets.yaml` (`search_service_auth: "Bearer <token>"`).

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

`scripts/ha-voice-sync.sh status | pull [--apply] | push [--force]`. It needs an `ssh` host alias `ha` for the HA "Terminal & SSH" add-on and a long-lived token in `~/.config/ha-voice-sync/token` for the reloads. `push` deploys the committed HEAD only, backs up the server copy, runs `ha core check` (rolling back on failure) and reloads.
