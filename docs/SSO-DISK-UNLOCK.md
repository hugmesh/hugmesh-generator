# SSO disk unlock (design)

Status: **design, not implemented.** Nothing here changes a build until the options below exist
and are switched on. Related: `docs/ENCRYPTION-AT-REST.md` (layer 6, the root partition),
`docs/DESKTOP-LOGIN-SSO.md` (the greeter's device flow), `docs/DOMAIN-IDP.md`.

## What it is for

A node with an encrypted root (`--encrypt-root`) asks for a passphrase in the initramfs on every
boot. On a fleet that is a person at every console. SSO disk unlock lets the boot ask the mesh
instead: the machine proves who it is and the mesh hands back the key, so a node can come up
unattended when the mesh is reachable and still be unreadable when it is stolen.

## Rules (decided by the operator)

1. **Off by default.** `--sso-unlock` turns it on, `--no-sso-unlock` is the default. Every face
   has the switch: build flag, Studio GUI, TUI and CLI (the same option id in
   `core/desktop_spec`-style option tables, so the parity tests cover it).
2. **Requires `--encrypt-root` and `--with-sso`.** Asking for it without either is refused at
   argument parsing with the reason, not silently ignored.
3. **The passphrase slot always stays.** The installer's passphrase keyslot is never removed or
   replaced. SSO unlock is an additional keyslot. If the mesh is down, the identity provider is
   unreachable or the escrow is gone, the boot falls back to the ordinary passphrase prompt.
4. **Escrow first.** The key is stored in Vault and read back successfully BEFORE it is added as
   a LUKS keyslot. A failed or unverified escrow aborts the enrolment and leaves the disk with
   the passphrase slot only.
5. **Key custody is never in git and never in the image.** Same rule as every layer in
   `ENCRYPTION-AT-REST.md`.
6. **Local network only for the key path where the operator asks for it.** The default key
   provider is the mesh's own Vault; a per-node service can be plugged in later behind the same
   interface (see Providers).

## Mechanism

Enrolment (at install, or later with `sso-unlock enroll`, run as an administrator):

1. Generate a random 512-bit key on the node (in memory, `/dev/urandom`).
2. Authenticate to the mesh with the device flow (RFC 8628) against the domain's identity
   provider, exactly as the greeter does; the result is a short-lived token for this node's
   identity (`node-id` claim).
3. Write the key to Vault under `secret/disk-unlock/<node-id>` with a policy that lets only that
   node identity read its own path (and administrators list and delete). Read it back and compare.
4. Only then `cryptsetup luksAddKey` it as a new keyslot with a recognisable token label
   (`hugmesh-sso`). The passphrase slot is untouched.

Unlock (every boot, in the initramfs, a dracut module `sso-unlock`):

1. Bring up the network (DHCP on the link that has a carrier; the mesh address or the IdP name
   comes from the baked `/etc/hugmesh/sso-unlock.conf`: issuer URL, Vault URL, CA bundle).
2. Run the device flow. The code and URL are printed on the console and shown as a QR code where
   the console can; a person approves on another device. (A headless node uses the provider
   below instead.)
3. Exchange the token for a Vault token (JWT/OIDC auth, role `disk-unlock`), read the node's key
   path, pass the key to `cryptsetup open --key-file=-`.
4. Any step that fails, or no approval within a bounded wait (default 120 s, `sso_unlock_wait`),
   prints the reason and falls through to the passphrase prompt. Nothing hangs the boot and the
   reason is shown, not logged silently.

The key and token live only in initramfs memory and are zeroed after `cryptsetup open`.

## Providers

The unlock path asks a **key provider**; Vault with a person approving is the first. The
interface is small (`fetch(node_id, proof) -> key | refusal`), so a per-node service that
approves by policy (a machine identity with no person at the console) can replace the approval
step later. That is future work and needs its own review: it moves the trust from "a person
approved" to "the service decided".

## Threat model

| Case | Outcome |
|------|---------|
| Disk stolen, powered off | Unreadable: the key is not on the disk, only the passphrase slot is. |
| Whole node stolen, mesh still reachable | The thief still needs someone to approve the device flow, or a stolen provider credential. Revoke by deleting `secret/disk-unlock/<node-id>`; the next boot falls back to the passphrase. |
| Vault or IdP down | Passphrase prompt. |
| Node identity compromised | Delete the escrow, rotate (`sso-unlock rotate` re-enrols with a new key and removes the old keyslot), keep the passphrase. |
| Network attacker | Transport is TLS to the baked CA; the device-flow code is single use. |

Not claimed: protection against someone with physical access AND control of the mesh.

## Faces

* Build: `--sso-unlock` / `--no-sso-unlock`, plus `--sso-unlock-wait SECONDS` (default 120).
* Studio GUI: a switch on the Disk step, disabled with the reason until encrypted root and SSO
  are on. TUI: the same option as a command. CLI: the build flag, and
  `--print-specs` shows it.
* On a running node: `sso-unlock status|enroll|rotate|revoke`.

## Testing

* Unit: the option rules (refusals), the enrolment ordering (escrow before keyslot, abort on a
  failed read-back), the fallback on each failure.
* QEMU (aarch64 Frite and x86): a fake IdP and Vault in a container on the test network; boot the
  `--encrypt-root` installer image with the option on and assert (a) approval unlocks without the
  passphrase, (b) IdP down falls back to the prompt, (c) escrow deleted falls back, (d) the
  passphrase slot still opens the disk. `tests/qemu/frite-emmc-install.sh` already types the
  passphrase through the serial socket and is the base.

## Open questions

* Which Vault auth method the initramfs uses (JWT with the device-flow ID token is the plan).
* Whether enrolment at install time needs the mesh reachable, or whether `sso-unlock enroll`
  after first boot is the only path. Leaning to the second: the installer stays offline-capable.
* Secure Boot and measured boot interplay (a TPM2 slot already exists on x86, layer 1).
