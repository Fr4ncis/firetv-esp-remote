#!/usr/bin/env -S uv run --quiet --with obsws-python
"""Save a PNG of what OBS is showing (the Fire TV through the HDMI capture card).

    tools/obs_shot.py out.png [source-or-scene name]

Needs OBS running with its WebSocket server on; the password is read from OBS's own config.
"""
import json
import os
import sys

import obsws_python as obs

CONFIG = os.path.expanduser("~/Library/Application Support/obs-studio/plugin_config/obs-websocket/config.json")

out = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else sys.exit(__doc__)
cfg = json.load(open(CONFIG))
cl = obs.ReqClient(host="127.0.0.1", port=cfg["server_port"], password=cfg["server_password"], timeout=5)
name = sys.argv[2] if len(sys.argv) > 2 else cl.get_current_program_scene().scene_name
cl.save_source_screenshot(name, "png", out, 1280, 720, -1)
print(f"{name} -> {out}")
