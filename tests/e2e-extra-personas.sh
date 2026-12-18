# shellcheck shell=sh
# e2e-extra-personas.sh — the ONE definition of the e2e personas that are not in
# seed-accounts.sh's default SYSTEMS_ROLE_USERS catalogue.
#
# WHY THIS FILE EXISTS. Two lanes seeded Casdoor from two different lists:
#
#   compose  tests/stack/seed-e2e.sh   BASE_SPECS + its own inlined EXTRA_SPECS
#   kind     bootstrap-kind.sh         seed-accounts.sh --roles, no override at all
#
# so the kind cluster never got `e2e-fleet`, `e2e-superadmin`, `e2e-banned` or the
# ad-hoc UI personas. Live symptom, 2026-08-06, spec 29 against a fully working
# cluster:
#
#     native login e2e-fleet -> 401 — the persona must be seeded
#
# which reads like a broken login and is really a persona that was never created.
# Exactly the same shape as the Cassandra role that did not exist reading as a
# rotated password. The compose lane was right and the cluster lane was behind —
# the recurring theme of docs/KIND-SSO-E2E-FINDINGS.md.
#
# Sourced by BOTH lanes. Adding a persona here reaches compose and kind together,
# which is the entire point; tests/scripts/test-e2e-persona-catalogue.sh fails the
# build if either lane stops consuming it.
#
# Format is seed-accounts.sh's: "username:ROLE_A,ROLE_B:passwordEnv", space
# separated. A passwordEnv that is unset falls back to the shared E2E_PASSWORD,
# which is GENERATED per run (tests/stack/e2e-password.sh) rather than a fixed
# literal — see that file's header for the resolution chain.

# ROLE_SUPERADMIN persona. Defaults to e2e-superadmin so ordinary e2e runs (and
# every UI spec that logs in as e2e-superadmin) are unchanged. The from-scratch
# local-mesh bootstrapper bridges the minted CASDOOR_SUPERADMIN_USERNAME in via env
# so the seeded login matches the username it advertised to the operator. Expected
# to be a simple slug (no '@'/spaces) so the Casdoor legal name equals the login.
SUPERADMIN_PERSONA="${CASDOOR_SUPERADMIN_USERNAME:-e2e-superadmin}"

# e2e-fleet: a PURE fleet owner (ROLE_FLEET_ADMIN + ROLE_USER, deliberately NO
# ROLE_ADMIN) — the one principal among the 9 seeded mfa_required rows that
# decide() can MFA-gate at the compose default (enabled=true, floor off). See
# docs/MFA-ROLLOUT.md §3.1: SUPERADMIN/ADMIN/GAME-MASTER short-circuit BEFORE
# decide() until the privileged floor is on, a pure fleet owner does not — so
# granting this persona ROLE_ADMIN would silently turn the gateway MFA leg of
# tests/e2e/specs/29-mfa-privileged-floor.spec.ts into a vacuous pass. That spec
# asserts the absence of ROLE_ADMIN before it asserts the 403.
#
# e2e-banned / the @gmail.com personas / dragoneer: the ad-hoc UI-suite handles.
# Platform access is an explicit grant (ROLE_MATRIX / ROLE_MASTODON; there is no auto-grant at registration),
# and specs 04, 07 and 17 ("five basic users ... reach Matrix + Mastodon", the provisioned user, the APPROVED
# identity) assert that those users reach both surfaces, so those personas carry both roles. rbac-plain,
# rbac-login-user and rbac-pending stay bare ROLE_USER: they are the denial controls.
# Against a real Casdoor /bff/login validates an existing account only, so each
# must be pre-seeded as a bare ROLE_USER or the login 401s at setup and the
# denial/role assertions never run.
#
# The e2e-user-2 ... e2e-matrix-unlock-victim rows at the end of the list below
# are the UI-suite personas (hugmesh-generator #618). Each UI repo's
# e2e/tests/helpers/roles.ts once signed in as names no seed created (admin-domain-a,
# forum-mod, tube-user, ...), so its "is logged in" rows could not run against a
# stack this repo brings up. The rosters now use e2e-* names only: the ones above
# where the roles already match, and these where no seeded account had the roles
# the suite needs. One set of test accounts, named one way.
#
# Two of a kind (e2e-user-2, e2e-mod-2, e2e-forum-2, e2e-matrix-2, e2e-mastodon-2/-3,
# e2e-tube-2) exist because those suites act with two DIFFERENT accounts of the same
# tier at once (one acts, the other observes, or one is the target).
# The <service>-<tier> personas carry the service's access role on top of the tier,
# because a tier role alone does not grant a platform account (see above: platform
# access is an explicit grant). e2e-tube-ungranted holds ROLE_TUBE on purpose: the
# tube suite asserts the BFF's own per-user grant refuses it even though the route
# admits it.
# ROLE_FORUM_MOD and ROLE_GAMES_SERVICES_ADMIN/_RUNNER are DERIVED (forum reconcile /
# games-services-*-sync Jobs), so e2e-forum-mod and e2e-games-services-* hold the
# INPUTS to those derivations, never the derived role itself.
# e2e-role-grant-victim (admin-ui) and e2e-matrix-unlock-victim (matrix-ui) are the
# fixed targets the suites grant ROLE_MATRIX to and revoke it from. Casdoor can only
# change roles on an account that exists, so they are seeded bare ROLE_USER, the
# state each scenario starts and ends in.
E2E_EXTRA_PERSONAS="\
${SUPERADMIN_PERSONA}:ROLE_SUPERADMIN:E2E_SUPERADMIN_PASSWORD \
e2e-banned:ROLE_USER:E2E_BANNED_PASSWORD \
e2e-fleet:ROLE_FLEET_ADMIN,ROLE_USER:E2E_FLEET_PASSWORD \
admin@hugmesh.net:ROLE_ADMIN,ROLE_USER:E2E_PASSWORD \
alice@gmail.com:ROLE_USER,ROLE_MATRIX,ROLE_MASTODON:E2E_PASSWORD \
bob@gmail.com:ROLE_USER,ROLE_MATRIX,ROLE_MASTODON:E2E_PASSWORD \
carol@gmail.com:ROLE_USER,ROLE_MATRIX,ROLE_MASTODON:E2E_PASSWORD \
dave@gmail.com:ROLE_USER,ROLE_MATRIX,ROLE_MASTODON:E2E_PASSWORD \
eve@gmail.com:ROLE_USER,ROLE_MATRIX,ROLE_MASTODON:E2E_PASSWORD \
frank@gmail.com:ROLE_USER,ROLE_MATRIX,ROLE_MASTODON:E2E_PASSWORD \
dragoneer:ROLE_USER,ROLE_MATRIX,ROLE_MASTODON:E2E_PASSWORD \
rbac-plain@gmail.com:ROLE_USER:E2E_PASSWORD \
rbac-login-user@gmail.com:ROLE_USER:E2E_PASSWORD \
rbac-pending@gmail.com:ROLE_USER:E2E_PASSWORD \
rbac-approved@gmail.com:ROLE_USER,ROLE_MATRIX,ROLE_MASTODON:E2E_PASSWORD \
e2e-user-2:ROLE_USER:E2E_USER_2_PASSWORD \
e2e-mod-2:ROLE_MOD:E2E_MOD_2_PASSWORD \
e2e-forum-2:ROLE_FORUM,ROLE_USER:E2E_FORUM_2_PASSWORD \
e2e-forum-mod:ROLE_MOD,ROLE_FORUM,ROLE_USER:E2E_FORUM_MOD_PASSWORD \
e2e-wiki-mod:ROLE_MOD,ROLE_WIKI,ROLE_USER:E2E_WIKI_MOD_PASSWORD \
e2e-matrix-2:ROLE_MATRIX,ROLE_USER:E2E_MATRIX_2_PASSWORD \
e2e-matrix-mod:ROLE_MATRIX,ROLE_MOD,ROLE_USER:E2E_MATRIX_MOD_PASSWORD \
e2e-matrix-admin:ROLE_MATRIX,ROLE_ADMIN,ROLE_USER:E2E_MATRIX_ADMIN_PASSWORD \
e2e-matrix-superadmin:ROLE_MATRIX,ROLE_SUPERADMIN,ROLE_ADMIN,ROLE_USER:E2E_MATRIX_SUPERADMIN_PASSWORD \
e2e-mastodon-2:ROLE_MASTODON,ROLE_USER:E2E_MASTODON_2_PASSWORD \
e2e-mastodon-3:ROLE_MASTODON,ROLE_USER:E2E_MASTODON_3_PASSWORD \
e2e-mastodon-mod:ROLE_MASTODON,ROLE_MOD,ROLE_USER:E2E_MASTODON_MOD_PASSWORD \
e2e-mastodon-admin:ROLE_MASTODON,ROLE_ADMIN,ROLE_USER:E2E_MASTODON_ADMIN_PASSWORD \
e2e-mastodon-superadmin:ROLE_MASTODON,ROLE_SUPERADMIN,ROLE_ADMIN,ROLE_USER:E2E_MASTODON_SUPERADMIN_PASSWORD \
e2e-tube:ROLE_TUBE,ROLE_USER:E2E_TUBE_PASSWORD \
e2e-tube-2:ROLE_TUBE,ROLE_USER:E2E_TUBE_2_PASSWORD \
e2e-tube-ungranted:ROLE_TUBE,ROLE_USER:E2E_TUBE_UNGRANTED_PASSWORD \
e2e-tube-admin:ROLE_TUBE,ROLE_ADMIN,ROLE_USER:E2E_TUBE_ADMIN_PASSWORD \
e2e-tube-superadmin:ROLE_TUBE,ROLE_SUPERADMIN,ROLE_USER:E2E_TUBE_SUPERADMIN_PASSWORD \
e2e-owncast:ROLE_OWNCAST,ROLE_USER:E2E_OWNCAST_PASSWORD \
e2e-owncast-admin:ROLE_OWNCAST,ROLE_ADMIN,ROLE_USER:E2E_OWNCAST_ADMIN_PASSWORD \
e2e-owncast-superadmin:ROLE_OWNCAST,ROLE_SUPERADMIN,ROLE_USER:E2E_OWNCAST_SUPERADMIN_PASSWORD \
e2e-games-services-admin:ROLE_GAMES_SERVICES,ROLE_ADMIN,ROLE_USER:E2E_GAMES_SERVICES_ADMIN_PASSWORD \
e2e-games-services-runner:ROLE_GAMES_SERVICES,ROLE_MOD,ROLE_USER:E2E_GAMES_SERVICES_RUNNER_PASSWORD \
e2e-role-grant-victim:ROLE_USER:E2E_ROLE_GRANT_VICTIM_PASSWORD \
e2e-matrix-unlock-victim:ROLE_USER:E2E_MATRIX_UNLOCK_VICTIM_PASSWORD \
"

# The second-tenant (brand-B Casdoor) personas, seeded by tests/stack/seed-e2e.sh leg
# 1b only when CASDOOR_BRAND_B_URL is set. The UI suites' cross-domain rows (a
# domain-a admin DENIED on a domain-b resource, and the like) act as these. Same
# names on purpose across the two brands would be ambiguous in a report, so the
# brand is in the handle.
E2E_TENANT2_PERSONAS="\
e2e-tenant2-user:ROLE_USER:E2E_TENANT2_PASSWORD \
e2e-tenant2-admin:ROLE_ADMIN,ROLE_USER:E2E_TENANT2_ADMIN_PASSWORD \
e2e-tenant2-mod:ROLE_MOD:E2E_TENANT2_MOD_PASSWORD \
e2e-tenant2-superadmin:ROLE_SUPERADMIN:E2E_TENANT2_SUPERADMIN_PASSWORD \
e2e-tenant2-forum:ROLE_FORUM,ROLE_USER:E2E_TENANT2_FORUM_PASSWORD \
e2e-tenant2-matrix:ROLE_MATRIX,ROLE_USER:E2E_TENANT2_MATRIX_PASSWORD \
e2e-tenant2-mastodon:ROLE_MASTODON,ROLE_USER:E2E_TENANT2_MASTODON_PASSWORD \
e2e-tenant2-owncast:ROLE_OWNCAST,ROLE_USER:E2E_TENANT2_OWNCAST_PASSWORD \
e2e-tenant2-owncast-admin:ROLE_OWNCAST,ROLE_ADMIN,ROLE_USER:E2E_TENANT2_OWNCAST_ADMIN_PASSWORD \
"
