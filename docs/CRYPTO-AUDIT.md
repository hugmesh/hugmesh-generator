# Cryptography audit & post-quantum / SHA-3 migration

This is an audit of every cryptographic choice this repo controls, the change made,
and the post-quantum (PQC) readiness of each. The goal is **crypto agility**: each
algorithm decision is one central knob that the brand or operator can re-tune
without editing logic. When OpenSSL, keytool, the JVM and Vault gain portable
support, stronger (including PQC) primitives can then be swapped in without
re-architecting.

This is a **real cluster that must still boot**. The defaults are therefore the
strongest that the deployed openssl, keytool, JVM and Vault stack handles
**interoperably today**. Where a primitive is not yet portable across all of them
(notably SHA-3 *inside* an X.509 signature, and true PQC KEM and signatures), it is
wired behind a gate and **documented as the migration path**. It is not forced into
a configuration that would fail to validate or fail to boot.

Evidence dated 2026-07-15 and 2026-07-16 was measured on the authoring host with
the tool versions named in each entry. It is a point-in-time result, not a
property of the images.

## Algorithm decisions

| # | Location | Usage | Old | New (default) | PQC-ready? | Notes / migration path |
|---|----------|-------|-----|---------------|------------|------------------------|
| 1 | `scripts/gen-keystores.sh` | Cluster CA + per-service mTLS leaf **key** | RSA-2048 | **RSA-4096** (knob `KEY_TYPE=ec` → EC P-384, `KEY_TYPE=ed25519` → Ed25519) | No (classical) | Raised, never lowered. Centralised: `KEY_TYPE`/`KEY_BITS`/`EC_CURVE`. Ed25519 is for this internal mTLS chain only (browsers refuse Ed25519 server certificates); its leaves carry `keyUsage=digitalSignature`, and `SIG_HASH` does not apply to it. A JVM TLS 1.3 mTLS handshake between two generated Ed25519 identities is tested in `tests/keystores/test-keystores-ed25519.sh` (#1177). PQC signatures (ML-DSA/SLH-DSA) are still blocked on keytool and JVM X.509 support. Evidence: "True PQC certificate signatures" below. |
| 2 | `scripts/gen-keystores.sh` | CA + leaf X.509 **signature digest** | default SHA-256 | **SHA-384** (`SIG_HASH`) — `sha384WithRSAEncryption` / `ecdsa-with-SHA384` | n/a (digest) | `SIG_HASH=sha3-384` is an opt-in only; the default is unchanged because a real mTLS handshake fails with it. Evidence: "SHA-3 inside X.509 certificate signatures" below. |
| 3 | `scripts/gen-keystores.sh` | Internal key↔cert **fingerprint** compare | `openssl sha256` | **SHA3-512** (`FP_HASH`, auto-falls back to SHA-512 if the host openssl lacks sha3) | Yes (hash) | No interop constraint (local compare only), so the highest-bit SHA-3 is used directly. |
| 4 | `specs/cluster/manifests/vault-pki/pki-init-configmap.yaml` | Vault `pki_int` self-gen root **key** | `key_type=rsa key_bits=2048` | **RSA-4096** (`PKI_KEY_TYPE`/`PKI_KEY_BITS`; `ec`/`384` and `ed25519` supported) | No (classical) | Kept in lockstep with row 1 so issued certs match the offline truststore. With `ed25519` the job sends Vault `key_bits=0 signature_bits=0`, and the two roles that serve a public name (`harbor`, `coturn`) are issued EC P-384 instead (`PKI_EDGE_*`), because browsers and TURN clients refuse Ed25519 server certificates. The same ML-DSA/SLH-DSA blocker as row 1 applies. |
| 5 | `specs/cluster/manifests/vault-pki/pki-init-configmap.yaml` | Vault issuing **roles** key + signature | `key_type=rsa key_bits=2048` (no `signature_bits`) | **RSA-4096 + `signature_bits=384`** (`PKI_SIG_BITS`) | n/a (digest) | `server_flag`/`client_flag`/`allowed_domains` unchanged. The SHA-3 signature path has the same gate as row 2: still blocked at the real-mTLS-handshake layer, not just the raw-crypto layer. |
| 6 | `specs/cluster/charts/hugmesh-gateway/templates/deployment.yaml` | In-pod keystore + TLS server config | PKCS12, no protocol floor | PKCS12 + **`server.ssl.enabled-protocols=TLSv1.3`** (`keystore.tlsProtocols`) | Path ready | TLS 1.3 is the prerequisite for PQC hybrid KEX (row 7). The PKCS12 store is unchanged (Spring-native). |
| 7 | `specs/cluster/charts/hugmesh-gateway/values.yaml` | TLS **key exchange** groups | JDK defaults (the old `keystore.pqcGroups` wrote a property nothing read) | **`keystore.namedGroups`** = `X25519MLKEM768,secp384r1,secp521r1`, passed as `-Djdk.tls.namedGroups`; the other Java services set the same with `x25519` last | **Yes (hybrid KEM)** | Measured 2026-12-31: Temurin 25.0.5.1 negotiates `X25519MLKEM768`; 25.0.3 ignores the unknown name and negotiates secp384r1. |
| 8 | `scripts/gen-cluster-secrets.sh`, gateway initContainer | Casdoor admin **password hash** | `openssl passwd -6` (SHA-512 crypt) | unchanged (SHA-512 crypt) | n/a (KDF) | Kept: `openssl passwd` has no argon2 option. The hash is write-only (see "Argon2id password KDF" below), so its strength has no real crack-resistance impact today. `gen-provision-keys.sh` also used `openssl passwd -6` for the KEYS-USB `users.json` hash, and that one matters: it lands in a real `/etc/shadow`. **Implemented as yescrypt on 2026-07-16, see row 12.** |
| 9 | `scripts/gen-cluster-secrets.sh`, gateway initContainer | Secret / store-password **generation** | `openssl rand` (CSPRNG) | unchanged | Yes (RNG) | Already a CSPRNG with high entropy. No change needed. |
| 10 | `scripts/gen-provision-keys.sh`, `sshd_config.d/hardened.conf`, `provision.sh` | SSH host/user keys + KEX | Ed25519 keys; KEX `sntrup761x25519-sha512`, `curve25519-sha256` | KEX **`mlkem768x25519-sha256`**, `sntrup761x25519-sha512`, `ecdh-sha2-nistp384`; classical `curve25519-sha256` removed. Host keys: **ECDSA P-384**; Ed25519 only when an older stick pins it | **KEX yes**, signatures no | See "NIST transition status" for what is still Ed25519 and when it must go. |
| 11 | `specs/etc/kubernetes/kubelet-config.yaml` | kubelet TLS cipher suites | ECDHE + AES-GCM (incl. SHA384) | TLS 1.3 only (`tlsMinVersion`) | **Yes (hybrid KEM)** | Measured on Kubernetes 1.34: TLS 1.2 refused, X25519MLKEM768 negotiated. |
| 12 | `scripts/gen-provision-keys.sh` (KEYS-USB `users.json` hashes), `build-*-stage4.sh` `--local-pass`, shared `scripts/_passhash-lib.sh` | **/etc/shadow password KDF** on the baked images (the offline-crack surface of a stolen device or image) | `openssl passwd -6` (SHA-512 crypt, `$6$` — CPU-only) | **yescrypt (`$y$`, memory-hard, libxcrypt default cost)** via shared `ph_crypt_hash`, generated with python3+ctypes against the host libcrypt and **round-trip self-verified before use**; falls back to `$6$` (`openssl passwd -6 -stdin`) on hosts whose libcrypt lacks yescrypt, the same idiom as row 3's `FP_HASH` | n/a (KDF) | IMPLEMENTED 2026-07-16, verified end to end (see the "/etc/shadow password KDF" entry). Consumers take the hash VERBATIM (`chpasswd -e` in `specs/etc/keys-provision/provision.sh` and `specs/etc/local.d/01-firstboot.start.tmpl`), and `provision.sh` already listed `$y$` as an accepted `device_password_hash` format, so no image-side change was needed. |
| 13 | `tests/stack/tls-front/default.conf`, `tests/stack/compose.local.yaml` | Local-stack HTTPS front door key exchange | nginx default groups (classical) | **`ssl_ecdh_curve X25519MLKEM768:SecP384r1MLKEM1024:secp384r1`** on all three server blocks; front image `nginx:1.29-alpine` (OpenSSL 3.5) | **Yes (hybrid KEM)** | Measured 2026-12-09: nginx 1.29 negotiates `X25519MLKEM768` with an `openssl s_client -groups X25519MLKEM768` client and falls back to secp384r1 for classical clients (X25519-only and P-256-only clients are refused since 2026-12-31); nginx 1.27 (OpenSSL 3.3) REFUSES TO START on the directive, so the image bump and the directive travel together (pinned by `studio/tests/test_tls_front_pq.py`). Certificates stay classical (see the followup on PQC signatures). |

## NIST transition status, 2026-12-31

Sources: the [follow-up joint statement of 2026-12-30](https://www.nist.gov/news-events/news/2026/12/usg-follow-joint-statement-post-quantum-cryptography)
(ODNI, ONCD, NSA, CISA, NIST) and the [NIST transition timelines](https://csrc.nist.gov/projects/crypto-transitions/timelines)
it points to, and the NSA advisory it links, "Immediate Actions to Push Toward Post-Quantum"
(PP-26-4956, December 2026).

What they ask, in short: DSA, IKE groups 22-24 and pairing-based cryptography must go immediately.
Curves under 384 bits (P-256, Ed25519) are deprecated now and disallowed after 2027-12-31. P-384,
P-521 and RSA >= 2048 stay acceptable through 2028. ML-KEM, ML-DSA and SLH-DSA are the destination.
NSA is stricter: elliptic curves other than P-384/P-521 and all EdDSA are to be replaced, RSA and DH
need >= 3072 bits, hashes SHA-384, AES 256-bit, TLS 1.3 wherever possible, and weaker curves are to be
removed from the preferences, not kept as fallbacks. ML-KEM-1024 and ML-DSA-87 are its requirement for
national security systems; HugMesh is not one and uses ML-KEM-768 hybrids first (ML-KEM-1024 is offered).

NSA's six actions: (1) inventory: this document; (2) TLS 1.3 and approved groups: done where listed;
(3) PQC certificate authorities: **blocked by Java** (see "Why the mesh CA is still classical"); roots
are RSA-4096, which NSA accepts as the base until then; (4) certificates and signing: new SSH keys are
P-384 and every signature this mesh makes can carry ML-DSA-87 beside Ed25519, see the rows below;
(5) updates: nginx, the JDK and coturn, done; (6) live detection: done on x86 nodes (Snort,
`specs/etc/snort/rules/weak-crypto.rules`, alert-only), not on the ARM and other images, which carry no
Snort. Isolating a device that raises an alert stays a manual decision.

| Tier | Item | Status |
|---|---|---|
| Immediate | DSA, IKE groups 22-24, pairings | A search of this repo's scripts and configuration found no use. Third-party images were not scanned |
| Done | TLS and SSH key exchange (rows 7, 10, 13) | ML-KEM hybrid first, P-384 fallback, nothing weaker in sshd, nginx or the gateway |
| Done | TLS 1.2 on akkoma, tuwunel, Vault and the local front door | TLS 1.3 only |
| Done | kubeadm certificates and local test certificates | RSA-2048 to RSA-3072 (new clusters only; kubeadm still signs with SHA-256) |
| Done | Headscale serving certificate, extension node certificate, new auditor keys | P-256 to P-384 |
| Already acceptable | Cluster CA and leaves (RSA-4096), Casdoor token signing (RS256; key size not measured) | revisit before 2029 |
| Done for new keys | SSH operator, dial and host keys; keys admin-bff issues; mesh-token issuer keys | ECDSA P-384. Existing Ed25519 keys keep working: a stick that pins an Ed25519 host key still serves it, and sshd still accepts Ed25519 login keys. **Re-mint sticks and replace those keys by 2027-12-31** |
| Ready, **off until a key is set** | Device-registry, domain, storage, VPN, Tor and go-live exports; build provenance; published images | ML-DSA-87 signature beside Ed25519. A verifier that holds an ML-DSA key requires both; one that does not checks Ed25519 as before. Turn-on order: `DEVICE-REGISTRY-KEY-ROTATION.md`, section 8 |
| **Open**, by 2027-12-31 | `x25519` as the last TLS group of the Java services other than the gateway | kept because they call outside hosts (mail, video, GitHub); drop once those are known to take ML-KEM or P-384 |
| Done (new clusters) | kube-apiserver, controller-manager, scheduler, etcd, kubelet | TLS 1.3 only. Measured on a running 1.34 cluster: TLS 1.2 refused, X25519MLKEM768 negotiated on all but etcd, whose hybrid group needs etcd 3.6.5 or newer. From Kubernetes 1.36, `provision.sh` also limits the groups to X25519MLKEM768, P-384 and P-521; 1.35 has no such setting and still accepts X25519 and P-256. An existing cluster needs its static pod manifests edited |
| Done, one gap | coturn 4.19.2 | TLS and DTLS 1.3 only, X25519MLKEM768 first. It still accepts X25519 and P-256 alone: its one group option falls back to P-256, and it ignores the OpenSSL configuration |
| Upstream | Kubelet and kubeadm client certificates | Kubernetes generates kubelet keys as P-256, with no setting |
| **Open**, by 2027-12-31 | `KEY_TYPE=ed25519`, `PKI_KEY_TYPE=ed25519`, and Studio accepting P-256/Ed25519 CAs | opt-in only; do not choose them for a new mesh |
| Upstream | WireGuard/Tailscale (Curve25519), Tor v3 onions (Ed25519), passkeys (ES256), cosign | no replacement available to this repo; keep the TLS or SSH layer inside the tunnel |

### Why the mesh CA is still classical (measured 2026-12-31)

Vault is not the blocker: 2.2 and newer issue ML-DSA roots, intermediates and leaves (`key_type=ml-dsa`; the
strength is `parameter_set`, and `key_bits` is ignored). Java is. JDK 25.0.5.1 and 27.0.1.1 both refuse a
TLS handshake in which any certificate of the chain is ML-DSA, including a P-384 leaf under an ML-DSA-87
CA ("No available authentication scheme"). Go 1.27 completes the same mTLS handshake. Every Spring
service here authenticates with mTLS, so switching the CA today would stop the mesh. Re-test with each JDK
release; move Vault to 2.2 or newer first when it passes.

## Post-quantum inventory, 2026-12-09 (every classical primitive found, and its status)

Two threats, two urgencies. **Key exchange** is exposed to "harvest now, decrypt later", so a
hybrid KEM (X25519 + ML-KEM) matters first. **Signatures and certificates** can only be forged once
a quantum computer exists, so they move when verifiers support it. A 256-bit symmetric key
(AES-256-GCM, SHA-384/512, SHA3) keeps >= 128-bit strength against Grover and needs no change; the
"4096-bit" figures in the rows above apply to RSA, which is classical either way.

| Where | Primitive | Status | Blocker / next step |
|---|---|---|---|
| Local-stack HTTPS front door | TLS 1.3 key exchange | **Hybrid X25519MLKEM768 first** (row 13) | none |
| Gateway and other Java services | TLS key exchange | **Hybrid X25519MLKEM768** by default on Temurin 25.0.5.1; the gateway chart also pins the order (row 7) | the other services keep `x25519` last for outside hosts |
| In-cluster nginx (akkoma, tuwunel, agent-GPU pool; assistant and tuwunel as clients) | TLS key exchange | **Hybrid X25519MLKEM768 first**, P-384 the only classical fallback (nginx 1.29) | none |
| SSH (sshd) | key exchange | **Hybrid mlkem768x25519-sha256 first** (row 10) | none |
| SSH host / user keys | ECDSA P-384 signatures (older keys: Ed25519) | classical | OpenSSH 10.6 has the composite `ssh-mldsa44-ed25519`; needs that version on every node and an sshj that can verify it |
| Cluster / Vault PKI certificates | RSA-4096 / ECDSA P-384, SHA-384 | classical, strong today | PQC certificate signatures (ML-DSA) need JDK, Vault and client support |
| Let's Encrypt / public certificates | RSA / ECDSA | classical | CAs issue no PQC certificates yet |
| Device registry + mesh-trust provenance | detached Ed25519 plus optional **ML-DSA-87** (`registry-pub.mldsa87`, `foreign-provenance-pub.mldsa87`) | **post-quantum once the key is set** | the node and the build host need OpenSSL 3.5 |
| WireGuard / Tailscale / headscale | Curve25519 handshake | classical | no PQ in headscale/Tailscale; Rosenpass is the only deployed PQ layer for WireGuard |
| Tor onion services | Ed25519 v3 | classical | protocol-level, outside this repo |
| Android auditor release key | ECDSA P-384 (new keys; an existing P-256 key is unchanged) | classical | Android signing has no PQC scheme |
| Studio encrypted mesh export | AES-256-GCM, scrypt, **ML-KEM-1024** | **post-quantum** | none (python-cryptography >= 47) |

New code in this repo uses ML-KEM-1024 / AES-256-GCM / SHA-384+ by default; a classical-only
primitive is added only where the verifier cannot yet accept anything else, and is listed above.


## Centralised knobs (crypto agility)

Override these to re-tune the whole chain. No logic edits are needed.

| Knob | File | Default | Effect |
|------|------|---------|--------|
| `KEY_TYPE` | `gen-keystores.sh` (env/`brand.conf`) | `rsa` | `rsa`, `ec` or `ed25519` for the CA + every leaf (`ed25519`: internal mTLS only) |
| `KEY_BITS` | `gen-keystores.sh` | `4096` | RSA modulus bits |
| `EC_CURVE` | `gen-keystores.sh` | `P-384` | named curve when `KEY_TYPE=ec` |
| `SIG_HASH` | `gen-keystores.sh` | `sha384` | X.509 signature digest (set `sha3-384` to trial SHA-3 certs) |
| `FP_HASH` | `gen-keystores.sh` | `sha3-512`→`sha512` | internal fingerprint digest |
| `PKI_KEY_TYPE` / `PKI_KEY_BITS` / `PKI_SIG_BITS` | `pki-init-configmap.yaml` (Job env) | `rsa` / `4096` / `384` | Vault-issued cert strength (`PKI_KEY_TYPE=ed25519` keeps the public-name roles on EC P-384) |
| `keystore.tlsProtocols` | gateway `values.yaml` | `TLSv1.3` | served TLS protocol floor |
| `keystore.namedGroups` | gateway `values.yaml` | hybrid, then P-384 | TLS key-exchange groups, in order |
| `PH_KDF` | `scripts/_passhash-lib.sh` (env) | auto (`yescrypt`→`sha512crypt`) | /etc/shadow password KDF; `sha512crypt` forces the `$6$` fallback |

## Documented-as-followup (NOT yet implemented, with reason)

- **SHA-3 inside X.509 certificate signatures** (rows 2, 5). Re-tested 2026-07-15
  with OpenSSL 3.6.3 and Temurin JDK/keytool 25.0.3, the JDK family the gateway is
  pinned to. A `SIG_HASH=sha3-384` RSA cert and EC cert both pass `openssl verify`.
  A standalone JCA `Certificate.verify()` and a `PKIXCertPathValidator` call also
  pass: `SunRsaSign` and `SunEC` do implement `SHA3-384withRSA` and
  `SHA3-384withECDSA` outside a TLS context. But a real loopback **mTLS handshake**
  using those exact keystores fails on both sides:
  `CertPathValidatorException: Algorithm constraints check failed on signature
  algorithm: SHA3-384withRSA` (the same for `SHA3-384withECDSA`). TLS 1.3's
  negotiated `signature_algorithms` codepoint set (`ecdsa_secp*`, `rsa_pss_*`,
  `rsa_pkcs1_sha{256,384,512}`, …) has no SHA3 entry, so SunJSSE's handshake-time
  `AlgorithmChecker` rejects the signature even though the raw JCA primitive works.
  Forcing it would break mTLS and stop services booting. SHA-3 IS used today for
  non-signature hashing (row 3).
  Migration: flip `SIG_HASH=sha3-384` (and the `PKI_SIG_BITS` equivalent) once the
  deployed JVM adds a TLS `signature_algorithms` codepoint for SHA3-based RSA/ECDSA
  cert signatures, not just JCA-level verify support.
- **True PQC certificate signatures (ML-DSA / SLH-DSA)** (rows 1, 4). Re-tested
  2026-07-15. OpenSSL 3.6.3 has **native** ML-DSA-65 and SLH-DSA-SHA2-128s support
  (no oqs-provider needed) and issues real certs that pass `openssl verify`.
  Temurin JDK 25.0.3 parses ML-DSA certs and self-verifies the CA
  (`Certificate.verify()` OK, `KeyFactory.getInstance("ML-DSA-65")` resolves through
  the `SUN` provider). But the per-service **identity** keystore step in
  `gen-keystores.sh` (`keytool -importkeystore` of a PKCS12 key and cert into JKS)
  still hard-fails: `UnrecoverableKeyException: Cannot parse input` for ML-DSA, and
  `... KeyFactory not available` for SLH-DSA. There is no portable X.509 + keytool +
  JVM **identity-keystore** support yet.
  **2026-12-31:** keytool on 25.0.5.1 now does that conversion for ML-DSA, but Java's TLS still
  refuses such chains; see "Why the mesh CA is still classical".
- **Argon2id password KDF** (row 8). A 2026-07-15 downstream trace of
  `scripts/gen-cluster-secrets.sh`'s `CASDOOR_ADMIN_HASH` (`openssl passwd -6`,
  Vault field `casdoor.admin_password`) found that it is **never read** from that
  document. Every ExternalSecret and init-job path uses `admin_password_plain`
  instead (it ends up as `/secrets/admin/password`, is POSTed in plaintext to
  Casdoor's `/api/login` or add-user call, and Casdoor re-hashes it with bcrypt
  server-side). So upgrading this hash to argon2id would be cosmetic, and no
  portable offline argon2 tool is proven to exist in the real provisioning pipeline
  (an `argon2` CLI happened to be on the authoring host). It is left unchanged.
  (`manifests/casdoor-domain/external-secrets.yaml` does read a property named
  `admin_password`, but from the per-domain path `<slug>/casdoor`, which
  `gen-cluster-secrets.sh` does not write. That path is operator-seeded.)
  Postgres stays on `scram-sha-256`. The separate `-6` hash that
  `gen-provision-keys.sh` generated for the KEYS-USB `users.json` (it reaches the
  real `/etc/shadow` through `chpasswd -e`) did matter for offline crack
  resistance. **Resolved 2026-07-16: implemented as yescrypt (row 12 and the next
  entry).**
- **/etc/shadow password KDF → yescrypt** (row 12). **IMPLEMENTED 2026-07-16**,
  verified leg by leg on the same "host portage tree = what the image builders
  bake" proxy that row 10 uses for OpenSSH. The builders install `@system` unpinned
  from this tree, and `emerge -pv --nodeps` showed
  `[ebuild R] sys-libs/libxcrypt-4.4.38-r1` and `[ebuild R] sys-apps/shadow-4.19.4`,
  so installed equals tree-latest for both the crypt library and the `chpasswd`
  consumer.
  - *Consumer chain (the hash is passed verbatim, so a generator-side upgrade is
    enough):* `gen-provision-keys.sh` `gen_hash` → `users.json` `password_hash` →
    `provision.sh`: `printf '%s:%s\n' "${name}" "${phash}" | chpasswd -e` (and
    `printf 'root:%s\n' "${rhash}" | chpasswd -e`). For builders, `--local-pass` →
    `@@LOCAL_PASSHASH@@` → `01-firstboot.start.tmpl`:
    `echo '@@DEFAULT_USER@@:@@LOCAL_PASSHASH@@' | chpasswd -e`.
  - *libcrypt leg:* python3+ctypes against the installed libxcrypt.
    `crypt_gensalt(b"$y$", 0, NULL, 0)` returned the setting
    `$y$j9T$P7XOobas1htA4lO03w8HL1`. `crypt(pw, setting)` produced
    `$y$j9T$P7XOobas1htA4lO03w8HL1$Htqzn1RZJu0cDrCrjkoaPuN3HuMsmgukNuQV3bYRLO5`.
    `crypt(pw, hash) == hash` was `True` for the correct password and `False` for a
    wrong one, on **both** `libcrypt.so.2` and the compat `libcrypt.so.1` ABI.
  - *chpasswd leg:* on this host and tree, `chpasswd --help` lists
    `-c, --crypt-method METHOD (one of NONE DES MD5 SHA256 SHA512 BCRYPT YESCRYPT)`.
    Piping `alice:$y$j9T$...` into `chpasswd -e -P <throwaway-root>` (a scratch
    `etc/{passwd,shadow,group}` tree; the real `/etc/shadow` was never touched)
    exited 0 and landed the hash **verbatim**:
    `alice:$y$j9T$RJaJ.KQhBRwpG53DVWN8W/$HEZ...:20650:0:99999:7:::`. It then
    re-verified through `crypt()` (the pam_unix login path): correct password
    `True`, wrong password `False`.
  - *Tool choice (why python3+ctypes):* `openssl passwd` has **no yescrypt mode**
    (only `-6`/`-5`/`-1`/apr1/aixmd5/crypt). `mkpasswd` (whois) is not installed
    and would be a NEW hard dependency. Python 3.13+ **removed** the stdlib `crypt`
    module (`ModuleNotFoundError: No module named 'crypt'` on this host's 3.14.6).
    `python3` is already a hard dependency of `gen-provision-keys.sh` (its existing
    `for t in openssl ssh-keygen python3` check), and ctypes→libcrypt adds no new
    package. `ph_crypt_hash` self-verifies every hash before it emits it, and
    otherwise falls back to the exact pre-change `$6$` behaviour (the fallback is
    exercised in `tests/scripts/test-passhash-lib.sh`), so a glibc-era host without
    yescrypt still provisions.
  - *Not verifiable there:* an actual image boot (no QEMU or container in that
    environment). The image-side pieces are the same libxcrypt and shadow versions
    this was proven against, installed from the same unpinned tree.
## Unchanged on purpose (already strong)

- Postgres auth: `--auth-host=scram-sha-256` in the dedicated app databases'
  manifests (admin-bff, mod-bff, user-bff, federation, forum-bff, wiki-bff,
  mesh-bff, character-forge-bff, route-access, phpBB, Headwind) — kept. The
  casdoor, casdoor-games and casdoor-domain Postgres, akkoma-db and the
  observability Postgres manifests do not set it (`grep scram` finds nothing in
  them).
- SSH: existing Ed25519 user keys still work; new ones are ECDSA P-384 (see "NIST transition status").
- Secret generation: `openssl rand` CSPRNG — kept.
- No algorithm was weakened. RSA only went **up** (2048 → 4096). Digests only went
  **up** (SHA-256 → SHA-384 / SHA-3).

## ✅ Supply-chain hardening (landed)

The build's remote trust roots are now verified fail-closed in **all ten**
`build-*-stage4.sh` builders (each one calls the `dlv_verify_*` helpers). One
shared, audited implementation:
[`scripts/_download-lib.sh`](../scripts/_download-lib.sh), unit-tested by
`tests/scripts/test-download-verify.sh`.

- **Gentoo stage3 tarball** — `dlv_verify_stage3`. The matching `.DIGESTS(.asc)` is
  fetched and GPG-verified against the pinned Gentoo release-engineering key
  (fingerprint knob `DLV_GENTOO_KEY`; air-gapped builds use `DLV_OFFLINE_KEYRING`).
  Then the tarball's SHA512/SHA256 is checked against the signed DIGESTS. Any
  signature or checksum failure (or a missing signature or entry) **aborts the
  build** and deletes the unverified file. It never warns and continues.
- **headscale / tailscale binaries** — verified against the publishers' digests
  before install or extract. headscale uses `checksums.txt` through
  `dlv_verify_from_sumsfile` and fails closed when the basename is absent.
  tailscale uses the `<tgz>.sha256` sidecar through `dlv_verify_sha256_sidecar`. A
  mismatch aborts.
- **De-defaulted baked-in credentials** — the first-boot finaliser
  (`specs/etc/local.d/01-firstboot.start.tmpl`) no longer bakes any known default
  password. Real credentials come from the KEYS USB (`users.json` crypt(3) hashes:
  yescrypt `$y$` preferred, `$6$` fallback; row 12). A keyless boot mints a
  **random one-time** password (forced change on first login) and locks root.
  Standalone desktops take a build-time crypt(3) **hash** (`--local-pass`), never
  plaintext.
