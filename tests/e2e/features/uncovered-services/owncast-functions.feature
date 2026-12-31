# The owncast FUNCTION surface — what a person can actually DO with live
# streaming, as opposed to whether the console renders.
#
# owncast-console.feature already pins the shell and the nav. This file drives the
# four consoles behind that nav and states, by name, the one function
# that cannot be driven yet. Read it next to the derived matrix in
# media-games-function-matrix.feature: this one is the journeys, that one is the
# arithmetic that says whether the journeys still cover the roster.
#
# THE ROLE MODEL, WHICH IS SHARPER THAN "ADMIN CAN DO ADMIN THINGS":
#   STREAM     = ROLE_OWNCAST alone   -> "My Stream". An admin is NOT a streamer.
#   MANAGE     = admin | superadmin   -> the Broadcast grants ACTION form.
#   MANAGE_ALL = superadmin ALONE     -> the active-grants list + the per-principal
#                                        history, which are SEPARATE PANELS INSIDE
#                                        the same grants page an admin can open.
#   MODERATE   = mod | admin | superadmin (in-remote) — but the HOST mount guard
#                is admin | superadmin | ROLE_OWNCAST, so a BARE MOD, the persona
#                the moderation view was built for, never reaches /owncast at all.
#
# That MANAGE vs MANAGE_ALL split is the whole reason this file exists. An
# assertion that the grants page opens is green for an admin and a superadmin
# alike; only asking which PANELS rendered can tell them apart, and a regression
# that leaked the superadmin read surface to every admin would pass every
# "is the console there" test in the suite.
#
# Every driven scenario is tagged @env:docker, so with no stack running it SKIPS
# naming the exact command to start one instead of failing on a socket error.
@service:owncast @layer:ui
Feature: What each role can actually do inside the Owncast console

  # ── console: the CLI half of the same question ────────────────────────────
  #
  # Tagged @interface:cli deliberately: the console's browser coverage already
  # exists in owncast-console.feature, and re-driving it here would fragment the
  # journey across two files. What was NOT covered anywhere is the claim
  # underneath it — that the mesh the operator brings up actually contains an
  # owncast UI to mount. That is a shell question with a transcript answer, and it
  # runs with nothing started.
  @function:console @interface:cli @layer:ui
  Scenario: the committed compose stack really defines an owncast UI to mount @function:console @interface:cli @layer:ui @service:owncast
    When I run the shell command "grep -n hugmesh-owncast-ui tests/stack/compose.local.yaml"
    Then the command succeeded
    And the command output contains "hugmesh-owncast-ui"
    And the evidence manifest holds a "transcript" artefact for this scenario
    And every evidence artefact recorded for this scenario exists on disk

  # ── grant: MANAGE = admin | superadmin ────────────────────────────────────
  #
  # The TTL field is the TIME-OUT control, and owncast-grants.component.html
  # renders it only inside @if (action() === 'timeout'). The form opens on
  # "Grant broadcast", so on first load the field does not exist at all —
  # asserting it visible there could only ever time out (generator#620). The
  # scenario therefore pins BOTH halves: absent under the default action, present
  # once "Time out" is chosen.
  @function:grant @env:docker
  Scenario Outline: <role> is offered the broadcast grant controls @role:<role> @function:grant @service:owncast @layer:ui @env:docker
    Given I am signed in as the persona for this scenario
    When I open the path "/owncast/grants"
    Then the element with test id "owncast-grants-title" is visible
    And the element with test id "owncast-grants-user" is visible
    And the element with test id "owncast-grants-reason" is visible
    And the element with test id "owncast-grants-submit" is visible
    And the element with test id "owncast-grants-ttl" is not visible
    When I choose the radio labelled "Time out"
    Then the field labelled "Timeout duration (hours)" is visible
    And the element with test id "owncast-grants-ttl" is visible

    Examples:
      | role           |
      | e2e-admin      |
      | e2e-superadmin |

  # ── grant-audit: MANAGE_ALL = superadmin ALONE ────────────────────────────
  #
  # The two halves of this boundary are asserted as a matched pair on purpose. A
  # one-sided assertion ("the superadmin sees the history panel") stays green
  # after a regression that shows it to everybody; the admin's NEGATIVE is the
  # half that actually pins the privilege.
  @function:grant-audit @role:e2e-superadmin @env:docker
  Scenario: a superadmin reads the active grants and the per-principal history @role:e2e-superadmin @function:grant-audit @service:owncast @layer:ui @env:docker
    Given I am signed in as the persona for this scenario
    When I open the path "/owncast/grants"
    Then the element with test id "owncast-grants-active-panel" is visible
    And the element with test id "owncast-grants-active-reload" is visible
    And the element with test id "owncast-grants-history-panel" is visible
    And the element with test id "owncast-grants-history-user" is visible

  @function:grant-audit @role:e2e-admin @env:docker
  Scenario: an admin may grant but may NOT read the grant audit surfaces @role:e2e-admin @function:grant-audit @service:owncast @layer:ui @env:docker
    Given I am signed in as the persona for this scenario
    When I open the path "/owncast/grants"
    Then the element with test id "owncast-grants-submit" is visible
    And the element with test id "owncast-grants-active-panel" is not visible
    And the element with test id "owncast-grants-history-panel" is not visible

  # ── moderate: MODERATE, minus the audience it was built for ───────────────
  @function:moderate @env:docker
  Scenario Outline: <role> reaches the stream moderation feed @role:<role> @function:moderate @service:owncast @layer:ui @env:docker
    Given I am signed in as the persona for this scenario
    When I open the path "/owncast/moderation"
    Then the element with test id "owncast-moderation-title" is visible
    And the element with test id "owncast-moderation-feed" is visible
    And the element with test id "owncast-moderation-reload" is visible

    Examples:
      | role           |
      | e2e-admin      |
      | e2e-superadmin |

  # The cascade the in-remote guard alone would not predict. owncastModGuard
  # admits MOD, so a bare moderator SHOULD see this view — and cannot, because the
  # host shell refuses the whole /owncast mount to anyone who is not admin,
  # superadmin or a ROLE_OWNCAST holder. Asserted at the FUNCTION level rather
  # than only as "e2e-mod is refused /owncast", because the interesting fact is
  # not the redirect: it is that owncast moderation has no moderator.
  @function:moderate @role:e2e-mod @env:docker
  Scenario: a bare moderator cannot reach the moderation feed the mod guard admits @role:e2e-mod @function:moderate @service:owncast @layer:ui @env:docker
    Given I am signed in as the persona for this scenario
    When I open the path "/owncast/moderation"
    Then the element with test id "owncast-moderation-feed" is not visible
    And the URL matches "/home[?]denied="

  # ── publish / visibility ──────────────────────────────────────────────────
  #
  # The visibility controls only render once a stream exists, so both scenarios save
  # one first. Saving again is an update, so a second run finds the same page.
  @function:publish @role:e2e-owncast @env:docker
  Scenario: a streamer creates a stream and saves its title and description @role:e2e-owncast @function:publish @service:owncast @layer:ui @env:docker
    Given I am signed in as the persona for this scenario
    When I open the path "/owncast/stream"
    And I fill the element with test id "owncast-stream-title-input" with "e2e stream"
    And I fill the element with test id "owncast-stream-desc-input" with "saved by the e2e suite"
    And I click the element with test id "owncast-stream-save"
    Then the element with test id "owncast-stream-save-notice" is visible
    And the element with test id "owncast-stream-save-error" is not visible

  # The canonical disabled+helptext gate: the public radio is disabled only alongside
  # a VISIBLE explanation of why.
  @function:visibility @role:e2e-owncast @env:docker
  Scenario: a streamer without a broadcast grant is refused the public radio, with the reason shown @role:e2e-owncast @function:visibility @service:owncast @layer:ui @env:docker
    Given I am signed in as the persona for this scenario
    When I open the path "/owncast/stream"
    And I fill the element with test id "owncast-stream-title-input" with "e2e stream"
    And I click the element with test id "owncast-stream-save"
    Then the element with test id "owncast-stream-vis-internal" is visible
    And the element with test id "owncast-stream-vis-public" is disabled
    And the element with test id "owncast-stream-public-disabled-help" is visible
    And the element with test id "owncast-stream-try-public" is visible

  # ── watch: written, and honestly pending ──────────────────────────────────
  @function:watch
  Scenario: a viewer watches a live stream in-platform @function:watch @service:owncast @layer:ui
    Given this scenario is PENDING because "it needs a live HLS origin, which nothing in this suite starts. The only in-platform player in the owncast console is the OWNER preview inside /owncast/stream; there is no viewer-facing watch surface at all, and this scenario is written so that absence is COUNTED rather than folded into publish"
    And I am signed in as the persona for this scenario
    When I open the path "/owncast/stream"
    Then the element with test id "owncast-stream-player" is visible
