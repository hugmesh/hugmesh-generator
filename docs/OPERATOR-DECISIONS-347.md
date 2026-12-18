# Operator decisions 27 to 51 (issue #347)

The operator answered the open lines of issue #347 on 2026-12-18. This page records the answers and where each one is built, so the code and the docs can be read without the thread. `Status` is as of 2026-12-18.

## Model in one paragraph

A **brand** is essentially the superdomain: themes and configuration attached to it act as the defaults for the other domains. The platform owner is the mesh owner, and a superadmin can be a user on every domain. The literal domain `hugmesh` is a default for automated testing only. Outside tests the default must come from the domain that has go-live configured, so a domain with go-live configured goes live when the stack is started locally or from a built image, with no extra fields to fill in.

## Answers

| # | Question | Answer | Status |
|---|---|---|---|
| 27 | Publish the Java libraries through a packages chain, or build from source? | Packages chain by default. Building from source only when a flag is given. The flag is offered in the CLI, the GUI, the TUI and the web UI. | Not started. |
| 28 | Reinstate the hard deny row for `/bff/superadmin/games-services/**` at the public door? | No. Keep the MFA floor: a superadmin reaches it after a second factor. | Nothing to build. |
| 29 | Element fields that block the RBAC and ApplicationSet design (admin-bff-api#6) | Define them and fix. | Not started. |
| 30 | Make `hugmesh` the live default domain everywhere? | No. `hugmesh` is the default only when testing. Otherwise the default comes from the domain with go-live configured, with enough defaults that no field needs typing. | Design recorded; resolver not started. |
| 31 | The wiki re-stamp target setting becomes load-bearing at startup | Accepted. | None. |
| 32 | What may the `e2e-ungated` refusal refuse, and may it be overridden? | Whatever the tests need to be comprehensive. An override may exist. | Not started. |
| 33 | Brand-picker behaviours left open (wiki-ui#3) | Fix. | Not started. |
| 34 | Consequences of the shared ConfigMap (admin-bff-api#9) | Fix. | Not started. |
| 35 | How a remote learns another remote's `remoteEntry` URL | It belongs in the lane config and in the options in the GUI, TUI and CLI. | Not started. |
| 37 | App-profile schema vocabulary (admin-bff-api#55) | Fix. | Not started. |
| 38 | Vault writer and reader disagree for every brand except `hugmesh` (#285) | Make domains and brands work as described in the model above. | Not started. |
| 39 | Payload pre-fetch runs after three base-layer merges | Accepted as landed. | None. |
| 40 | The compose route table is not aligned (#366) | Align it. | Not started. |
| 41 | The gateway's baked fallback floor has no `/bff/superadmin/**` row | Add it, after a security review. | Already present in the gateway (`CanonicalSeed.fe()`); nothing to add. |
| 42 | What feeds the per-domain Casdoor ApplicationSet its elements | The options chosen when a domain is created in the GUI, TUI or CLI, or creating a domain on the web as superadmin. | Not started. |
| 43 | Two spellings of the GitLab-registry settings; runners that cannot reach the registry | Fix. | Not started. |
| 44 | Should `kind-halt` suspend ArgoCD auto-sync? | Yes. | Built: `scripts/kind-halt.sh` suspends the apps and scales workloads to zero; `kind-resume` undoes it. |
| 46 | MFA role-policy scope for SUPERADMIN | Cross-domain reach (option B). | Already built in admin-bff: `?domain=` on list and set, with tests. |
| 48 | Is GitHub Actions a merge gate? | No. GitLab post-merge is the pipeline. | Policy only. |
| 49 | Leave `/bff/mfa/**` implicit or pin it? | Pin it, and verify it is secure. | In review: generator #1491 (cluster seed) and gateway #100 (baked seed). |
| 50 | Who applies a Matrix instance block? | An admin. | Not started. |
| 51 | Unblocking a Matrix user | Allow it wherever Matrix supports it; say so in the UI where it does not. | Not started. |

## Notes for implementers

- Do not add `hugmesh` as a fallback in new non-test code. Resolve the domain from the explicit option, then the domain with go-live configured, and use `hugmesh` only in a test lane.
- The `/bff/mfa/**` row is `ROLE_USER` on purpose. Every principal floors to `ROLE_USER`, so users, moderators and login sessions still reach MFA enrolment and step-up. `mfa_required` stays false on it.
