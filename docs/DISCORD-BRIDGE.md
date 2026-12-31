# Discord bridge

Links a Discord channel to a Matrix room: messages, edits, deletions and replies travel both ways. The service is
[hugmesh-discord-bridge](https://github.com/hugmesh/hugmesh-discord-bridge); its README lists what it does not do.

## 1. The mesh's operator makes the bot (once)

1. In Discord's developer portal make an application, open **Bot**, and turn on **Message Content Intent**.
2. Copy the bot token and give it to the mesh. Never put it in a repository.
   - **Kubernetes:** the bridge comes with Matrix chat and waits for the token. On a new mesh set `DISCORD_BOT_TOKEN`,
     or `discord.bot_token` in the keys file, before `scripts/gen-cluster-secrets.sh`. On a running mesh write it to
     Vault at `<base>/discord-bridge`, property `bot_token`, wait for the `discord-bridge` Secret to follow, and
     restart the `hugmesh-discord-bridge` Deployment.
   - **Local mesh from the Studio:** put the token in a file and name that file under **Discord bridge** on the
     Domain services step. In the text screen: `discord <path>` in the Users section. On the command line:
     `--discord-bot-token-file <path>`. The Studio keeps the path, never the token.
   - **Local stack by hand:** `make stack-up SOCIAL=1 DISCORD=1 DISCORD_BOT_TOKEN_FILE=<path>`. The stack makes the
     bridge's other keys and registers it with the chat server. A bridge you registered yourself with
     `tests/stack/register-discord-bridge.sh` keeps working while you pass its `DISCORD_BRIDGE_*` values.

A mesh made before the bridge came with Matrix has no `<base>/discord-bridge` in Vault. Add `as_token`, `hs_token` and
`admin_token` (a different random value of 32 characters or more each) with `bot_token`, then restart `tuwunel`,
`hugmesh-discord-bridge`, `hugmesh-mod-bff-api` and `hugmesh-admin-bff-api`. Until then the chat works as before and the bridge does not start.

## 2. A moderator links a channel to a room

On the moderator page **Discord bridges**:

1. Follow the link that adds the bot to a Discord server (needs Manage Server there).
2. Pick the channel, paste the address of the chat room, and choose **Bridge them**.
3. For a private room, invite the bot (`@discordbridge:<server>`) as the page says. It joins by itself.

Tell the people in the room: what they write there is copied to Discord. Encrypted rooms cannot be bridged.

## 3. An admin invites the members of a Discord server

On the admin page **Discord servers**, choose **Let all members join** for a server the bot is in, then post the join
link in one of its channels. Members choose Discord on the login page; the bot confirms they are in the server and
they get an account. It is off for every server until an admin opens it, and it covers the admin's own domain.

- The domain must offer Discord sign-in (Discord ticked as a sign-in method, with the app's id and secret).
- Someone who has not accepted the Discord server's own rules yet is not let in.
- Leaving the Discord server later does not close the account. Remove people under **Members**.
