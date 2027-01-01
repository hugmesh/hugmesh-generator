# Kind lane helper scripts (Matrix name, default room, tailnet)

Three scripts change one setting each on a running kind lane. None has a make target; run them from
the repo root once `make kind-up` is up. Each script's header is the full reference; this page says
what each is for and what it changes.

## `scripts/kind-matrix-name.sh`: the Matrix homeserver's name

The name after the colon in `@user:<name>` and `#room:<name>`. The lane starts as `hugmesh.net`; a
look-domain lane usually wants its own.

```sh
scripts/kind-matrix-name.sh status
scripts/kind-matrix-name.sh sync --wipe                  # take the name from the domain's settings
scripts/kind-matrix-name.sh set chat.example.org --wipe  # a name of your choosing
scripts/kind-matrix-name.sh reset --wipe                 # back to hugmesh.net
```

A homeserver can't be renamed in place, because accounts, rooms and keys all carry the name. So every
rename needs `--wipe`, which empties the homeserver's data volume. On this lane that is test data:
accounts come back on first sign-in and rooms through the default-room option below. The Vault admin
token for the server's own user goes with it; the script prints how to mint a new one.

## `scripts/kind-default-room.sh`: the room every member joins

Turns the default Matrix room on or off. It edits the same `tuwunel.default_room` and
`tuwunel.default_room_name` settings that the Studio and the admin web editor edit.

```sh
bash scripts/kind-default-room.sh on [NAME]   # one public room #NAME (default: general)
bash scripts/kind-default-room.sh off         # stop auto-joining; the room itself stays
bash scripts/kind-default-room.sh sync        # follow the domain's own settings
bash scripts/kind-default-room.sh status      # what is set and what the last room job reported
```

It writes the `matrix-default-room` ConfigMap in `hugmesh-backend`, restarts tuwunel so new members
pick it up, and runs the `tuwunel-default-room` Job, which creates the room and joins existing
members. The Job needs the privileged Matrix token (Secret `tuwunel-admin`); without it the Job says
so, and new members are still joined once the room exists.

## `scripts/kind-headscale.sh`: a tailnet so other machines can join

Runs a Headscale control server on the lane, so a machine elsewhere (for example a Windows PC) can
join the mesh and lend its CPU or GPU to the backend and AI pools.

```sh
HS_HOST=hs.example.org scripts/kind-headscale.sh up                        # build, load, deploy, publish
HS_HOST=hs.example.org scripts/kind-headscale.sh token [ROLE] [NODE_NAME]  # single-use join token
scripts/kind-headscale.sh status
```

`token` writes the join token to a file with mode 0600 and prints only the file's path.

`HS_HOST` has to be under the lane's access domain, and the operator adds it to the Cloudflare tunnel
as a public hostname pointing at `https://127.0.0.1:8443` with No TLS Verify (see
[KIND-TUNNEL.md](KIND-TUNNEL.md)). It is not behind the Anubis gate: Tailscale clients don't speak to
it as browsers, and Headscale authenticates every node itself.

## `scripts/kind-login-remote.sh`: where pages load the sign-in part from

Leave this alone unless the sign-in part is served from another address than
`/login/remoteEntry.json`.

```sh
bash scripts/kind-login-remote.sh status
bash scripts/kind-login-remote.sh sync                             # follow the domains' settings
bash scripts/kind-login-remote.sh set /signin/remoteEntry.json
bash scripts/kind-login-remote.sh reset                            # back to the usual address
```

It writes the `shell-settings` ConfigMap in `hugmesh-frontend` and restarts the shell. The same setting
is `shell` / `login_remote` on the Studio's Domain services page, in its text version
(`as set shell login_remote ADDRESS`) and on the command line:

```sh
hugmesh-studio-cli --app-settings my-mesh.json example.org set shell login_remote /signin/remoteEntry.json
```

Only a path on the same site, or an https address on the page's own host or a name below it, is used.
That host must allow cross-site requests from the page.
