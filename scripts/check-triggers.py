#!/usr/bin/env python3
"""Show which voice_commands automations a sentence fires, the way HA does it.

    scripts/check-triggers.py "play WAMU" "stop the timer"
    scripts/check-triggers.py < sentences.txt          # one per line

HA (2026.12) runs EVERY conversation-trigger automation whose sentence
matches, in parallel, before any built-in intent; the first non-empty reply
is spoken. So two automations matching one sentence both act. For each
sentence this prints the automations that match (with slots). An
automation with a `defer` variable (voice_play_anything) stops silently
when it renders true; that is evaluated here with a small stand-in for
HA's template filters. A line is flagged "CONFLICT" when more than one
automation would act, and "NONE" goes to the built-in intents / the LLM.

Needs hassil (HA 2026.12 uses 3.13.1), pyyaml and jinja2, e.g.
    python3 -m venv /tmp/v && /tmp/v/bin/pip install hassil==3.13.1 pyyaml jinja2
    /tmp/v/bin/python scripts/check-triggers.py "play WAMU"
"""
import glob
import os
import re
import sys

import jinja2
import yaml
from hassil import Intents, recognize_all
from hassil.expression import Group, ListReference
from hassil.intents import WildcardSlotList

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class Loader(yaml.SafeLoader):
    pass


Loader.add_multi_constructor("!", lambda loader, suffix, node: None)

autos, intents = {}, {}
for path in sorted(glob.glob(os.path.join(ROOT, "voice_commands", "*.yaml"))):
    for a in yaml.load(open(path), Loader=Loader) or []:
        for t in a.get("trigger") or a.get("triggers") or []:
            if t.get("platform", t.get("trigger")) == "conversation":
                cmds = t["command"] if isinstance(t["command"], list) else [t["command"]]
                autos[a["id"]] = a
                intents.setdefault(a["id"], {"data": [{"sentences": []}]})["data"][0]["sentences"] += cmds

ints = Intents.from_dict({"language": "en", "intents": intents})
names = set()


def walk(e):
    if isinstance(e, ListReference):
        names.add(e.slot_name)
    elif isinstance(e, Group):
        for x in e.items:
            walk(x)


for i in ints.intents.values():
    for d in i.data:
        for s in d.sentences:
            walk(s.expression)
for n in names:
    ints.slot_lists[n] = WildcardSlotList(n)

env = jinja2.Environment()
env.filters["regex_replace"] = lambda v, find="", replace="", ignorecase=False: re.sub(
    find, replace, str(v), flags=re.I if ignorecase else 0)
env.tests["search"] = lambda v, pat="", ignorecase=False: bool(re.search(pat, str(v), flags=re.I if ignorecase else 0))
env.tests["match"] = lambda v, pat="", ignorecase=False: bool(re.match(pat, str(v), flags=re.I if ignorecase else 0))


def defers(auto_id, sentence, slots):
    v = (autos[auto_id].get("variables") or {})
    if "defer" not in v:
        return False
    ctx = {"trigger": {"sentence": sentence, "slots": slots}}
    for k in ("said",):
        if k in v:
            ctx[k] = env.from_string(v[k]).render(**ctx)
    return env.from_string(v["defer"]).render(**ctx).strip() == "True"


lines = sys.argv[1:] or [x.strip() for x in sys.stdin]
for line in filter(None, lines):
    seen = {}
    for r in recognize_all(line, ints):
        seen.setdefault(r.intent.name, {k: v.text for k, v in r.entities.items()})
    acting = [k for k, slots in seen.items() if not defers(k, line, slots)]
    shown = ", ".join(f"{k}{seen[k] or ''}" + ("" if k in acting else " (defers)") for k in seen)
    flag = "NONE    " if not seen else ("CONFLICT" if len(acting) > 1 else "ok      ")
    print(f"{flag} {line!r:48} {shown}")
