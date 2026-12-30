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
   - **Local stack:** set `DISCORD_BOT_TOKEN`, `DISCORD_BRIDGE_AS_TOKEN`, `DISCORD_BRIDGE_HS_TOKEN`,
     `DISCORD_BRIDGE_ADMIN_TOKEN` and `DISCORD_BRIDGE_BASE_URL=http://hugmesh-discord-bridge:8080`, run
     `make stack-up SOCIAL=1 DISCORD=1`, then once `tests/stack/register-discord-bridge.sh`.

A mesh made before the bridge came with Matrix has no `<base>/discord-bridge` in Vault. Add `as_token`, `hs_token` and
`admin_token` (a different random value of 32 characters or more each) with `bot_token`, then restart `tuwunel`,
`hugmesh-discord-bridge` and `hugmesh-mod-bff-api`. Until then the chat works as before and the bridge does not start.

## 2. A moderator links a channel to a room

On the moderator page **Discord bridges**:

1. Follow the link that adds the bot to a Discord server (needs Manage Server there).
2. Pick the channel, paste the address of the chat room, and choose **Bridge them**.
3. For a private room, invite the bot (`@discordbridge:<server>`) as the page says. It joins by itself.

Tell the people in the room: what they write there is copied to Discord. Encrypted rooms cannot be bridged.
