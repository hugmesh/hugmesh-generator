"""The Discord bridge of a local (Docker) mesh, set once in the Studio (hugmesh-generator#1669).

One setting: the path of a file on this computer that holds the Discord bot's token. Named = on. The Studio never
opens, copies or keeps the token; ``make stack-up`` reads the file, makes the bridge's other keys and registers it
with the chat server (tests/stack/gen-discord-bridge-env.sh). On Kubernetes the bridge comes with Matrix chat and
takes its token from Vault, so an image build has nothing to set: :data:`IMAGE_NOTE` says where the token goes.

Qt-free. An empty path (the default, every older record) leaves the stack's environment as it was.
"""
from __future__ import annotations

import os

PORTAL = "https://discord.com/developers/applications"
HOW = ("Links Discord channels to chat rooms, and lets an admin invite everyone in a Discord server. Make an "
       "application in Discord's developer portal, open Bot, turn on Message Content Intent, copy the token into a "
       "file on this computer, and name that file here. Leave it empty for no bridge.")
IMAGE_NOTE = ("The bridge comes with Matrix chat on this mesh and waits for a bot token. Set DISCORD_BOT_TOKEN when "
              "the cluster's secrets are made, or write it to Vault at <base>/discord-bridge (bot_token) on the "
              "running mesh. The image never carries it. See docs/DISCORD-BRIDGE.md.")


def problems(token_file: str, social: bool) -> list[str]:
    """Every reason the bridge cannot start with this mesh; [] when it can, or is off."""
    path = (token_file or "").strip()
    if not path:
        return []
    out = []
    if not os.path.isabs(path):
        out.append("the bot token file must be a full path")
    elif not os.path.isfile(path):
        out.append(f"the bot token file {path} is not there")
    elif not os.access(path, os.R_OK):
        out.append(f"the bot token file {path} cannot be read")
    elif os.path.getsize(path) == 0:
        out.append(f"the bot token file {path} is empty")
    if not social:
        out.append("it links Discord to Matrix chat, so a domain of this mesh has to provide Matrix")
    return out


def summary(token_file: str) -> str:
    """One line for the plan; "" when the bridge is off."""
    path = (token_file or "").strip()
    return f"Discord:    bridge on (bot token from {path})" if path else ""


def set_env(env: dict, token_file: str, social: bool) -> None:
    """``DISCORD=1`` and the file's path for ``make``, or neither: a DISCORD in the operator's shell must not add a
    bridge this mesh never chose."""
    path = (token_file or "").strip()
    if path and social:
        env["DISCORD"], env["DISCORD_BOT_TOKEN_FILE"] = "1", path
    else:
        env.pop("DISCORD", None)
        env.pop("DISCORD_BOT_TOKEN_FILE", None)
