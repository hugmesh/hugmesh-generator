"""Export a domain's repositories to a GitHub organisation — the Qt-free engine behind
the Go-Live wizard's optional "Export to GitHub org" step.

The operator's ask: "export the needed repositories in a domain to a given github org
that can be configured as part of the domain in studio; the github org will have a
github site repo called <yourdomain>.github.io and it will clone all the repos and build
actions from the hugmesh project ... copy over the existing code in the repos and
rename as needed."

THE API, kept small on purpose::

    cfg    = ExportConfig(domain="mesh.example", org="exampleorg", ...)
    plan   = plan(cfg, runner)                 # read-only: snapshots + the plan table
    result = apply(plan, runner)               # creates/pushes; needs an explicit call

Every ``git`` and ``gh`` call goes through ONE injected :class:`Runner`
(:class:`SubprocessRunner` for real; tests substitute a recording one with a fake
``gh`` on PATH and local bare repositories as "GitHub"), so the engine can be proven
end to end without the network.

WHAT "THE NEEDED REPOSITORIES IN A DOMAIN" MEANS HERE — and where it comes from:
:func:`core.code_folders.code_folder_map` (PR 743) is the ONE map from a domain row to
the checkouts its mesh builds: every first-party compose build context under
``${STACK_SRC}/hugmesh-<name>`` with no ``profiles:`` key is a PLATFORM app (every
domain runs it), and a domain's selected optional services add what their mechanism
names (a profile's build context, a federation module's services). Stock images carry
no folder and are never exported. On top of that map this module adds the repositories
the exported tree needs to BUILD at all: the Java library chain
(:data:`BUILD_LIBRARY_REPOS`: build-config -> parent -> commons -> auth-core, the chain
hugmesh-auth-core/.github/workflows/release-chain.yml publishes) and the generator
itself (the repository a mesh is generated from; ``include_generator``). The config
can add (``extra_repos``) or drop (``skip_repos``) names; nothing here keeps a second
list of "needed repositories".

THE SNAPSHOT. Each repository is exported as a FRESH single commit of its default
branch (``git archive``, no history), authored as the person running the export
(their own git identity — ``user.name`` / ``user.email`` — unless the config names
``author_name`` / ``author_email``; no person is built in). The tree
EXCLUDES ``CLAUDE.md``, any ``.claude/`` directory, ``.stack-src``, ``node_modules``,
build output, worktree files and secret-shaped files (:data:`EXCLUDED_DIRS`,
:data:`EXCLUDED_NAMES`, :data:`SECRET_GLOBS`), and the export REFUSES a repository —
naming the file — when a banned marker (:data:`BANNED_MARKERS`: a co-author trailer,
a tool footer, an assistant session link, an API key, a PEM or PGP private-key
header followed by a key body, with or without RFC 1421 header lines) is found
in what would be published.

THE RENAME MAP lives in one place (:func:`rename_rules`): repository names follow
``hugmesh-<name> -> <brand>-<name>`` (``brand`` derives from the org slug:
``exampleorg -> example``, overridable), and file CONTENTS get exact-token rewrites of
the org path segment (``ghcr.io/hugmesh/`` -> ``ghcr.io/<org>/``, ``github.com/hugmesh/``,
``hugmesh/hugmesh-<name>`` owner/repo refs) and of every exported repository's name.
Deliberately NOT renamed (:data:`NOT_RENAMED`): Java packages and Maven groupIds
(``net.hugmesh``), Angular package scopes (``@hugmesh/``), Kubernetes label keys
(``hugmesh.net/...``), compose service / systemd unit / script names that are not a
repository name, file and directory names, and the cluster domain — the memory of the
``systems.hugmesh -> net.hugmesh`` move says those are a separate, heavy migration.
Rewrites are exact-token and idempotent (a second run changes nothing), and a
``--rename-map FILE`` merges extra rules over the defaults.

THE SITE REPOSITORY ``<domain>.github.io`` is generated from the templates under
``org_export_site/``: a small static page listing the exported repositories from a
generated ``repos.json``, a workflow that clones every exported repository (one
matrix job each, a token input for private ones) and runs what each repository's own
CI runs — ``./mvnw -B -s .github/maven-ci-settings.xml verify`` for a Java repository
(that file reads the package-registry login from ``UPSTREAM_PACKAGES_ACTOR`` and
``UPSTREAM_PACKAGES_TOKEN``; the repository-root ``settings.xml`` is the GitLab
registry file and cannot work from GitHub), ``npm ci``, ``npm run build`` and
``npm test`` (Karma, ChromeHeadlessCI) for an Angular one — on ``vars.RUNS_ON`` the
way the org's workflows do, and a Pages workflow that publishes the site. NOTE: the
org holds no composite GitHub Actions (``hugmesh-actions`` is a Java service, and no
``action.yml`` or ``workflow_call`` exists on any default branch), so the build
steps are spelled inline, following the repositories' own ``release.yml`` files.

NEVER: a force push, a delete, a mirror, or a push into an existing non-empty
repository — whatever branch its content lives on (apply lists EVERY head and reads
``gh``'s ``isEmpty`` too; a repository with a ``master`` and no ``main`` is non-empty)
— unless its ``main`` already holds exactly the snapshot tree (reported
``unchanged``) or the config chose ``update: branch`` (pushed to ``export/<stamp>``,
nothing opened). Credentials are POINTERS: the person's own ``gh auth login`` and git
credential helper at run time; no token is ever read, stored or passed.
"""
from __future__ import annotations

import datetime as _dt
import fnmatch
import hashlib
import html
import io
import json
import ntpath
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zlib
from dataclasses import asdict, dataclass, field
from typing import Callable

from . import json_files
from .config import OPTIONAL_SERVICES_CHOICES, Domain, github_org_problem

__all__ = [
    "ExportConfig", "RepoPlan", "Plan", "RepoResult", "Result", "Runner",
    "SubprocessRunner", "RunResult", "ExportCandidate",
    "BUILD_LIBRARY_REPOS", "GENERATOR_REPO", "SITE_REPO_SUFFIX",
    "VISIBILITY_CHOICES", "UPDATE_REFUSE", "UPDATE_BRANCH", "NOT_RENAMED",
    "EXCLUDED_DIRS", "EXCLUDED_NAMES", "SECRET_GLOBS", "SECRET_PATHS", "BANNED_MARKERS",
    "brand_from_org", "repo_target_name", "rename_rules", "rewrite_text",
    "domain_repo_names", "load_config", "load_rename_map", "candidates_from_file",
    "saved_mesh_candidates", "plan", "apply", "plan_lines", "result_lines",
    "cli_command", "run_cli", "add_cli_arguments",
]

#: The Java build chain every exported service resolves at build time, in publish
#: order — exported with the apps so the tree can build (and be published) at all.
BUILD_LIBRARY_REPOS = ("hugmesh-build-config", "hugmesh-parent", "hugmesh-commons",
                       "hugmesh-auth-core")
#: The repository a mesh is generated from (this one): exported unless the config
#: says ``include_generator: false``.
GENERATOR_REPO = "hugmesh-generator"
SITE_REPO_SUFFIX = ".github.io"

VISIBILITY_CHOICES = ("private", "public", "internal")
UPDATE_REFUSE = "refuse"      # an existing non-empty repository is never touched
UPDATE_BRANCH = "branch"      # ... unless pushed to export/<stamp>, opening nothing
UPDATE_CHOICES = (UPDATE_REFUSE, UPDATE_BRANCH)

#: Directory names dropped anywhere in a snapshot.
EXCLUDED_DIRS = frozenset({".claude", ".stack-src", "node_modules", "target", "dist",
                           ".angular", "__pycache__", ".pytest_cache", ".git",
                           ".worktrees"})
#: File names dropped anywhere in a snapshot.
EXCLUDED_NAMES = frozenset({"CLAUDE.md", ".e2e-credentials"})
#: Secret-shaped file names (fnmatch on the base name) dropped from a snapshot.
SECRET_GLOBS = ("*.pem", "*.key", "*.p12", "*.pfx", "*.jks", "*.keystore", ".env",
                ".env.*", "id_rsa*", "id_ed25519*", "id_ecdsa*", ".netrc",
                "*_ed25519", "*_ecdsa",
                "*.secret", "*credentials*.json", "*.kubeconfig",
                # package-index and registry logins, web-server password files, a
                # signing key (.p8) and infrastructure state/variables
                ".pypirc", ".git-credentials", ".htpasswd", ".yarnrc.yml", "*.p8",
                "*.tfstate", "*.tfstate.backup", "*.tfvars")
#: Secret files that are only secret at a PATH (a ``config.json`` is not one anywhere
#: else): matched against the end of the repository-relative path.
SECRET_PATHS = (".docker/config.json",)
#: ``*.asc`` is an armored PGP file: a private key must not be published, a PUBLIC key
#: (the generator ships the distribution's release key, which its build scripts read)
#: must be, or the exported tree cannot build. Decided by the first line.
_PUBLIC_ASC_HEADER = "-----BEGIN PGP PUBLIC KEY BLOCK-----"
#: ``.env.*`` files that only SHOW the variable names (never values) and are kept.
ENV_TEMPLATE_NAMES = frozenset({".env.example", ".env.sample", ".env.template"})
#: An ``.npmrc`` is dropped only when it holds a login. A token-free one
#: (``legacy-peer-deps=true``) is build configuration that a Dockerfile may COPY.
#: A login written INTO a URL (``registry=https://user:token@host/``,
#: ``proxy=http://user:pass@proxy:3128``) counts too: any user part before an ``@``
#: that comes before the first ``/`` of the address.
_NPMRC_LOGIN_RE = re.compile(r"_authToken|_auth\s*=|_password|:_auth\b|://[^/\s@]+@",
                             re.IGNORECASE)

# The banned markers are spelled from PARTS so this module's own source (which is
# part of the generator's exported tree) never carries one.
_CO_AUTHOR = "Co-Authored" + "-By"
_TOOL_FOOTER = "Generated with"            # the footer's case; prose is lower-case
_SESSION_URL = "claude" + ".ai/"
#: A line break as a key is written in text: a real one, or the two characters
#: backslash-n (one backslash, or two when the text was escaped twice). Any number of
#: carriage returns may come before a real one: CRLF text written again through a
#: text-mode file on Windows (Python's ``write_text``, an editor's save) ends its lines
#: ``\r\r\n``, and such a key was published.
_KEY_NEWLINE = r"(?:\r*\n|\\{1,2}(?:r\\{1,2})?n)"
#: What may sit between the lines of a key: white space, an escaped line break, and the
#: punctuation of a quoted, concatenated or commented line.
_KEY_FILLER = r"(?:\s|\\{1,2}[rn]|[\"'`+#*,/])*"
#: ``(label, compiled regex)`` — a hit anywhere in a text file refuses the repository.
BANNED_MARKERS = (
    ("co-author trailer", re.compile(re.escape(_CO_AUTHOR), re.IGNORECASE)),
    ("tool footer", re.compile(re.escape(_TOOL_FOOTER) + r" \[")),
    ("robot footer", re.compile("\U0001F916")),
    ("assistant session link", re.compile(re.escape(_SESSION_URL), re.IGNORECASE)),
    # 36 or MORE characters: the length of a token is GitHub's to change, and a longer
    # one must not slip past a rule that wanted exactly 36. The four token rules carry
    # NO word boundary on either side: `\b` failed next to an accented letter, an
    # underscore, a digit or a letter (`SECRET_AKIA...`, `AKIA...id`, `TOKEN_xoxb-...`),
    # so a token glued to one was published. A prefix plus the length floor is the rule.
    ("GitHub token", re.compile(
        r"(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{36,}")),
    ("GitHub fine-grained token", re.compile(
        r"github_pat_[A-Za-z0-9_]{22,}")),
    ("AWS access key", re.compile(r"AKIA[0-9A-Z]{16}")),
    ("Slack token", re.compile(r"xox[baprs]-[A-Za-z0-9-]{10,}")),
    # a password written into a URL, but only a LITERAL one of 16+ characters: the
    # repositories are full of `user:$(PASSWORD)@host`, `user:${VAR}@host` and
    # `gateway:gateway@host` (placeholders and test logins), and a rule that refused
    # those would refuse the platform's own manifests. A password that is one whole
    # `__UPPER_CASE__` token is a render-time placeholder too (a Casdoor app.conf holds
    # `postgres://__CASDOOR_DB_USER__:__CASDOOR_DB_PASSWORD__@host`, filled in by an
    # initContainer): only the ENTIRE password spelled that way, upper case, right up
    # to the `@`, so a token glued to a literal, or a lower-case `__...__`, still trips.
    ("URL with a literal password", re.compile(
        r"://[^/\s:@]+:(?![$<{(%\s])(?!__[A-Z][A-Z0-9_]*__@)[^\s/@$:]{16,}@")),
    # a header FOLLOWED BY a base64 body: the bytes of a compiled program (an engine's
    # .wasm holds the bare PEM header strings, each followed by a NUL, in its string
    # table) are not a key, and refusing them refused a real repository. NOT anchored to
    # the start of a line and the line break may be the two characters backslash-n: a key
    # in a YAML block (indented), in a quoted value, or in a service-account JSON file or
    # a one-line env value (every newline escaped) is still a key. Between the header and
    # the body there may be RFC 1421 header lines (a passphrase-protected OpenSSL key
    # has ``Proc-Type: 4,ENCRYPTED`` and ``DEK-Info: ...``, a PGP block ``Version:``)
    # and what source code puts around a line: quotes and ``+`` (string concatenation),
    # ``#`` ``//`` ``*`` (a comment prefix), backticks, ``,`` and a blank line. The
    # body must then run to 32 base64 characters: a real key's first line is 64 to 76,
    # while the tests of the platform's own services write `...KEY-----\nQUJD\n` as a
    # stand-in, and refusing those refused a real repository. The PGP armor reads
    # ``PGP PRIVATE KEY BLOCK``, not ``PGP PRIVATE KEY``.
    ("private key header", re.compile(
        r"-----BEGIN (?:(?:RSA |EC |DSA |OPENSSH |ENCRYPTED )?PRIVATE KEY|"
        r"PGP PRIVATE KEY BLOCK)-----[ \t]*" + _KEY_NEWLINE + _KEY_FILLER +
        r"(?:[A-Za-z][A-Za-z-]*:[^\r\n\\]*" + _KEY_NEWLINE + _KEY_FILLER + r")*"
        r"(?=[A-Za-z0-9+/]{32})")),
)

#: What the default rename map deliberately leaves alone (shown in every plan).
NOT_RENAMED = (
    "Java packages and Maven groupIds (net.hugmesh.*): a separate, heavy migration",
    "Angular package scopes (@hugmesh/*)",
    "Kubernetes label keys and API groups (hugmesh.net/*): frozen wire contracts",
    "compose service, systemd unit and script names that are not a repository name",
    "file and directory names (only contents are rewritten)",
    "the cluster domain and every hostname (templated at build time, not a rename)",
)

_TOKEN_BEFORE = r"(?<![A-Za-z0-9_@-])"
_TOKEN_AFTER = r"(?![A-Za-z0-9_-])"
_BRAND_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,37}[a-z0-9])?$")
_DOMAIN_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$")
_REPO_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$")


# ── the runner seam ────────────────────────────────────────────────────────────────
@dataclass
class RunResult:
    returncode: int
    stdout: bytes = b""
    stderr: bytes = b""

    @property
    def text(self) -> str:
        return self.stdout.decode("utf-8", "replace")

    @property
    def err(self) -> str:
        return self.stderr.decode("utf-8", "replace")


class Runner:
    """The ONE way the engine runs ``git`` and ``gh``. ``run`` returns a
    :class:`RunResult` and never raises on a non-zero exit."""

    def run(self, argv: list[str], *, cwd: str | None = None,
            env: dict[str, str] | None = None, timeout: int = 600,
            input: bytes | None = None) -> RunResult:
        """``input`` (bytes) is the child's whole stdin — the one channel a secret
        value may ride (``gh secret set`` reads its value there); None = not given."""
        raise NotImplementedError


class SubprocessRunner(Runner):
    """The real thing. ``GH_TOKEN``/``GITHUB_TOKEN`` are REMOVED from the child
    environment on purpose: the ambient fine-grained token on this host cannot
    push, and the person's own ``gh auth login`` (the keyring) is the credential
    both ``gh`` and git's ``gh auth git-credential`` helper fall back to."""

    def run(self, argv, *, cwd=None, env=None, timeout=600, input=None) -> RunResult:
        full = dict(os.environ)
        full.pop("GH_TOKEN", None)
        full.pop("GITHUB_TOKEN", None)
        full.update(env or {})
        # never a prompt for a password: a git call that wants a login fails, it does
        # not wait on a terminal. Set LAST so neither the ambient environment nor a
        # caller's env can turn it back on.
        full["GIT_TERMINAL_PROMPT"] = "0"
        try:
            # stdin: exactly the given bytes when there are any (a secret's value);
            # otherwise unchanged from before ``input`` existed
            stdin_kw = {"input": input} if input is not None else {}
            r = subprocess.run(argv, cwd=cwd, env=full, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, timeout=timeout, check=False,
                               **stdin_kw)
        except (OSError, subprocess.SubprocessError) as exc:
            return RunResult(127, b"", str(exc).encode())
        return RunResult(r.returncode, r.stdout or b"", r.stderr or b"")


# ── configuration ──────────────────────────────────────────────────────────────────
def brand_from_org(org: str) -> str:
    """The brand prefix an org slug implies: lower-cased, with a trailing ``org`` /
    ``-org`` dropped when something is left (``exampleorg -> example``,
    ``my-org -> my``, ``acme -> acme``). Overridable by ``ExportConfig.brand``."""
    s = (org or "").strip().lower()
    for suffix in ("-org", "org"):
        if s.endswith(suffix) and len(s) > len(suffix):
            s = s[: -len(suffix)]
            break
    return s.strip("-")


@dataclass
class ExportConfig:
    """Everything an export needs, from configuration and arguments only — no
    literal for any particular organisation lives in this module."""
    domain: str = ""
    org: str = ""
    brand: str = ""                       # "" = brand_from_org(org)
    visibility: str = "private"
    update: str = UPDATE_REFUSE
    generator_dir: str = ""
    source_mode: str = "existing"         # code_folders.source_root's spelling
    source_dir: str = ""
    optional_services: list[str] = field(default_factory=list)
    extra_repos: list[str] = field(default_factory=list)
    skip_repos: list[str] = field(default_factory=list)
    include_generator: bool = True
    include_build_libraries: bool = True
    rename_map: dict = field(default_factory=dict)
    out_dir: str = ""
    # "" = the runner's own git identity (user.name / user.email): the snapshots
    # are authored by whoever runs the export, and no person is built in here
    author_name: str = ""
    author_email: str = ""
    remote_base: str = "https://github.com/"
    ref: str = ""                         # "" = the checkout's origin/HEAD, origin/main, HEAD
    site_title: str = ""

    @property
    def effective_brand(self) -> str:
        return (self.brand or "").strip().lower() or brand_from_org(self.org)

    @property
    def site_repo(self) -> str:
        return f"{self.domain.strip().lower()}{SITE_REPO_SUFFIX}"

    def problems(self) -> list[str]:
        """Why this config cannot be planned; [] when it can."""
        # the TYPE of every field first: a value of the wrong type (a number for the
        # brand, "no" for a switch, a string for a list) would otherwise crash the
        # checks below or, worse, be read the wrong way (a "no" is truthy)
        shape = config_shape_problems({k: getattr(self, k) for k in _CONFIG_FIELDS})
        if shape:
            return shape
        out: list[str] = []
        d = (self.domain or "").strip().lower()
        if not d or not _DOMAIN_RE.match(d):
            out.append(f"domain must be a lowercase dotted hostname, got {self.domain!r}")
        p = github_org_problem(self.org)
        if not (self.org or "").strip():
            out.append("org is required (the GitHub organisation slug)")
        elif p:
            out.append(p)
        if not _BRAND_RE.match(self.effective_brand):
            out.append(f"brand {self.effective_brand!r} is not a lowercase slug")
        if self.visibility not in VISIBILITY_CHOICES:
            out.append(f"visibility must be one of {', '.join(VISIBILITY_CHOICES)}, "
                       f"got {self.visibility!r}")
        if self.update not in UPDATE_CHOICES:
            out.append(f"update must be one of {', '.join(UPDATE_CHOICES)}, "
                       f"got {self.update!r}")
        if not self.generator_dir or not os.path.isdir(self.generator_dir):
            out.append(f"generator_dir is not a directory: {self.generator_dir!r}")
        for name in list(self.extra_repos) + list(self.skip_repos):
            if not _REPO_RE.match(name or ""):
                out.append(f"not a repository name: {name!r}")
        # an inline rename map is checked here as load_rename_map checks a file, so
        # a bad regex is a problem line, never a traceback at plan time
        out.extend(rename_map_shape_problems(self.rename_map))
        rmap = self.rename_map if isinstance(self.rename_map, dict) else {}
        out.extend(token_rule_problems(rmap.get("tokens")))
        out.extend(repo_rename_problems(rmap.get("repos")))
        if not self.remote_base.endswith("/"):
            out.append("remote_base must end with '/'")
        if not out:
            out.extend(target_collision_problems(self))
        return out

    def to_dict(self) -> dict:
        return asdict(self)


_STR_FIELDS = ("domain", "org", "brand", "visibility", "update", "generator_dir",
               "source_mode", "source_dir", "out_dir", "author_name", "author_email",
               "remote_base", "ref", "site_title")
_LIST_FIELDS = ("optional_services", "extra_repos", "skip_repos")
_BOOL_FIELDS = ("include_generator", "include_build_libraries")
_CONFIG_FIELDS = tuple(ExportConfig.__dataclass_fields__)


def config_shape_problems(values: dict) -> list[str]:
    """Problem lines for the TYPE of each config value (a hand-written file or a
    caller can hand over any JSON): text where text belongs, a list of text where a
    list belongs, a real true/false for a switch, an object for the rename map.
    The one check both doors share — the config FILE reader and
    :meth:`ExportConfig.problems` — so a bad value is a message (CLI exit 2, an
    inline line in the GUI and TUI), never a traceback."""
    out: list[str] = []
    for key in _STR_FIELDS:
        if key in values and not isinstance(values[key], str):
            out.append(f"{key} must be text, got {type(values[key]).__name__}")
    for key in _LIST_FIELDS:
        v = values.get(key, [])
        if not (isinstance(v, list) and all(isinstance(x, str) for x in v)):
            out.append(f"{key} must be a list of text values, got {type(v).__name__}")
    for key in _BOOL_FIELDS:
        if key in values and not isinstance(values[key], bool):
            out.append(f"{key} must be true or false, got {values[key]!r}")
    if "rename_map" in values and not isinstance(values["rename_map"], dict):
        out.append("rename_map must be an object with repos / tokens / skip_rewrite "
                   f"/ exclude, got {type(values['rename_map']).__name__}")
    return out


def token_rule_problems(tokens) -> list[str]:
    """Problem lines for a rename map's ``tokens`` rules: each is an object whose
    ``pattern`` and ``replace`` are text, the pattern a valid regex and the
    replacement a valid template (``re`` parses it before any match, so a stray
    ``\\1`` is caught here and not halfway through a plan)."""
    out: list[str] = []
    for rule in tokens if isinstance(tokens, list) else []:
        if not isinstance(rule, dict) or "pattern" not in rule or "replace" not in rule:
            out.append("rename_map: every token rule needs pattern and replace")
        elif not isinstance(rule["pattern"], str) or not isinstance(rule["replace"], str):
            out.append("rename_map: a token rule's pattern and replace must be text")
        else:
            try:
                re.compile(rule["pattern"]).sub(rule["replace"], "")
            except re.error as exc:
                out.append(f"rename_map: bad regex {rule['pattern']!r}: {exc}")
    return out


def rename_map_shape_problems(rmap) -> list[str]:
    """Problem lines for the SHAPE of a rename map (the type of each part), shared by
    the config check and both file doors. Without it a hand-written ``"exclude":
    "*.md"`` would be read as the four one-character globs ``* . m d`` and the
    ``*`` would drop every file of every repository."""
    if rmap is None:
        return []
    if not isinstance(rmap, dict):
        return ["rename_map must be an object with repos / tokens / skip_rewrite "
                f"/ exclude, got {type(rmap).__name__}"]
    out: list[str] = []
    if rmap.get("tokens") and not isinstance(rmap["tokens"], list):
        out.append("rename_map: tokens must be a list of {pattern, replace} rules")
    for key in ("skip_rewrite", "exclude"):
        v = rmap.get(key)
        if v and not (isinstance(v, list) and all(isinstance(g, str) for g in v)):
            out.append(f"rename_map: {key} must be a list of glob strings")
    return out


def repo_rename_problems(repos) -> list[str]:
    """Problem lines for a ``repos`` rename table. A target becomes a folder under
    the work directory and a ``gh repo create`` argument, so BOTH sides must be
    plain repository names: a ``../x`` would otherwise reach ``shutil.rmtree``."""
    if repos in (None, {}):
        return []
    if not isinstance(repos, dict):
        return ["rename_map: repos must be an object of source -> target names"]
    return [f"rename_map: bad repository rename {src!r} -> {dst!r}"
            for src, dst in repos.items()
            if not (isinstance(src, str) and isinstance(dst, str)
                    and _REPO_RE.match(src) and _REPO_RE.match(dst))]


def target_collision_problems(cfg: ExportConfig) -> list[str]:
    """Problem lines for repositories that would be exported to ONE target name (and
    for one that would take the site repository's name). Each snapshot is a folder
    named after its target, so two sources sharing a target would silently replace
    each other: only the last would be exported, with exit 0. GitHub names are not
    case-sensitive, so the comparison is not either."""
    try:
        names, _notes = domain_repo_names(cfg)
    except (OSError, ValueError):
        return []              # a set that cannot be read is reported where it is read
    by_target: dict[str, list[str]] = {}
    for name in names:
        by_target.setdefault(repo_target_name(name, cfg).lower(), []).append(name)
    by_target.setdefault(cfg.site_repo.lower(), []).append(f"the site repository {cfg.site_repo}")
    return [f"{' and '.join(sources)} would be exported to the same target {target!r}; "
            "give one of them another name in the rename map's repos table "
            "(or drop it with skip_repos)"
            for target, sources in by_target.items() if len(sources) > 1]


_GENERIC_KEYS = set(ExportConfig.__dataclass_fields__)


def load_rename_map(path: str) -> dict:
    """A rename-map file: ``{"repos": {src: dst}, "tokens": [{"pattern", "replace",
    "note"}], "skip_rewrite": [glob, ...], "exclude": [glob, ...]}``. Any key may be
    absent. ``skip_rewrite`` leaves a file's CONTENTS alone; ``exclude`` drops the
    file from the snapshot altogether (what a banned-marker refusal points at: a
    test script holding an example token is excluded, never published). Both are
    fnmatch globs on the repository-relative path, with ``<repo>:<glob>`` scoping a
    rule to one source repository."""
    data = json_files.load(path)          # Notepad/PowerShell saves (BOM, UTF-16) too
    if not isinstance(data, dict):
        raise ValueError("rename map must be a JSON object")
    unknown = sorted(set(data) - {"repos", "tokens", "skip_rewrite", "exclude"})
    if unknown:
        raise ValueError(f"rename map: unknown keys {', '.join(unknown)}")
    shape = rename_map_shape_problems(data) + repo_rename_problems(data.get("repos"))
    if shape:
        raise ValueError("; ".join(shape))
    out = {"repos": dict(data.get("repos") or {}),
           "tokens": list(data.get("tokens") or []),
           "skip_rewrite": list(data.get("skip_rewrite") or []),
           "exclude": list(data.get("exclude") or [])}
    for src, dst in out["repos"].items():
        if not (_REPO_RE.match(str(src)) and _REPO_RE.match(str(dst))):
            raise ValueError(f"rename map: bad repository rename {src!r} -> {dst!r}")
    # a bad regex or template fails loudly HERE, as a ValueError the faces report
    # inline (re.error is not one, and an uncaught one aborts the GUI)
    bad = token_rule_problems(out["tokens"])
    if bad:
        raise ValueError("; ".join(p.replace("rename_map:", "rename map:", 1) for p in bad))
    return out


def merge_rename_maps(base: dict, extra: dict) -> dict:
    """``extra`` over ``base``: repo renames override by source name, token rules
    append (the operator's run AFTER the defaults), skip globs union."""
    return {"repos": {**dict(base.get("repos") or {}), **dict(extra.get("repos") or {})},
            "tokens": list(base.get("tokens") or []) + list(extra.get("tokens") or []),
            "skip_rewrite": list(dict.fromkeys(list(base.get("skip_rewrite") or [])
                                               + list(extra.get("skip_rewrite") or []))),
            "exclude": list(dict.fromkeys(list(base.get("exclude") or [])
                                          + list(extra.get("exclude") or [])))}


def _glob_matches(rel: str, repo: str, globs) -> bool:
    """``rel`` (repository-relative) matches a rename-map glob; ``<repo>:<glob>``
    scopes a glob to one source repository."""
    for g in globs or ():
        g = str(g)
        if ":" in g:
            scope, _, pattern = g.partition(":")
            if scope != repo:
                continue
            g = pattern
        if fnmatch.fnmatch(rel, g):
            return True
    return False


@dataclass
class ExportCandidate:
    """A domain that names an org, as found in a saved mesh or a config file. A
    candidate read from a GENERIC export config keeps that whole config
    (``config``), so its ``skip_repos``, ``include_generator``, ``rename_map`` and
    the rest reach the plan a face makes from it — they used to be dropped here,
    which left every GUI/TUI plan from such a file with the defaults."""
    domain: str
    org: str
    optional_services: list[str] = field(default_factory=list)
    source_mode: str = "clone"
    source_dir: str = ""
    generator_dir: str = ""
    where: str = ""                       # "saved mesh 'label'" / "config file x"
    path: str = ""
    config: "ExportConfig | None" = None

    def label(self) -> str:
        return f"{self.domain} -> {self.org}" + (f"  ({self.where})" if self.where else "")

    def to_config(self, **over) -> ExportConfig:
        """An :class:`ExportConfig` for this candidate: the file's own config when
        it came from one, else the defaults; ``over`` wins in both cases."""
        kw = dict(self.config.to_dict()) if self.config is not None else {}
        kw.update(dict(domain=self.domain, org=self.org,
                       optional_services=list(self.optional_services),
                       source_mode=self.source_mode or "clone", source_dir=self.source_dir,
                       generator_dir=self.generator_dir))
        kw.update(over)
        return ExportConfig(**kw)


def _candidates_from_rows(rows, own_name: str, own_org: str, *, own_services=(),
                          source_mode: str, source_dir: str, generator_dir: str,
                          where: str, path: str) -> list[ExportCandidate]:
    """The own domain first (when it names an org), then every row that does. The
    own domain's selected services are the UNION of its own row's selection (a
    saved-mesh record lists the own domain among ``domains[]``) and ``own_services``
    (an ImageConfig keeps them as ``cluster_domain_services``; a local-mesh record
    keeps what the mesh actually runs in its mesh-wide ``services``). A union, not
    a preference: the row is what the person recorded for the domain, the mesh-wide
    list is what the mesh builds, and the export must cover both — the one domain
    most worth exporting used to be planned without the repositories its services
    add, first because the row was dropped, then because only the row was read."""
    out: list[ExportCandidate] = []
    seen: set[str] = set()
    own = (own_name or "").strip()
    if own and (own_org or "").strip():
        services = _slugs(own_services)
        for row in _list(rows):
            if _text(_get(row, "name", "")).strip() == own:
                recorded = _slugs(_get(row, "optional_services", []))
                services = recorded + [s for s in services if s not in recorded]
        out.append(ExportCandidate(own, own_org.strip(), services, source_mode, source_dir,
                                   generator_dir, where, path))
        seen.add(own)
    for row in _list(rows):
        name = _text(_get(row, "name", "")).strip()
        org = _text(_get(row, "github_org", "")).strip()
        if not name or not org or name in seen:
            continue
        seen.add(name)
        out.append(ExportCandidate(name, org, _slugs(_get(row, "optional_services", [])),
                                   source_mode, source_dir, generator_dir, where, path))
    return out


def _get(row, key, default=None):
    if isinstance(row, dict):
        return row.get(key, default)
    return getattr(row, key, default)


def _text(value) -> str:
    """A string read RAW off a record: the string itself, else "" (a hand-edited
    record can hold a number or a list where text belongs)."""
    return value if isinstance(value, str) else ""


def _list(value) -> list:
    """A list read RAW off a record, else none."""
    return list(value) if isinstance(value, (list, tuple)) else []


def _slugs(value) -> list[str]:
    """A service list read RAW off a record: a list (or tuple) of strings, nothing
    else. A hand-edited record can hold ``"phpbb"`` where a list belongs, and
    ``list("phpbb")`` is five one-letter services; anything that is not a list is
    "no selection", the way the ImageConfig door treats ``cluster_domain_services``."""
    if not isinstance(value, (list, tuple)):
        return []
    return [s for s in value if isinstance(s, str)]


def _mesh_wide_optional_services(record_config: dict) -> list[str]:
    """What a local-mesh record's Services step actually runs, narrowed to the
    domain catalogue. ``services`` (``LocalMeshBootstrapConfig.services``) is the
    list the compose profiles are switched on from — the per-row selection is
    recorded, not enforced (core/local_mesh_domains) — so the own domain's export
    must read it; infra slugs in it (argocd, metrics-server, ...) own no
    repository and are dropped here."""
    return [s for s in _slugs(record_config.get("services"))
            if s in OPTIONAL_SERVICES_CHOICES]


def candidates_from_file(path: str, generator_dir: str = "") -> list[ExportCandidate]:
    """The domains-with-an-org a JSON file carries. Three shapes are read:

    * a GENERIC export config (``{"domain", "org", ...}``) — one candidate;
    * an ImageConfig (``{"domains": [...], "cluster_domain", ...}``) — every row with
      a ``github_org``, plus the own domain when ``cluster_domain_github_org`` is set;
    * a saved-mesh record (``{"config": {"domains": [...], ...}}``) — the same, read
      RAW off the record (so a key the bootstrap loader does not know still counts).
    """
    # Notepad/PowerShell saves (BOM, UTF-16) too: Load config already reads them
    data = json_files.load(path)
    if not isinstance(data, dict):
        raise ValueError(f"{path}: not a JSON object")
    where = f"config file {os.path.basename(path)}"
    if "org" in data and "domain" in data:
        cfg = load_config(path, generator_dir=generator_dir)
        return [ExportCandidate(cfg.domain, cfg.org, list(cfg.optional_services),
                                cfg.source_mode, cfg.source_dir, cfg.generator_dir,
                                where, path, config=cfg)]
    if isinstance(data.get("config"), dict):          # a saved-mesh record
        c = data["config"]
        own = _text(c.get("cluster_domain")).strip()
        own_org = ""
        for row in _list(c.get("domains")):
            if isinstance(row, dict) and _text(row.get("name")).strip() == own:
                own_org = _text(row.get("github_org"))
        return _candidates_from_rows(
            _list(c.get("domains")), own, own_org,
            own_services=_mesh_wide_optional_services(c),
            source_mode=_text(c.get("source_mode")) or "clone",
            source_dir=_text(c.get("source_dir")),
            generator_dir=_text(data.get("generator_dir")) or generator_dir or "",
            where=f"saved mesh {data.get('label') or data.get('id') or ''}".strip(),
            path=path)
    if "domains" in data:                             # an ImageConfig
        return _candidates_from_rows(
            _list(data.get("domains")), _text(data.get("cluster_domain")),
            _text(data.get("cluster_domain_github_org")),
            own_services=_slugs(data.get("cluster_domain_services")),
            source_mode="clone", source_dir="", generator_dir=generator_dir,
            where=where, path=path)
    raise ValueError(f"{path}: neither an export config, an image config nor a "
                     "saved-mesh record")


def saved_mesh_candidates(generator_dir: str = "") -> list[ExportCandidate]:
    """Every domain with an org across the saved meshes on THIS machine
    (``core.saved_meshes.scan``), read raw off each record's config dict."""
    from . import saved_meshes                 # lazy: it reads the Studio state dir
    out: list[ExportCandidate] = []
    try:
        recs, _problems = saved_meshes.scan()
    except Exception:                          # noqa: BLE001 — a broken state dir is "none"
        return out
    for rec in recs:
        c = rec.config if isinstance(rec.config, dict) else {}
        own = _text(c.get("cluster_domain")).strip()
        own_org = ""
        for row in _list(c.get("domains")):
            if isinstance(row, dict) and _text(row.get("name")).strip() == own:
                own_org = _text(row.get("github_org"))
        out.extend(_candidates_from_rows(
            _list(c.get("domains")), own, own_org,
            own_services=_mesh_wide_optional_services(c),
            source_mode=_text(c.get("source_mode")) or "clone",
            source_dir=_text(c.get("source_dir")),
            generator_dir=rec.generator_dir or generator_dir,
            where=f"saved mesh {rec.label or rec.id}".strip(), path=rec.path()))
    return out


def load_config(path: str, generator_dir: str = "", domain: str = "",
                org: str = "") -> ExportConfig:
    """An :class:`ExportConfig` from a JSON file (any of the three shapes
    :func:`candidates_from_file` reads). ``domain``/``org`` pick a row from an image
    config or a record with several, and override a generic config's values."""
    data = json_files.load(path)          # Notepad/PowerShell saves (BOM, UTF-16) too
    if not isinstance(data, dict):
        raise ValueError(f"{path}: not a JSON object")
    if "org" in data and "domain" in data:
        unknown = sorted(set(data) - _GENERIC_KEYS)
        if unknown:
            raise ValueError(f"{path}: unknown keys {', '.join(unknown)}")
        kw = {k: v for k, v in data.items() if k in _GENERIC_KEYS}
        # the type of every value, before any of them is read: a "no" for a switch
        # would be truthy, a string for a list would be read one letter at a time
        bad = config_shape_problems(kw)
        if not bad and "rename_map" in kw:
            bad = (rename_map_shape_problems(kw["rename_map"])
                   or repo_rename_problems(kw["rename_map"].get("repos"))
                   or token_rule_problems(kw["rename_map"].get("tokens")))
        if bad:
            raise ValueError(f"{path}: {'; '.join(bad)}")
        if "rename_map" in kw:
            kw["rename_map"] = merge_rename_maps({}, kw["rename_map"])
        cfg = ExportConfig(**kw)
        if domain:
            cfg.domain = domain
        if org:
            cfg.org = org
        if not cfg.generator_dir:
            cfg.generator_dir = generator_dir
        return cfg
    cands = candidates_from_file(path, generator_dir)
    if domain:
        cands = [c for c in cands if c.domain == domain.strip().lower()]
    if not cands:
        raise ValueError(f"{path}: no domain with a GitHub org"
                         + (f" named {domain!r}" if domain else ""))
    if len(cands) > 1:
        raise ValueError(f"{path}: several domains carry an org "
                         f"({', '.join(c.domain for c in cands)}) — pass --domain")
    cfg = cands[0].to_config()
    if org:
        cfg.org = org
    if not cfg.generator_dir:
        cfg.generator_dir = generator_dir
    return cfg


# ── the rename map ─────────────────────────────────────────────────────────────────
def repo_target_name(name: str, cfg: ExportConfig) -> str:
    """``hugmesh-<x> -> <brand>-<x>``, unless the map names the target itself."""
    explicit = dict(cfg.rename_map.get("repos") or {}).get(name)
    if explicit:
        return str(explicit)
    if name.startswith("hugmesh-"):
        return f"{cfg.effective_brand}-{name[len('hugmesh-'):]}"
    return name


def rename_rules(cfg: ExportConfig, repo_names) -> list[tuple[re.Pattern, str, str]]:
    """``[(regex, replacement, note), ...]`` applied IN ORDER to every text file:
    the org path segment first (so a later token rule never sees a half-rewritten
    path), then every exported repository name longest-first (so ``hugmesh-user-ui``
    is not touched by ``hugmesh-user``), then the operator's extra rules."""
    org = cfg.org.strip()
    rules: list[tuple[re.Pattern, str, str]] = [
        # An image repository path must be lower case (Docker and GHCR refuse anything
        # else), while a GitHub org name is case-insensitive: image paths get the org
        # lower-cased, links and clone URLs keep the org as written.
        (re.compile(r"ghcr\.io/hugmesh/"), f"ghcr.io/{org.lower()}/", "image path"),
        (re.compile(r"(?<![A-Za-z0-9_-])(?![A-Za-z0-9.-]*github\.com/)([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+(?::[0-9]+)?)/hugmesh/(?=hugmesh-)"),
         "\\g<1>/" + org.lower() + "/", "registry image path"),
        (re.compile(r"github\.com/hugmesh/"), f"github.com/{org}/", "clone URL / link"),
        # The bare clone BASE (GIT_BASE ?= https://github.com/hugmesh, no trailing slash): the
        # stack clone appends the repository name itself, so an unrewritten base makes every
        # clone look for hugmesh/<exported name> (kind lane, 2026-12-09).
        (re.compile(r"(github\.com/)hugmesh(?![A-Za-z0-9_./-])"), "\\g<1>" + org, "clone base URL"),
        (re.compile(r"github\.com:hugmesh/"), f"github.com:{org}/", "ssh clone URL"),
        (re.compile(r"maven\.pkg\.github\.com/hugmesh/"), f"maven.pkg.github.com/{org}/",
         "package registry"),
        (re.compile(r"(?<![A-Za-z0-9_@.-])hugmesh/(?=hugmesh-[A-Za-z0-9])"), f"{org}/",
         "owner/repo reference"),
        # The owner directory a checkout is mounted under (/hugmesh/hugmesh-generator ->
        # /<org>/<repo> by the rule above) is the git daemon's base path: it has to follow,
        # or the daemon serves a directory that does not exist (kind lane, 2026-12-09).
        (re.compile(r"(--base-path=/)hugmesh(?![A-Za-z0-9_-])"), "\\g<1>" + org, "git daemon base path"),
    ]
    for rx, _rep, note in rules:
        _RULE_NEEDLE[rx] = {"git daemon base path": "--base-path=/hugmesh", "clone base URL": "github.com/hugmesh"}.get(note, "hugmesh/")
    # longest first; equal lengths by name, so two plans of one tree list the rules
    # alike (set order follows the hash seed, which changes with every process)
    for name in sorted(set(repo_names), key=lambda n: (-len(n), n)):
        target = repo_target_name(name, cfg)
        if target != name:
            # `charts/<name>` is a Helm chart DIRECTORY that happens to share the repository's
            # name (specs/cluster/charts/hugmesh-gateway). Directories are not renamed, so a
            # path into one must keep its name or every Application that points at it dies
            # with "app path does not exist" (kind lane, 2026-12-09).
            rx = re.compile(r"(?<!charts/)" + _TOKEN_BEFORE + re.escape(name) + _TOKEN_AFTER)
            _RULE_NEEDLE[rx] = name
            rules.append((rx, target, f"repository name {name} -> {target}"))
    for rule in cfg.rename_map.get("tokens") or []:
        rules.append((re.compile(rule["pattern"]), str(rule["replace"]),
                      str(rule.get("note") or "extra rule")))
    return rules


#: A built-in rule's pattern -> text every match of it contains, so a file that lacks
#: the text skips the rule without running it (the org rules all match "hugmesh/", a
#: repository-name rule matches the name itself). An operator's own token rule has no
#: entry and always runs. Most files name no repository at all, and running ~25
#: patterns over each of them was half of a plan's time on Windows (2026-11-13).
_RULE_NEEDLE: dict = {}


def rewrite_text(text: str, rules) -> tuple[str, int]:
    """Apply the rules; ``(new text, number of replacements)``."""
    total = 0
    for rx, rep, _note in rules:
        needle = _RULE_NEEDLE.get(rx)
        if needle is not None and needle not in text:
            continue
        text, n = rx.subn(rep, text)
        total += n
    return text, total


# ── the repository set ─────────────────────────────────────────────────────────────
def domain_repo_names(cfg: ExportConfig) -> tuple[list[str], list[str]]:
    """``(repository names, notes)`` for the config's domain: the code-folder map's
    ``KIND_REPO`` rows (platform apps + the domain's selected services), the Java
    build chain, the generator, plus/minus the config's lists. Stock images and
    in-repo paths (the Tor folder) are notes, never repositories."""
    from . import code_folders as cf           # lazy: it parses compose files
    row = Domain(name=cfg.domain.strip().lower(),
                 optional_services=list(cfg.optional_services))
    cmap = cf.code_folder_map(cfg.generator_dir, cfg.source_mode, cfg.source_dir, [row])
    names: list[str] = []
    notes: list[str] = []
    for dom in cmap.domains:
        for app in dom.apps:
            if app.kind == cf.KIND_REPO:
                if app.name not in names:
                    names.append(app.name)
            else:
                notes.append(f"{app.name}: a folder inside the generator, not a "
                             "repository — exported with the generator")
        notes.extend(dom.notes)
    if cfg.include_build_libraries:
        for name in BUILD_LIBRARY_REPOS:
            if name not in names:
                names.append(name)
    if cfg.include_generator and GENERATOR_REPO not in names:
        names.append(GENERATOR_REPO)
    for name in cfg.extra_repos:
        if name and name not in names:
            names.append(name)
    skip = {s for s in cfg.skip_repos if s}
    names = [n for n in names if n not in skip]
    return names, notes


def _source_path(name: str, cfg: ExportConfig) -> str:
    """Where ``name``'s checkout is read from: the generator checkout for the
    generator itself, else ``<source root>/<name>``."""
    from . import code_folders as cf
    if name == GENERATOR_REPO:
        return os.path.abspath(cfg.generator_dir)
    root = cf.source_root(cfg.generator_dir, cfg.source_mode, cfg.source_dir)
    return os.path.join(root, name) if root else ""


# ── the plan ───────────────────────────────────────────────────────────────────────
@dataclass
class RepoPlan:
    source: str                       # hugmesh-<name> (or the site's "" )
    target: str                       # <brand>-<name> / <domain>.github.io
    org: str
    visibility: str
    action: str                       # see ACTIONS
    kind: str = "other"               # java | java+settings | angular | site | other
    maven_settings: str = ""          # the -s file a Java build passes ("" = none)
    has_mvnw: bool = False            # the snapshot ships ./mvnw (hugmesh-build-config does not)
    source_path: str = ""
    ref: str = ""
    source_commit: str = ""
    workdir: str = ""
    files: int = 0
    excluded: list[str] = field(default_factory=list)
    rewrites: dict = field(default_factory=dict)      # path -> replacements
    banned: list[str] = field(default_factory=list)   # "path: marker"
    notes: list[str] = field(default_factory=list)
    #: native Windows only: kept files whose tar mode is executable (restored in the
    #: index at commit; the Windows folder cannot hold the bit) ...
    executables: list[str] = field(default_factory=list)
    #: ... and entries a Windows folder cannot hold at all ("path: why")
    windows_lost: list[str] = field(default_factory=list)

    @property
    def target_full(self) -> str:
        return f"{self.org}/{self.target}"

    @property
    def blocked(self) -> bool:
        return self.action.startswith("refused") or self.action.startswith("missing")


#: What an unprobed plan says of a target: the run never asked GitHub, so it neither
#: claims the repository exists nor that it does not (apply looks at it for real).
NOT_LOOKED_AT = "not looked at"

#: A repository holding a symlink or a name Windows cannot hold: a Windows work folder
#: would publish a DIFFERENT tree (a link became a copy, a file went missing).
REFUSED_ON_WINDOWS = "refused: cannot be exported from Windows"

ACTIONS = ("create", "update (empty repository)", "exists (compared at apply)",
           NOT_LOOKED_AT,
           "update via branch", "unchanged", "refused: banned marker",
           REFUSED_ON_WINDOWS,
           "refused: existing non-empty repository", "missing source")


@dataclass
class Plan:
    config: ExportConfig
    repos: list[RepoPlan]
    site: RepoPlan
    rename_rules: list[str]
    not_renamed: list[str]
    notes: list[str]
    out_dir: str
    stamp: str = ""

    @property
    def blocked(self) -> list[RepoPlan]:
        return [r for r in self.repos if r.blocked]

    def to_dict(self) -> dict:
        return {"config": self.config.to_dict(), "stamp": self.stamp,
                "out_dir": self.out_dir,
                "repos": [asdict(r) for r in self.repos], "site": asdict(self.site),
                "rename_rules": list(self.rename_rules),
                "not_renamed": list(self.not_renamed), "notes": list(self.notes)}


#: A file larger than this is refused rather than half-scanned (a person can exclude
#: it with the rename map's exclude list).
SCAN_LIMIT = 128 << 20
#: A file up to this size keeps its bytes from the rewrite pass for the scan (see
#: _scan_entries' ``known``); a larger one is read again, so memory stays bounded.
_KNOWN_LIMIT = 4 << 20


def _scan_file(path: str) -> tuple[list[str], str, bool]:
    """``(banned labels, text, clean_utf8)`` for one kept file. The scan reads the
    BYTES: a file that is not valid UTF-8 is decoded with replacement characters, a
    file with NUL bytes is scanned a second time with the NULs removed (a UTF-16 file
    spells every letter with one), and a file that cannot be read or is over
    :data:`SCAN_LIMIT` is itself a finding — nothing is skipped silently, because a
    scan that skips what it cannot read publishes it. ``clean_utf8`` says whether the
    text may be rewritten and written back."""
    try:
        if os.path.getsize(path) > SCAN_LIMIT:
            return ["too large to scan for secrets"], "", False
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError:
        return ["unreadable, so not scanned for secrets"], "", False
    return _scan_bytes(data)


def _scan_bytes(data: bytes) -> tuple[list[str], str, bool]:
    """:func:`_scan_file` for bytes already read."""
    try:
        text, clean = data.decode("utf-8"), b"\0" not in data
    except UnicodeDecodeError:
        text, clean = data.decode("utf-8", "replace"), False
    views = [text]
    if b"\0" in data:
        views.append(data.replace(b"\0", b"").decode("utf-8", "replace"))
    labels = _marker_labels(views)
    if not clean:
        # what the two views above cannot see: the robot footer in UTF-16 / UTF-32
        # (searched as BYTES, so no alignment or stray byte hides it) and the tokens
        # in an EBCDIC (cp037) file. Only the token rules run over the cp037 view: it
        # maps every byte to a character, and the looser rules would fire on binaries
        if "robot footer" not in labels and any(b in data for b in _ROBOT_WIDE):
            labels.append("robot footer")
        ebcdic = data.decode("cp037")
        labels += [label for label, rx in BANNED_MARKERS
                   if label in _TOKEN_LABELS and label not in labels and rx.search(ebcdic)]
    return labels, text, clean


#: The robot footer as UTF-16 and UTF-32 (both byte orders) spell it.
_ROBOT_WIDE = tuple("\U0001F916".encode(c)
                    for c in ("utf-16-le", "utf-16-be", "utf-32-le", "utf-32-be"))
#: The rules a cp037 (EBCDIC) view is searched with: prefix + length, nothing loose.
_TOKEN_LABELS = frozenset({"GitHub token", "GitHub fine-grained token", "AWS access key",
                           "Slack token"})


def _marker_labels(views: list[str]) -> list[str]:
    return [label for label, rx in BANNED_MARKERS if any(rx.search(v) for v in views)]


def _scan_entries(workdir: str, known: dict | None = None) -> list[str]:
    """``"<path>: <label>"`` for every banned marker in what a commit of ``workdir``
    publishes: every PATH (a file or folder name is published too), every link's
    TARGET (git stores it as the link's content), and every file's bytes. A path and
    a link target get the same BYTE checks as file content (a token in cp037, the
    robot footer in UTF-16): git stores and publishes them as bytes. The plan runs it,
    and apply scans the commit's own objects again (:func:`_scan_commit`).

    ``known`` maps a path to the bytes its file holds now, when the caller has them
    in hand (the rewrite pass read or wrote them a moment ago): those are scanned
    without opening the file a third time, which cost a third of a plan's file opens
    on Windows. Any other path is read from the folder, as before."""
    found: list[str] = []
    for rel in _tree_entries(workdir):
        full = os.path.join(workdir, rel)
        labels = _scan_bytes(os.fsencode(rel))[0]
        if os.path.islink(full):
            try:
                target = os.readlink(os.fsencode(full))
            except OSError:
                labels.append("unreadable link, so not scanned for secrets")
            else:
                labels += [lb for lb in _scan_bytes(target)[0] if lb not in labels]
        else:
            data = known.get(rel) if known else None
            scanned = _scan_bytes(data) if data is not None else _scan_file(full)
            labels += [lb for lb in scanned[0] if lb not in labels]
        # a name that is not UTF-8 is shown with replacement characters: the plan
        # files are written as UTF-8 and a raw (surrogate-escaped) name cannot be
        found += [f"{_shown(os.fsencode(rel))}: {label}" for label in labels]
    return found


def _shown(path) -> str:
    return path.decode("utf-8", "replace") if isinstance(path, bytes) else path


def _scan_objects(entries: list[tuple[str, str, object]], objects: dict[str, bytes]) -> list[str]:
    """:func:`_scan_entries` over a COMMIT: ``entries`` are ``(mode, sha, path)`` (the
    path as the tree stores it, bytes, or text), ``objects`` the raw object bytes by
    sha. The objects are what a push sends, so no attribute (``export-ignore``,
    ``working-tree-encoding``, a filter) stands between the scan and the published
    bytes. An entry that is not a file or a link, or whose object is missing, is a
    finding, not a skip."""
    found: list[str] = []
    for mode, sha, path in entries:
        raw = path if isinstance(path, bytes) else os.fsencode(path)
        labels = _scan_bytes(raw)[0]
        data = objects.get(sha)
        if mode not in ("100644", "100755", "120000"):
            labels.append(f"not a file or a link (mode {mode}), so not scanned for secrets")
        elif data is None:
            labels.append("object not readable, so not scanned for secrets")
        elif len(data) > SCAN_LIMIT:
            labels.append("too large to scan for secrets")
        else:
            # a link's object is its target: the same byte checks as a file's content
            labels += [lb for lb in _scan_bytes(data)[0] if lb not in labels]
        found += [f"{_shown(path)}: {label}" for label in labels]
    return found


def _object_id(kind: bytes, data: bytes, hexlen: int) -> str:
    """The name git gives an object of ``kind`` holding ``data``."""
    h = hashlib.sha1() if hexlen == 40 else hashlib.sha256()
    h.update(kind + b" " + str(len(data)).encode() + b"\0")
    h.update(data)
    return h.hexdigest()


def _parse_tree(data: bytes, rawlen: int) -> list[tuple[str, str, bytes]]:
    """``(mode, sha, name)`` per entry of a raw tree object."""
    out: list[tuple[str, str, bytes]] = []
    pos = 0
    while pos < len(data):
        sp = data.index(b" ", pos)
        nul = data.index(b"\0", sp)
        sha = data[nul + 1: nul + 1 + rawlen]
        if len(sha) != rawlen:
            raise ValueError("a tree entry is cut short")
        out.append((data[pos:sp].decode("ascii"), sha.hex(), data[sp + 1:nul]))
        pos = nul + 1 + rawlen
    return out


def _scan_commit(commit: str, objects: dict[str, tuple[bytes, bytes]], label: str
                 ) -> tuple[str, dict[str, tuple[bytes, bytes]], int, list[str]]:
    """Walk ``commit`` through ``objects`` (``sha -> (type, bytes)``, as read from the
    work folder) and scan everything it reaches: ``(tree, closure, files, found)``.

    Every object is checked against its own name (the hash of its bytes), so whatever
    git showed the reader in its place (a ``refs/replace`` entry, an alternate store)
    is either the real object or a refusal. ``closure`` is EXACTLY the set of objects
    a push of the commit can send: the commit, every tree, every file and link. The
    commit may have no parent (a fresh ``git init``; a graft or a swapped commit would
    otherwise bring history nobody scanned). Any problem raises: nothing is pushed."""
    hexlen = len(commit)
    rawlen = hexlen // 2
    closure: dict[str, tuple[bytes, bytes]] = {}

    def take(sha: str, kind: bytes) -> bytes:
        got = objects.get(sha)
        if got is None or got[0] != kind or _object_id(kind, got[1], hexlen) != sha:
            why = "missing" if got is None else (
                f"a {got[0].decode('ascii', 'replace')}" if got[0] != kind
                else "not the object its name says")
            raise RuntimeError(f"the snapshot commit of {label} could not be read as the "
                               f"push sends it ({kind.decode()} {sha[:12]} is {why}): "
                               "nothing is pushed")
        closure[sha] = got
        return got[1]

    body = take(commit, b"commit")
    head = body.split(b"\n\n", 1)[0].split(b"\n")
    trees = [ln[5:].decode("ascii", "replace") for ln in head if ln.startswith(b"tree ")]
    if len(trees) != 1 or not head[0].startswith(b"tree "):
        raise RuntimeError(f"the snapshot commit of {label} does not name one tree: "
                           "nothing is pushed")
    if any(ln.startswith(b"parent ") for ln in head):
        raise RuntimeError(f"the snapshot commit of {label} has a parent, so a push would "
                           "send history this export did not scan: nothing is pushed")
    tree = trees[0]
    found = [f"the commit itself: {lb}" for lb in _scan_bytes(body)[0]]
    entries: list[tuple[str, str, bytes]] = []
    todo = [(tree, b"")]
    while todo:
        sha, prefix = todo.pop()
        try:
            listed = _parse_tree(take(sha, b"tree"), rawlen)
        except (ValueError, UnicodeDecodeError):
            raise RuntimeError(f"a tree of the snapshot commit of {label} could not be "
                               "parsed: nothing is pushed") from None
        for mode, child, name in listed:
            path = prefix + name
            if mode == "40000":
                # a folder name is published as well, and an empty folder has no file
                # path that would show it
                found += [f"{_shown(path)}/: {lb}" for lb in _scan_bytes(path)[0]]
                todo.append((child, path + b"/"))
            else:
                entries.append((mode, child, path))
    blobs: dict[str, bytes] = {}
    for mode, sha, _path in entries:
        if mode in ("100644", "100755", "120000"):
            blobs[sha] = take(sha, b"blob")
    found += _scan_objects(sorted(entries, key=lambda e: e[2]), blobs)
    return tree, closure, len(entries), found


def _write_objects(git_dir: str, objects: dict[str, tuple[bytes, bytes]]) -> None:
    """Store ``objects`` as loose objects of the bare repository ``git_dir``."""
    for sha, (kind, data) in objects.items():
        folder = os.path.join(git_dir, "objects", sha[:2])
        os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, sha[2:]), "wb") as fh:
            fh.write(zlib.compress(kind + b" " + str(len(data)).encode() + b"\0" + data, 1))


def _parse_cat_file_batch(raw: bytes) -> dict[str, tuple[bytes, bytes]]:
    """``sha -> (type, bytes)`` from ``git cat-file --batch`` output."""
    objects: dict[str, tuple[bytes, bytes]] = {}
    pos = 0
    while pos < len(raw):
        nl = raw.index(b"\n", pos)
        head = raw[pos:nl].split(b" ")
        if len(head) != 3:                 # "<sha> missing" and the like
            pos = nl + 1
            continue
        size = int(head[2])
        objects[head[0].decode("ascii", "replace")] = (head[1], raw[nl + 1: nl + 1 + size])
        pos = nl + 1 + size + 1
    return objects


def _tree_entries(workdir: str) -> list[str]:
    """Every file and link under ``workdir`` (not ``.git``) — what ``git add`` of the
    folder must hold. A link to a directory is one entry and is not entered.

    Spelled with "/", git's own spelling, on every OS: on Windows relpath gives "\\",
    so a finding read "tests\\fake-token.sh" while the rename map's exclude rules (and
    the published tree) use "tests/fake-token.sh", and a rule copied from the plan never
    matched. ("/" is os.sep on Linux, so nothing changes there.)"""
    def rel(p: str) -> str:
        return os.path.relpath(p, workdir).replace(os.sep, "/")
    out: list[str] = []
    for dirpath, dirnames, filenames in os.walk(workdir):
        if dirpath == workdir and ".git" in dirnames:
            dirnames.remove(".git")
        for d in list(dirnames):
            if os.path.islink(os.path.join(dirpath, d)):
                out.append(rel(os.path.join(dirpath, d)))
                dirnames.remove(d)
        out.extend(rel(os.path.join(dirpath, f)) for f in filenames)
    return sorted(out)


def _excluded_reason(rel: str, workdir: str = "") -> str:
    """Why ``rel`` is dropped from a snapshot, or "". Most secret-shaped files go by
    NAME; ``.npmrc`` goes by CONTENT (needs ``workdir`` to read it)."""
    parts = rel.split("/")
    for p in parts[:-1]:
        if p in EXCLUDED_DIRS:
            return f"directory {p}/"
    base = parts[-1]
    if base in EXCLUDED_DIRS:
        return f"directory {base}/"
    if base in EXCLUDED_NAMES:
        return "excluded file name"
    if base in ENV_TEMPLATE_NAMES:
        return ""
    if base == ".npmrc":
        try:
            with open(os.path.join(workdir, rel), "rb") as fh:
                text = fh.read(1 << 20).decode("utf-8", "replace")
        except OSError:
            return "unreadable .npmrc (could hold a login)"
        return "npm login in .npmrc" if _NPMRC_LOGIN_RE.search(text) else ""
    for g in SECRET_PATHS:
        if rel == g or rel.endswith("/" + g):
            return f"secret-shaped path ({g})"
    if fnmatch.fnmatch(base, "*.asc"):
        # fail closed: only a file that SAYS it is a public key is kept
        try:
            with open(os.path.join(workdir, rel), "rb") as fh:
                first = fh.read(256).decode("utf-8", "replace").lstrip().splitlines()[:1]
        except OSError:
            return "unreadable *.asc (could be a private key)"
        if not first or first[0].strip() != _PUBLIC_ASC_HEADER:
            return "secret-shaped name (*.asc that is not a PGP public key)"
        return ""
    for g in SECRET_GLOBS:
        if fnmatch.fnmatch(base, g):
            return f"secret-shaped name ({g})"
    return ""


def _resolve_ref(runner: Runner, path: str, wanted: str) -> tuple[str, str]:
    """``(ref, commit)`` of the default branch: the checkout's ``origin/HEAD``, else
    ``origin/main``, else ``HEAD`` — or ``wanted`` when the config names one."""
    cands = [wanted] if wanted else []
    r = runner.run(["git", "symbolic-ref", "-q", "refs/remotes/origin/HEAD"], cwd=path)
    if r.returncode == 0 and r.text.strip():
        cands.append(r.text.strip())
    cands += ["refs/remotes/origin/main", "HEAD"]
    for ref in cands:
        r = runner.run(["git", "rev-parse", "-q", "--verify", f"{ref}^{{commit}}"],
                       cwd=path)
        if r.returncode == 0 and r.text.strip():
            return ref, r.text.strip()
    return "", ""


def _rmtree(path: str, *, ignore_errors: bool = False, osname: str | None = None) -> None:
    """shutil.rmtree that also removes READ-ONLY files on native Windows: git writes its
    objects read-only, and Windows refuses that delete, so a second plan for the same
    domain crashed emptying the work folder it had made the first time.

    Elsewhere it IS shutil.rmtree: a read-only file in a writable folder deletes fine
    there, and a chmod on a failing path would follow a link to whatever it names."""
    if (osname or os.name) != "nt":
        shutil.rmtree(path, ignore_errors=ignore_errors)
        return

    def clear_and_retry(func, p, exc):
        err = exc[1] if isinstance(exc, tuple) else exc
        try:
            # a link is never chmodded (that would change its target) and a link given
            # as the folder itself is refused, as shutil.rmtree refuses it
            if func is os.path.islink or os.path.islink(p):
                raise err
            os.chmod(p, stat.S_IWRITE)         # clears the read-only attribute only
            func(p)
        except OSError:
            if not ignore_errors:
                raise
    if sys.version_info >= (3, 12):
        shutil.rmtree(path, onexc=clear_and_retry)
    else:                                      # pragma: no cover - older Pythons
        shutil.rmtree(path, onerror=clear_and_retry)


#: Characters and device names a Windows path component cannot hold: the reserved
#: names Microsoft lists, the console's CONIN$/CONOUT$, COM0/LPT0 and the superscript
#: ports among them. Git for Windows' `git add` cannot index CONIN$, LPT0 or COM¹, so
#: with protectNTFS off for git archive they planned clean and failed at apply.
_WIN_BAD_CHARS = re.compile(r'[<>:"\\|?*\x00-\x1f]')
_WIN_DEVICES = re.compile(r"(con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³]|conin\$|conout\$)(\..*)?",
                          re.IGNORECASE)


def _windows_cannot_hold(name: str) -> bool:
    return any(_WIN_BAD_CHARS.search(part) or part.endswith((".", " "))
               or _WIN_DEVICES.fullmatch(part) for part in name.split("/") if part)


def _ntfs_git_alias(name: str) -> bool:
    """A component NTFS can read as the .git folder (its 8.3 name). core.protectNTFS
    kept it out of the tar; with that check off for git archive it is refused here,
    as `git add` would refuse it at apply."""
    return any(part.lower() == "git~1" for part in name.split("/"))


#: How git names the path it refused to read ("error: invalid path 'a:b.txt'").
_GIT_INVALID_PATH = re.compile(r"^error: invalid path '(.*)'$", re.MULTILINE)


def _git_refused_path(err: str) -> str:
    m = _GIT_INVALID_PATH.search(err or "")
    return m.group(1) if m else ""


#: NTFS's upcase table on ASCII: a-z to A-Z, nothing else.
_ASCII_UPPER = str.maketrans("abcdefghijklmnopqrstuvwxyz", "ABCDEFGHIJKLMNOPQRSTUVWXYZ")


def _case_clash(held: dict[str, str], name: str) -> str:
    """The path written earlier that ``name``, or one of its folders, is the same as on
    a case-blind Windows folder, or "" (and ``name`` and its folders are then recorded
    in ``held``). Only ASCII letters are folded: there that is exactly what NTFS does,
    while Python's upper() differs from the volume's table both ways beyond it (µ and
    Μ, ı and I are two names on NTFS; ᾳ and ᾼ are one). _snapshot asks the volume
    itself about the rest."""
    parts = name.split("/")
    for i in range(1, len(parts) + 1):
        path = "/".join(parts[:i])
        key = path.translate(_ASCII_UPPER)
        if held.setdefault(key, path) != path:
            return held[key]
    return ""


def _studio_cli(osname: str | None = None) -> list[str]:
    """How a person runs this Studio's CLI from a terminal. Frozen: the MSI's console
    twin beside the exe on Windows (the windowed one prints nothing), the Linux
    tarball's one executable elsewhere (it has no twin, and no hugmesh_studio module
    for a python3 to find). Unfrozen: the module, under the interpreter running it on
    Windows, where ``python3`` is usually the Microsoft Store alias."""
    windows = (osname or os.name) == "nt"
    if getattr(sys, "frozen", False):
        if windows:                     # ntpath: the exe's path is a Windows one
            return [ntpath.join(ntpath.dirname(sys.executable), "hugmesh-studio-cli.exe")]
        return [sys.executable]
    return [sys.executable if windows else "python3", "-m", "hugmesh_studio"]


def _snapshot(runner: Runner, path: str, ref: str, workdir: str,
              meta: dict | None = None, osname: str | None = None) -> list[str]:
    """``git archive`` the ref into ``workdir`` (emptied first); returns the files.

    On native Windows (``osname`` is ``os.name`` unless a test passes another) the folder
    cannot hold everything a tar can: ``meta`` then receives ``executables`` (the
    files whose mode has an x bit, restored in the index at commit) and ``lost`` (links,
    names Windows cannot hold, names that differ from an earlier one only in case, and
    anything the extraction could not write: none is extracted, each refuses the
    repository). The count apply checks is taken from the folder, so a member missing
    from it unrecorded here would be published missing, with no word said."""
    windows = (osname or os.name) == "nt"
    if os.path.isdir(workdir):
        _rmtree(workdir)
    os.makedirs(workdir)
    # the bytes as committed: Git for Windows defaults core.autocrlf=true, which made
    # git archive hand every text file over with CRLF line endings
    argv = ["git", "-c", "core.autocrlf=false", "-c", "core.eol=lf"]
    if windows:
        # Git for Windows' core.protectNTFS refused the WHOLE tree over one name
        # Windows cannot hold (aux.txt, what?.txt, a trailing dot), so one such file
        # failed the plan of every repository with a raw git error. git archive writes
        # no file: the names are judged member by member below, which refuses just
        # this repository with the sentence that says why
        argv += ["-c", "core.protectNTFS=false"]
    r = runner.run([*argv, "archive", "--format=tar", ref], cwd=path, timeout=1800)
    if r.returncode != 0:
        refused = _git_refused_path(r.err) if windows else ""
        if not refused:
            raise RuntimeError(f"git archive {ref} failed in {path}: {r.err.strip()}")
        # a ':' in a name Git for Windows refuses whatever protectNTFS says: the tree
        # cannot be read here at all, so nothing is extracted and the repository is
        # refused (ls-tree reads names without that check, to list every one)
        ls = runner.run(["git", "ls-tree", "-r", "-z", "--name-only", ref], cwd=path)
        names = [n for n in ls.text.split("\0") if n and _windows_cannot_hold(n)] \
            if ls.returncode == 0 else []
        if refused not in names:
            names.insert(0, refused)
        if meta is not None:
            meta["executables"] = []
            # only a ':' stops git reading the tree; aux.txt or CON beside it would be
            # read, and are named for what they are (the note asks to rename them all)
            meta["lost"] = [(n, "a name Git for Windows refuses to read"
                             if n == refused or ":" in n else "a name Windows cannot hold")
                            for n in names]
            meta["refused"] = refused
            meta["unreadable"] = True
        return []
    files: list[str] = []
    executables: list[str] = []
    lost: list[tuple[str, str]] = []          # (name, why)
    held: dict[str, str] = {}                 # Windows: case-blind path -> the one written
    merged: set[str] = set()                  # Windows: folders the volume made one
    root = os.path.realpath(workdir)
    resolved: dict[str, str] = {}             # parent folder -> its realpath
    with tarfile.open(fileobj=io.BytesIO(r.stdout), mode="r:") as tf:
        for member in tf.getmembers():
            if not (member.isfile() or member.isdir() or member.issym()):
                continue
            # the Windows checks come BEFORE the inside check: ntpath reads "a:b" as a
            # drive and "a\..\..\x" as climbing out, two ordinary names in a git tree
            # that the inside check below would otherwise drop without a word
            if windows and member.issym():
                lost.append((member.name, "a symbolic link (Windows would copy it)"))
                continue
            if windows and _windows_cannot_hold(member.name):
                lost.append((member.name, "a name Windows cannot hold"))
                continue
            if windows and _ntfs_git_alias(member.name):
                lost.append((member.name, "a name Windows reads as the .git folder"))
                continue
            if not _member_stays_inside(workdir, member, root=root, resolved=resolved):
                if windows and not member.isdir():
                    lost.append((member.name, "a path that leaves the work folder here"))
                continue
            if windows:
                clash = _case_clash(held, member.name.rstrip("/"))
                if clash:
                    # NTFS folds case: README and readme are one file there (the second
                    # overwrote the first), Docs and docs/ cannot both exist. A
                    # directory's own entry says nothing: its files are each reported
                    if not member.isdir():
                        lost.append((member.name, f"differs from {clash} only in case "
                                                  "(one name on Windows)"))
                    continue
                # beyond ASCII the volume's own table decides: git archive never
                # repeats a path and writes a folder before what is in it, so a
                # destination already there, or a folder already merged into another,
                # is two names the volume holds as one
                into = next((d for d in merged if member.name.startswith(d + "/")), "")
                if into or os.path.lexists(os.path.join(workdir, member.name)):
                    if member.isdir():
                        merged.add(member.name.rstrip("/"))
                    elif into:
                        lost.append((member.name, f"in {into}/, a folder that differs only "
                                                  "in case from one written before it "
                                                  "(one name on Windows)"))
                    else:
                        lost.append((member.name, "differs only in case from a path "
                                                  "written before it (one name on Windows)"))
                    continue
            try:
                try:
                    tf.extract(member, workdir, filter="data")
                except TypeError:
                    # a Python older than 3.12 / 3.11.4 / 3.10.12 has no extraction
                    # filter; _member_stays_inside above (name, parent folder and
                    # link target, all resolved) is what keeps the write inside
                    tf.extract(member, workdir)
            except (tarfile.FilterError, OSError) as exc:
                # tarfile leaves a member that failed part-way (a full disk, a file
                # held open) half-written. That file would be counted, committed and
                # published, while the plan lists it as dropped: remove it, on every
                # OS (unlink removes a link itself, never its target).
                if not member.isdir():
                    partial = os.path.join(workdir, *member.name.split("/"))
                    try:
                        if os.path.lexists(partial):
                            os.unlink(partial)
                    except OSError:
                        pass
                # a link that points outside the tree, or a name the filter
                # refuses: left out of the snapshot rather than written anywhere.
                # On Windows also a path past MAX_PATH (long paths are off by
                # default) or a file another program holds open: recorded, as the
                # published tree would lack it
                if windows and not member.isdir():
                    lost.append((member.name, f"could not be written here ({exc})"))
                continue
            finally:
                if member.issym():
                    # a link now on disk (or half-written) can redirect a folder a
                    # later member lands in: resolve every parent afresh from here
                    resolved.clear()
            if windows and member.isfile() and member.mode & 0o111:
                executables.append(member.name)
            # a link is published too (its target is its content): it goes through
            # the exclusion rules and the scan like a file
            if member.isfile() or member.issym():
                files.append(member.name)
    if meta is not None:
        meta["executables"] = executables
        meta["lost"] = lost
    return sorted(files)


def _member_stays_inside(workdir: str, member: tarfile.TarInfo, *, root: str = "",
                         resolved: dict | None = None) -> bool:
    """True when extracting ``member`` can only write inside ``workdir``. Checked
    whether or not the Python has extraction filters, so the safety does not hang on
    the interpreter's default: the name must stay under the folder, the folder it lands
    in must RESOLVE (links followed) to somewhere under it, and a link must be
    relative and point inside.

    ``root`` is ``realpath(workdir)`` and ``resolved`` caches each parent's realpath,
    when the caller passes them: a snapshot asked twice per member, and on Windows
    every realpath opens the path (40,900 calls, 11 s of one plan). The caller must
    clear ``resolved`` once a link is written, as a link can change what a later
    parent resolves to."""
    root = root or os.path.realpath(workdir)
    dest = os.path.normpath(os.path.join(root, member.name))
    if dest != root and not dest.startswith(root + os.sep):
        return False
    folder = os.path.dirname(dest)
    if resolved is None:
        parent = os.path.realpath(folder)
    else:
        parent = resolved.get(folder)
        if parent is None:
            parent = resolved[folder] = os.path.realpath(folder)
    if parent != root and not parent.startswith(root + os.sep):
        return False
    if member.issym():
        if os.path.isabs(member.linkname):
            return False
        target = os.path.normpath(os.path.join(parent, member.linkname))
        if target != root and not target.startswith(root + os.sep):
            return False
    return True


def _dropped_by_name(rel: str) -> bool:
    """True when the exclusion rules drop ``rel`` whatever it holds: an entry Windows
    could not write was never extracted, so the two rules that read the bytes
    (``.npmrc``, ``*.asc``) cannot be asked and do not count as dropping it."""
    parts = rel.split("/")
    if any(p in EXCLUDED_DIRS for p in parts):
        return True
    if parts[-1] == ".npmrc" or fnmatch.fnmatch(parts[-1], "*.asc"):
        return False
    return bool(_excluded_reason(rel))


def _prepare_repo(runner: Runner, name: str, cfg: ExportConfig, rules, out_dir: str,
                  skip_globs, osname: str | None = None) -> RepoPlan:
    target = repo_target_name(name, cfg)
    # the target names a folder that _snapshot empties and a repository gh creates,
    # so it must be a plain name that stays under <out>/work, whatever fed it
    workdir = os.path.join(out_dir, "work", target)
    if not _REPO_RE.match(target) or os.path.dirname(os.path.realpath(workdir)) \
            != os.path.realpath(os.path.join(out_dir, "work")):
        raise ValueError(f"not a repository name: {target!r} (from {name!r})")
    rp = RepoPlan(source=name, target=target, org=cfg.org.strip(),
                  visibility=cfg.visibility, action="")
    rp.source_path = _source_path(name, cfg)
    git_marker = os.path.join(rp.source_path, ".git") if rp.source_path else ""
    # a worktree's .git is a FILE pointing at the main repository; both count
    if not git_marker or not (os.path.isdir(git_marker) or os.path.isfile(git_marker)):
        rp.action = "missing source"
        rp.notes.append(f"no git checkout at {rp.source_path or '<no source root>'}")
        return rp
    rp.ref, rp.source_commit = _resolve_ref(runner, rp.source_path, cfg.ref)
    if not rp.ref:
        rp.action = "missing source"
        rp.notes.append(f"{rp.source_path}: no origin/HEAD, origin/main or HEAD to export")
        return rp
    rp.workdir = workdir
    meta: dict = {}
    files = _snapshot(runner, rp.source_path, rp.ref, rp.workdir, meta, osname=osname)
    if meta.get("unreadable"):
        # nothing was extracted, so the exclude list cannot help: git refuses the
        # tree before any path in it is left out
        rp.windows_lost = [f"{rel}: {why}" for rel, why in meta["lost"]]
        rp.action = REFUSED_ON_WINDOWS
        shown = "; ".join(rp.windows_lost[:5]) + (" ..." if len(rp.windows_lost) > 5 else "")
        these = "this file" if len(rp.windows_lost) == 1 else "these files"
        rp.notes.append(f"Git for Windows cannot read this repository at all (it refuses "
                        f"the name {meta.get('refused') or meta['lost'][0][0]}), so it "
                        f"cannot be exported from here: {shown}. Export it from the "
                        f"Studio inside WSL2 (or Linux), or rename {these} in the "
                        f"source repository.")
        return rp
    exclude_globs = list(cfg.rename_map.get("exclude") or [])
    # an entry the export drops anyway (CLAUDE.md as a link to AGENTS.md, a link
    # under node_modules/, anything the rename map excludes) is no loss: Linux does
    # not publish it either, and lists it as excluded, as the plan here does too
    dropped: dict[str, str] = {}
    for rel, why in meta.get("lost") or []:
        if _dropped_by_name(rel):
            dropped[rel] = _excluded_reason(rel)   # by name: reads no bytes
        elif _glob_matches(rel, name, exclude_globs):
            dropped[rel] = "excluded by the rename map"
        else:
            rp.windows_lost.append(f"{rel}: {why}")
    kept: list[str] = []
    for rel in sorted([*files, *dropped]):
        if rel in dropped:                     # never written here: nothing to unlink
            rp.excluded.append(f"{rel}: {dropped[rel]}")
            continue
        why = _excluded_reason(rel, rp.workdir)
        if not why and _glob_matches(rel, name, exclude_globs):
            why = "excluded by the rename map"
        if why:
            rp.excluded.append(f"{rel}: {why}")
            try:
                os.unlink(os.path.join(rp.workdir, rel))
            except OSError:
                pass
            continue
        kept.append(rel)
    executable = set(meta.get("executables") or [])
    rp.executables = [rel for rel in kept if rel in executable]
    # drop the directories the exclusions emptied (and the excluded dirs themselves)
    for dirpath, dirnames, _files in os.walk(rp.workdir, topdown=True):
        for d in list(dirnames):
            if d in EXCLUDED_DIRS:
                _rmtree(os.path.join(dirpath, d), ignore_errors=True)
                dirnames.remove(d)
    for dirpath, dirnames, filenames in os.walk(rp.workdir, topdown=False):
        if not dirnames and not filenames and dirpath != rp.workdir:
            try:
                os.rmdir(dirpath)
            except OSError:
                pass
    settings_note = ""
    rp.kind = _kind(rp.workdir)
    if rp.kind.startswith("java"):
        rp.maven_settings, settings_note = _maven_settings(rp.workdir)
        # not every Java repository carries the wrapper (the build-config one is a
        # plain jar built with `mvn`): the generated step must not assume it
        rp.has_mvnw = os.path.isfile(os.path.join(rp.workdir, "mvnw"))
    unrewritten: list[str] = []
    # path -> the bytes the file holds once this loop is done, for the scan below
    # (files up to _KNOWN_LIMIT, so a repository of large assets is not held in memory)
    known: dict[str, bytes] = {}
    for rel in kept:
        full = os.path.join(rp.workdir, rel)
        if os.path.islink(full) or _glob_matches(rel, name, skip_globs):
            continue                       # a link's target is published as it is
        try:
            if os.path.getsize(full) > SCAN_LIMIT:
                continue                   # the scan below refuses it as too large
            with open(full, "rb") as fh:
                data = fh.read()
        except OSError:
            continue                       # the scan below reports it as unreadable
        try:
            text, clean_utf8 = data.decode("utf-8"), b"\0" not in data
        except UnicodeDecodeError:
            text, clean_utf8 = data.decode("utf-8", "replace"), False
        new, n = rewrite_text(text, rules)
        if not n or not clean_utf8:
            if len(data) <= _KNOWN_LIMIT:
                known[rel] = data          # left byte for byte
            if n:
                # the bytes are published as they are (decoding with replacement and
                # writing back would corrupt them); the plan says which files it left
                unrewritten.append(rel)
            continue
        rp.rewrites[rel] = n
        # written as bytes: the text keeps its own line endings (a text-mode write on
        # Windows turned every LF into CRLF, and a CRLF into CR CR LF), and the scan
        # below is handed exactly what is on disk
        written = new.encode("utf-8")
        with open(full, "wb") as fh:
            fh.write(written)
        if len(written) <= _KNOWN_LIMIT:
            known[rel] = written
    if unrewritten:
        shown = ", ".join(unrewritten[:5]) + (" ..." if len(unrewritten) > 5 else "")
        rp.notes.append(f"{len(unrewritten)} file(s) name a renamed token but are not UTF-8 "
                        f"text, so they were published byte for byte, not rewritten: {shown}")
    # EVERYTHING the commit will hold is scanned AFTER the rewrites, as it will be
    # published: every path, every link target and every file's bytes (a file that is
    # not UTF-8, or holds a NUL, a link, and a file name were each once skipped here
    # and a token in them was published)
    rp.banned = _scan_entries(rp.workdir, known)
    # what is counted is what the commit must hold (apply checks it): files and links
    rp.files = len(_tree_entries(rp.workdir))
    if rp.banned:
        rp.action = "refused: banned marker"
        rp.notes.append("remove the marker from the source repository, or drop the "
                        "file from the snapshot with the rename map's exclude list "
                        f"(\"{name}:<path>\") — the export never publishes it")
    elif rp.windows_lost:
        rp.action = REFUSED_ON_WINDOWS
        shown = "; ".join(rp.windows_lost[:5]) + (" ..." if len(rp.windows_lost) > 5 else "")
        rp.notes.append(f"{len(rp.windows_lost)} file(s) or link(s) cannot be written to a Windows "
                        f"folder as they are, so the published repository would differ "
                        f"from the source: {shown}. Export it from the Studio inside WSL2 "
                        f"(or Linux), or exclude them with the rename map's exclude list "
                        f"(\"{name}:<path>\").")
    if settings_note:
        rp.notes.append(settings_note)
    return rp


def _kind(workdir: str) -> str:
    if os.path.isfile(os.path.join(workdir, "pom.xml")):
        return "java+settings" if os.path.isfile(os.path.join(workdir, "settings.xml")) \
            else "java"
    if os.path.isfile(os.path.join(workdir, "angular.json")):
        return "angular"
    return "other"


#: The settings file that resolves the org's private libraries from GitHub Packages.
CI_SETTINGS = ".github/maven-ci-settings.xml"


def _maven_settings(workdir: str) -> tuple[str, str]:
    """``(file, note)``: the Maven settings a GitHub build of this repository passes.
    The repository-root ``settings.xml`` is normally the GitLab group-registry file
    (it reads ``CI_API_V4_URL``), which cannot work from GitHub — so the CI settings
    file wins, a root file is used only when it is not the GitLab one, and otherwise
    the build passes none (and the plan says so)."""
    if os.path.isfile(os.path.join(workdir, CI_SETTINGS)):
        return CI_SETTINGS, ""
    root = os.path.join(workdir, "settings.xml")
    if not os.path.isfile(root):
        return "", ""
    try:
        with open(root, encoding="utf-8", errors="replace") as fh:
            gitlab = "CI_API_V4_URL" in fh.read()
    except OSError:
        gitlab = True
    if gitlab:
        return "", ("settings.xml is the GitLab registry file and there is no "
                    f"{CI_SETTINGS}: the generated build runs Maven without -s, "
                    "so private parent POMs will not resolve from GitHub")
    return "settings.xml", ""


def _is_rename_redirect(info: dict, rp: RepoPlan) -> bool:
    """``gh repo view`` FOLLOWS GitHub's rename redirects: asking for ``org/new-name`` of a
    repository that was once called that answers with the repository it is NOW called,
    exit 0. The answer's ``name`` then differs from the one asked for. That is not the
    target: pushing to it would write into the renamed repository, and treating it as
    'exists' would stop the export from ever creating the real one. GitHub drops the
    redirect when a new repository takes the old name, so a redirect counts as free."""
    name = str((info or {}).get("name") or "")
    return bool(name) and name.lower() != rp.target.lower()


def _probe(runner: Runner, rp: RepoPlan, cfg: ExportConfig) -> None:
    """Ask ``gh`` whether the target exists and is empty; decide the action word.
    A probe that fails (no gh, no login, no network) leaves the decision to apply,
    and says so — never guesses 'create'."""
    r = runner.run(["gh", "repo", "view", rp.target_full, "--json",
                    "name,isEmpty,visibility"], timeout=60)
    if r.returncode != 0:
        err = r.err.strip().lower()
        # only GitHub's own two spellings of 'no such repository': a bare "not found"
        # also reads "gh: command not found", which is no answer about the repository
        if "could not resolve to a repository" in err or "http 404" in err:
            rp.action = "create"
            return
        rp.action = NOT_LOOKED_AT
        rp.notes.append(f"gh repo view did not answer ({r.err.strip()[:120] or 'no gh'}): "
                        "apply decides create/update from the repository itself")
        return
    try:
        info = json.loads(r.text or "{}")
    except ValueError:
        info = {}
    if _is_rename_redirect(info, rp):
        rp.action = "create"
        rp.notes.append(f"{rp.target_full} is only a GitHub rename redirect to "
                        f"{rp.org}/{info.get('name')}: a new repository is created under the "
                        "new name and the old one is left untouched")
        return
    if info.get("isEmpty"):
        rp.action = "update (empty repository)"
    elif cfg.update == UPDATE_BRANCH:
        rp.action = "update via branch"
    else:
        rp.action = "exists (compared at apply)"
    vis = str(info.get("visibility") or "").lower()
    if vis and vis != cfg.visibility:
        rp.notes.append(f"exists as {vis}; visibility is never changed by the export")


def plan(cfg: ExportConfig, runner: Runner | None = None, *, probe: bool = True,
         stamp: str = "", osname: str | None = None,
         progress: Callable[[str], None] | None = None) -> Plan:
    """The read-only half: the repository set, one snapshot per repository under
    ``<out>/work/``, the rewrites and exclusions per file, the banned-marker scan,
    the generated site repository, and the plan files. Nothing is created or
    pushed; with ``probe`` the target repositories are LOOKED AT through ``gh``.
    ``osname`` (``os.name`` by default) picks the native-Windows snapshot rules.
    ``progress`` gets one line as each repository starts (a plan of the generator
    takes minutes, and the CLI printed nothing until the end)."""
    runner = runner or SubprocessRunner()
    problems = cfg.problems()
    if problems:
        raise ValueError("; ".join(problems))
    cfg.domain = cfg.domain.strip().lower()
    cfg.org = cfg.org.strip()
    stamp = stamp or _dt.datetime.now(_dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    out_dir = os.path.abspath(cfg.out_dir or os.path.join(
        cfg.generator_dir, "out", "org-export", cfg.domain))
    os.makedirs(out_dir, exist_ok=True)
    names, notes = domain_repo_names(cfg)
    rules = rename_rules(cfg, names)
    skip_globs = list(cfg.rename_map.get("skip_rewrite") or [])
    repos: list[RepoPlan] = []
    for i, name in enumerate(names, 1):
        if progress is not None:
            progress(f"[plan {i}/{len(names)}] {name}: snapshot, rewrite and scan")
        rp = _prepare_repo(runner, name, cfg, rules, out_dir, skip_globs, osname=osname)
        if not rp.action:
            if probe:
                _probe(runner, rp, cfg)
            else:
                rp.action = NOT_LOOKED_AT
        repos.append(rp)
    site = _prepare_site(cfg, repos, out_dir, stamp)
    if probe:
        _probe(runner, site, cfg)
    else:
        site.action = NOT_LOOKED_AT
    p = Plan(config=cfg, repos=repos, site=site,
             rename_rules=[f"{rx.pattern!s} -> {rep}  ({note})" for rx, rep, note in rules],
             not_renamed=list(NOT_RENAMED), notes=notes, out_dir=out_dir, stamp=stamp)
    with open(os.path.join(out_dir, "org-export-plan.json"), "w", encoding="utf-8") as fh:
        json.dump(p.to_dict(), fh, indent=2, sort_keys=True)
    with open(os.path.join(out_dir, "org-export-plan.txt"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(plan_lines(p)) + "\n")
    return p


# ── the site repository ────────────────────────────────────────────────────────────
def _render(template: str, values: dict[str, str]) -> str:
    for k, v in values.items():
        template = template.replace("{{" + k + "}}", v)
    return template


def _build_word(kind: str) -> str:
    return {"java": "java", "java+settings": "java", "angular": "angular"}.get(kind, "none")


def _prepare_site(cfg: ExportConfig, repos: list[RepoPlan], out_dir: str,
                  stamp: str) -> RepoPlan:
    site = RepoPlan(source="", target=cfg.site_repo, org=cfg.org, visibility=cfg.visibility,
                    action="", kind="site")
    site.workdir = os.path.join(out_dir, "work", cfg.site_repo)
    if os.path.isdir(site.workdir):
        _rmtree(site.workdir)
    os.makedirs(os.path.join(site.workdir, ".github", "workflows"))
    exported = [r for r in repos if not r.blocked]
    rows = [{"name": r.target, "source": r.source, "build": _build_word(r.kind),
             "settings": r.maven_settings, "mvnw": r.has_mvnw, "visibility": r.visibility,
             "url": f"https://github.com/{r.org}/{r.target}"} for r in exported]
    # NO run stamp anywhere in the site's content: the same inputs must give the
    # same tree, so a re-run reports the site `unchanged` like every other repository
    repos_json = {"domain": cfg.domain, "org": cfg.org, "brand": cfg.effective_brand,
                  "site": cfg.site_repo, "repos": rows}
    # TITLE is free text and renders into index.html only, so it is HTML-escaped
    # here; the other values are regex-validated slugs and hostnames
    values = {"DOMAIN": cfg.domain, "ORG": cfg.org, "BRAND": cfg.effective_brand,
              "SITE_REPO": cfg.site_repo,
              "TITLE": html.escape(cfg.site_title or cfg.domain, quote=True),
              "REPO_COUNT": str(len(rows))}
    from .org_export_site import TEMPLATES     # lazy: ~10 KB of text, only needed here
    written: list[str] = []
    for dst, template in TEMPLATES:
        text = _render(template, values)
        with open(os.path.join(site.workdir, dst), "w", encoding="utf-8",
                  newline="") as fh:            # published: LF on every OS
            fh.write(text)
        written.append(dst)
    with open(os.path.join(site.workdir, "repos.json"), "w", encoding="utf-8",
              newline="") as fh:
        json.dump(repos_json, fh, indent=2)
    written.append("repos.json")
    site.files = len(written)
    site.notes.append(f"generated: {', '.join(written)}")
    if len(exported) != len(repos):
        site.notes.append(f"{len(repos) - len(exported)} repository(ies) left out of "
                          "repos.json because their export is blocked")
    return site


# ── apply ──────────────────────────────────────────────────────────────────────────
@dataclass
class RepoResult:
    target: str
    url: str
    action: str
    commit: str = ""
    tree: str = ""
    branch: str = ""
    skipped: str = ""

    @property
    def ok(self) -> bool:
        return not self.skipped


@dataclass
class Result:
    stamp: str
    repos: list[RepoResult]
    result_path: str = ""
    calls: list[list[str]] = field(default_factory=list)

    @property
    def failures(self) -> list[RepoResult]:
        return [r for r in self.repos if r.skipped]

    def to_dict(self) -> dict:
        return {"stamp": self.stamp, "repos": [asdict(r) for r in self.repos]}


_FORBIDDEN_FLAGS = ("--force", "-f", "--force-with-lease", "--mirror", "--delete",
                    "--prune")


def _git_env(cfg: ExportConfig, stamp: str) -> dict[str, str]:
    date = stamp if stamp.endswith("Z") and "T" in stamp else ""
    # the person's gh login is the credential — never a token in the env
    env = {"GIT_TERMINAL_PROMPT": "0"}
    # an author only when the config names one; otherwise git's own identity of
    # the person running the export (user.name / user.email) authors the snapshot
    if (cfg.author_name or "").strip() and (cfg.author_email or "").strip():
        env.update({"GIT_AUTHOR_NAME": cfg.author_name.strip(),
                    "GIT_AUTHOR_EMAIL": cfg.author_email.strip(),
                    "GIT_COMMITTER_NAME": cfg.author_name.strip(),
                    "GIT_COMMITTER_EMAIL": cfg.author_email.strip()})
    if date:
        iso = f"{date[0:4]}-{date[4:6]}-{date[6:8]}T{date[9:11]}:{date[11:13]}:{date[13:15]}+0000"
        env["GIT_AUTHOR_DATE"] = iso
        env["GIT_COMMITTER_DATE"] = iso
    return env


def _run_checked(runner: Runner, calls: list[list[str]], argv: list[str], *,
                 stage: bool = False, **kw) -> RunResult:
    """Run one call through the runner after the never-force check. ``stage`` is the
    ONE exemption: a local ``git add --force`` of the snapshot folder, which forces
    FILES past ignore rules and pushes nothing anywhere."""
    for flag in argv:
        if stage and flag == "--force" and argv[:1] == ["git"] and "add" in argv \
                and "push" not in argv:
            continue
        if flag in _FORBIDDEN_FLAGS or (flag.startswith("+") and argv[0] == "git"):
            raise RuntimeError(f"refusing to run {shlex.join(argv)}: {flag} is never used")
    calls.append(list(argv))
    return runner.run(argv, **kw)


def _no_replace(env: dict[str, str]) -> dict[str, str]:
    """``env`` with git's object replacement off: a ``refs/replace`` entry makes git's
    readers show other objects than a push sends (pack-objects ignores it)."""
    return {**env, "GIT_NO_REPLACE_OBJECTS": "1"}


def _restore_executables(runner, calls, rp: RepoPlan, wd: str, env) -> None:
    """Native Windows: put back the x bits the folder could not hold (``rp.executables``,
    from the tar headers) in the index, before the commit is made and scanned. Without
    this ./mvnw and every script was published as 100644. Each path goes in as
    ``./<path>``: the never-force check reads every word, ``--`` or not, so a file at
    the top named ``+build.sh`` or ``-f`` refused the repository at apply."""
    for i in range(0, len(rp.executables), 200):
        argv = ["git", "update-index", "--chmod=+x", "--",
                *("./" + rel for rel in rp.executables[i:i + 200])]
        r = _run_checked(runner, calls, argv, cwd=wd, env=env)
        if r.returncode != 0:
            raise RuntimeError(f"git update-index --chmod=+x failed in {wd}: "
                               f"{r.err.strip()[:160]}: nothing is pushed")


def _commit_snapshot(runner, calls, rp: RepoPlan, cfg: ExportConfig, stamp: str,
                     message: str, push_dir: str,
                     osname: str | None = None) -> tuple[str, str]:
    """One fresh commit in the work tree, copied object by object into ``push_dir``
    (a bare repository only this export writes) after every object was checked
    against its name and scanned; ``(commit, tree)``. The push runs from
    ``push_dir``, so it can send the scanned objects and nothing else. ``osname`` is
    ``os.name`` unless a test passes another."""
    env = _git_env(cfg, stamp)
    wd = rp.workdir
    if os.path.isdir(os.path.join(wd, ".git")):
        _rmtree(os.path.join(wd, ".git"))
    steps = [["git", "init", "-q", "-b", "main"]]
    if (osname or os.name) == "nt":
        # Python wrote a path past 260 characters where Windows long paths are on, and
        # Git for Windows (core.longpaths unset by default) skipped it in `add` with
        # exit 0: the plan counted the file, apply refused a count that named no
        # cause. Set in the work repository only, which this export just made
        steps.append(["git", "config", "core.longpaths", "true"])
    steps += [# --force: no ignore rule may apply. The snapshot's own .gitignore and
              # the person's global core.excludesFile would otherwise leave tracked
              # files out of the commit while the plan still counted them
              ["git", "-c", "core.autocrlf=false", "add", "-A", "--force"],
              ["git", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty",
               "-m", message]]
    for argv in steps:
        r = _run_checked(runner, calls, argv, cwd=wd, env=env, stage="add" in argv)
        if r.returncode != 0:
            raise RuntimeError(f"{shlex.join(argv)} failed in {wd}: {r.err.strip()}")
        if "add" in argv:
            _restore_executables(runner, calls, rp, wd, env)
    # the commit is pinned by its sha NOW, before anything reads it: every check below
    # and the push read that sha, never HEAD. The folder is an ordinary directory, so a
    # writer to it can move HEAD between this scan and the push; a push of HEAD would
    # then send a commit nobody scanned while the result file named this one
    pinned = _run_checked(runner, calls, ["git", "rev-parse", "--verify", "-q",
                                          "HEAD^{commit}"], cwd=wd, env=_no_replace(env))
    commit = pinned.text.strip()
    if pinned.returncode != 0 or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", commit):
        raise RuntimeError(f"the snapshot commit of {rp.target_full} could not be named "
                           f"({pinned.err.strip()[:160]}): nothing is pushed")
    # the plan's scan saw the FOLDER; the folder can change between plan and apply
    # (it is an ordinary directory under the out folder), and git's attributes can
    # make the committed bytes differ from it (a working-tree-encoding converts on
    # add, an export-ignore hides a path from git archive). So the commit's OWN
    # objects are read, each checked against its name (what git shows a reader can be
    # a replacement, a push sends the real object), walked from the pinned sha and
    # scanned: the commit, every tree, every file and link. Any finding refuses it.
    objs = _run_checked(runner, calls, ["git", "cat-file", "--batch-all-objects", "--batch"],
                        cwd=wd, env=_no_replace(env), timeout=1800)
    if objs.returncode != 0:
        raise RuntimeError(f"reading the snapshot commit of {rp.target_full} failed "
                           f"({objs.err.strip()[:160]}): it could not be "
                           "scanned, nothing is pushed")
    tree, closure, held, found = _scan_commit(commit, _parse_cat_file_batch(objs.stdout),
                                              rp.target_full)
    # the commit must hold every file the plan counted: a count that differs is
    # reported, never pushed, and never compared as an 'unchanged' tree. Against the
    # PLAN's count, not a fresh walk of the folder: a folder that changed since Plan
    # (another plan reusing the same out folder) is no longer what was shown
    if held != rp.files:
        raise RuntimeError(f"the snapshot commit of {rp.target_full} holds {held} files "
                           f"but the plan counted {rp.files}: files were left out of (or "
                           "added to) the commit, nothing is pushed")
    if found:
        shown = "; ".join(found[:5]) + (" ..." if len(found) > 5 else "")
        raise RuntimeError(f"the snapshot commit of {rp.target_full} holds a banned "
                           f"marker the plan did not show ({shown}): nothing is pushed")
    # git's own answer for the tree must be the one walked above
    named = _run_checked(runner, calls, ["git", "rev-parse", f"{commit}^{{tree}}"],
                         cwd=wd, env=_no_replace(env)).text.strip()
    if named != tree:
        raise RuntimeError(f"git names the tree of the snapshot commit of {rp.target_full} "
                           f"{named or 'nothing'}, not the scanned {tree}: nothing is pushed")
    # the scanned objects, and ONLY those, go into the push repository: a bare one this
    # export made, outside the work folder, whose config, hooks, refs and grafts no
    # writer to the work folder reaches. What a push of the sha from there can send is
    # then exactly what `rev-list --objects` lists, and that must be the scanned set
    fmt = ["--object-format=sha256"] if len(commit) == 64 else []
    r = _run_checked(runner, calls, ["git", "init", "-q", "--bare", *fmt, push_dir],
                     cwd=push_dir, env=_no_replace(env))
    if r.returncode != 0:
        raise RuntimeError(f"git init of the push repository for {rp.target_full} failed "
                           f"({r.err.strip()[:160]}): nothing is pushed")
    _write_objects(push_dir, closure)
    sent = _run_checked(runner, calls, ["git", "rev-list", "--objects", "--no-object-names",
                                        commit], cwd=push_dir, env=_no_replace(env),
                        timeout=600)
    listed = set(sent.text.split())
    if sent.returncode != 0 or listed != set(closure):
        raise RuntimeError(f"the push repository for {rp.target_full} would send "
                           f"{len(listed)} objects, not the {len(closure)} scanned "
                           f"({sent.err.strip()[:120]}): nothing is pushed")
    return commit, tree


def _push_one(runner, calls, rp: RepoPlan, cfg: ExportConfig, stamp: str,
              create_missing: bool) -> RepoResult:
    url = f"{cfg.remote_base}{rp.target_full}.git"
    res = RepoResult(target=rp.target_full, url=url, action=rp.action)
    if rp.blocked:
        res.skipped = rp.action + ("; " + "; ".join(rp.notes) if rp.notes else "")
        return res
    message = (f"Export {rp.source or rp.target} for {cfg.domain}\n\n"
               f"Single-commit snapshot of {rp.source or 'the generated site'}"
               + (f" at {rp.source_commit[:12]} ({rp.ref})" if rp.source_commit else "")
               + f", exported to {rp.target_full} on {stamp}.")
    # the push repository sits next to the work folders (the same disk the snapshot
    # was sized for), never inside one, and is removed whatever happens
    push_dir = tempfile.mkdtemp(prefix=".push-", dir=os.path.dirname(os.path.dirname(
        os.path.abspath(rp.workdir))))
    try:
        res.commit, res.tree = _commit_snapshot(runner, calls, rp, cfg, stamp, message,
                                                push_dir)
        return _send(runner, calls, rp, cfg, stamp, create_missing, res, url, push_dir)
    finally:
        _rmtree(push_dir, ignore_errors=True)      # git's objects are read-only


def _send(runner, calls, rp: RepoPlan, cfg: ExportConfig, stamp: str,
          create_missing: bool, res: RepoResult, url: str, push_dir: str) -> RepoResult:
    """Every network git call of one repository, run in ``push_dir`` (see
    :func:`_commit_snapshot`): the work folder's config (``url.*.insteadOf``, a
    credential helper, hooks) never applies to them."""
    env = _no_replace(_git_env(cfg, stamp))
    # does the target exist? (gh repo view; a missing one is created, private by default)
    view = _run_checked(runner, calls, ["gh", "repo", "view", rp.target_full, "--json",
                                        "name,isEmpty"], timeout=60)
    try:
        view_info = json.loads(view.text or "{}") if view.returncode == 0 else {}
    except ValueError:
        view_info = {}
    redirected = view.returncode == 0 and _is_rename_redirect(view_info, rp)
    if view.returncode != 0 or redirected:
        if not create_missing:
            res.skipped = (f"{rp.target_full} is a rename redirect to {view_info.get('name')}, not a repository"
                           if redirected else f"gh repo view failed: {view.err.strip()[:160]}")
            return res
        r = _run_checked(runner, calls, ["gh", "repo", "create", rp.target_full,
                                         f"--{cfg.visibility}", "--description",
                                         f"{rp.source or rp.target} exported for {cfg.domain}"],
                         timeout=120)
        if r.returncode != 0:
            res.skipped = f"gh repo create failed: {r.err.strip()[:160]}"
            return res
        res.action = "create"
    # EVERY branch, not just main: a repository whose content lives on master (or any
    # other branch) has no main and used to pass as empty — apply then pushed a new
    # main into it and reported 'update (empty repository)' on a repository gh had
    # just called non-empty. gh's own isEmpty answer counts as well.
    heads = _run_checked(runner, calls, ["git", "ls-remote", "--heads", url],
                         cwd=push_dir, env=env, timeout=120)
    if heads.returncode != 0:
        res.skipped = f"git ls-remote failed: {heads.err.strip()[:160]}"
        return res
    branches = [ln.split("\t", 1)[1].removeprefix("refs/heads/")
                for ln in heads.text.splitlines() if "\t" in ln]
    try:
        # a redirect's reply describes the OLD repository, not the one just created
        info = json.loads(view.text or "{}") if view.returncode == 0 and not redirected else {}
    except ValueError:
        info = {}
    if "main" in branches:
        # main exists: equal tree -> unchanged; else branch mode or refuse
        fetch = _run_checked(runner, calls, ["git", "fetch", "-q", url, "refs/heads/main"],
                             cwd=push_dir, env=env, timeout=600)
        remote_tree = ""
        if fetch.returncode == 0:
            remote_tree = _run_checked(runner, calls, ["git", "rev-parse", "FETCH_HEAD^{tree}"],
                                       cwd=push_dir, env=env).text.strip()
        if remote_tree and remote_tree == res.tree:
            res.action = "unchanged"
            res.branch = "main"
            return res
        if cfg.update != UPDATE_BRANCH:
            res.action = "refused: existing non-empty repository"
            res.skipped = ("main already holds a different tree; choose 'update via "
                           "branch' to push export/<stamp> instead")
            return res
        res.branch = f"export/{stamp}"
        res.action = "update via branch"
    elif branches or info.get("isEmpty") is False:
        # non-empty, but nothing on main: never a push into it
        holds = ", ".join(branches) if branches else "content gh reports as non-empty"
        if cfg.update != UPDATE_BRANCH:
            res.action = "refused: existing non-empty repository"
            res.skipped = (f"the repository has no main but holds {holds}; choose "
                           "'update via branch' to push export/<stamp> instead")
            return res
        res.branch = f"export/{stamp}"
        res.action = "update via branch"
    else:
        res.branch = "main"
        if res.action not in ("create",):
            res.action = "update (empty repository)"
    # every ref the remote holds right before the push, so the read-back below can tell
    # what the push changed. No answer: nothing is pushed
    before = _run_checked(runner, calls, ["git", "ls-remote", url],
                          cwd=push_dir, env=env, timeout=120)
    if before.returncode != 0:
        res.skipped = f"git ls-remote failed: {before.err.strip()[:160]}"
        return res
    # the SCANNED commit by its sha, never HEAD (see _commit_snapshot), and nothing
    # else: --no-follow-tags because the work folder's own config can turn on
    # push.followTags and a tag object made after the scan would ride along (its
    # message is never scanned); --no-verify because a pre-push hook there is not ours
    push = _run_checked(runner, calls, ["git", "push", "-q", "--no-follow-tags", "--no-verify",
                                        url, f"{res.commit}:refs/heads/{res.branch}"],
                        cwd=push_dir, env=env, timeout=1800)
    if push.returncode != 0:
        res.skipped = f"git push failed: {push.err.strip()[:200]}"
        return res
    # read every ref back: the result file names a commit, and it must be the one the
    # remote's branch now holds; and the push may have changed nothing else (no new
    # tag, no other branch). Anything else, or no answer, is reported as a failure,
    # never as a pushed repository
    back = _run_checked(runner, calls, ["git", "ls-remote", url],
                        cwd=push_dir, env=env, timeout=120)
    ref = f"refs/heads/{res.branch}"
    was, now = _ls_remote_refs(before.text), _ls_remote_refs(back.text)
    held = now.get(ref, "")
    if back.returncode != 0 or held != res.commit:
        res.skipped = (f"after the push, {res.branch} on the remote is "
                       f"{held or 'unreadable'}, not the scanned commit "
                       f"{res.commit}: the remote may hold content this export did not "
                       "scan, check it by hand")
        return res
    # the remote's HEAD may now name the new branch; any other ref must be untouched
    extra = sorted(r for r in set(was) | set(now)
                   if r != ref and was.get(r) != now.get(r)
                   and not (r == "HEAD" and now.get(r) == res.commit))
    if extra:
        shown = ", ".join(extra[:5]) + (" ..." if len(extra) > 5 else "")
        res.skipped = (f"after the push, the remote also changed {shown}, which this "
                       "export did not push: the remote may hold content this export did "
                       "not scan, check it by hand")
    return res


def _ls_remote_refs(text: str) -> dict[str, str]:
    """``git ls-remote`` output as {ref: sha}."""
    out: dict[str, str] = {}
    for ln in text.splitlines():
        sha, sep, name = ln.partition("\t")
        if sep:
            out[name.strip()] = sha.strip()
    return out


def apply(p: Plan, runner: Runner | None = None, *, progress=None) -> Result:
    """The write half: for every repository of the plan that is not blocked, create
    the target when missing (``gh repo create``, the plan's visibility), commit the
    snapshot and push it to ``main`` with a plain ``git push`` — never force, never
    delete. The site repository goes last. ``progress(RepoResult)`` is called after
    each repository. The result file lists every repository, its URL, commit and
    what was skipped, so a run can be audited and re-run (a re-run reports
    ``unchanged`` for what already matches)."""
    runner = runner or SubprocessRunner()
    cfg = p.config
    stamp = p.stamp
    calls: list[list[str]] = []
    results: list[RepoResult] = []
    # No author in the config means git's own identity of the person running this.
    # Asked ONCE, up front: without it every commit would fail AFTER `gh repo create`
    # had already made the empty repositories.
    if not ((cfg.author_name or "").strip() and (cfg.author_email or "").strip()):
        ident = _run_checked(runner, calls, ["git", "var", "GIT_AUTHOR_IDENT"],
                             cwd=p.out_dir, env=_git_env(cfg, stamp), timeout=60)
        if ident.returncode != 0:
            why = ("no git identity for the snapshot commits: set git config user.name "
                   "and user.email, or author_name / author_email in the export config "
                   f"({ident.err.strip().splitlines()[0] if ident.err.strip() else 'git var GIT_AUTHOR_IDENT failed'})")
            results = [RepoResult(target=rp.target_full,
                                  url=f"{cfg.remote_base}{rp.target_full}.git",
                                  action=rp.action, skipped=why) for rp in [*p.repos, p.site]]
            result = Result(stamp=stamp, repos=results, calls=calls)
            path = os.path.join(p.out_dir, f"org-export-result-{stamp}.json")
            with open(path, "w", encoding="utf-8") as fh:
                json.dump(result.to_dict(), fh, indent=2)
            result.result_path = path
            return result
    for rp in [*p.repos, p.site]:
        if not rp.workdir and not rp.blocked:
            rp.action = "missing source"
        try:
            res = _push_one(runner, calls, rp, cfg, stamp, create_missing=True)
        except RuntimeError as exc:
            res = RepoResult(target=rp.target_full,
                             url=f"{cfg.remote_base}{rp.target_full}.git",
                             action=rp.action, skipped=str(exc))
        results.append(res)
        if progress:
            progress(res)
    result = Result(stamp=stamp, repos=results, calls=calls)
    path = os.path.join(p.out_dir, f"org-export-result-{stamp}.json")
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(result.to_dict(), fh, indent=2)
    result.result_path = path
    return result


# ── the text both faces show ───────────────────────────────────────────────────────
def plan_lines(p: Plan) -> list[str]:
    """The plan as text — the ONE rendering the GUI step, the TUI step and the CLI
    print (parity-pinned by test)."""
    cfg = p.config
    author = (f"{cfg.author_name.strip()} <{cfg.author_email.strip()}> (from the config)"
              if (cfg.author_name or "").strip() and (cfg.author_email or "").strip()
              else "your own git identity (git config user.name / user.email)")
    out = [f"Export for {cfg.domain} -> GitHub org {cfg.org} (brand {cfg.effective_brand}, "
           f"{cfg.visibility}, existing repositories: "
           f"{'update via export/<stamp> branch' if cfg.update == UPDATE_BRANCH else 'refused unless unchanged'})",
           f"Plan files: {p.out_dir}",
           f"Snapshot commits authored as: {author}", ""]
    rows = [("SOURCE", "TARGET", "ACTION", "KIND", "FILES", "REWRITTEN", "EXCLUDED")]
    for r in [*p.repos, p.site]:
        rows.append((r.source or "(generated)", r.target_full, r.action, r.kind,
                     str(r.files), str(len(r.rewrites)), str(len(r.excluded))))
    widths = [max(len(row[i]) for row in rows) for i in range(len(rows[0]))]
    for row in rows:
        out.append("  ".join(c.ljust(w) for c, w in zip(row, widths)).rstrip())
    blocked = p.blocked
    if blocked:
        out += ["", "BLOCKED (nothing is exported for these until fixed):"]
        for r in blocked:
            out.append(f"  {r.source}: {r.action}")
            for b in r.banned:
                out.append(f"    {b}")
            for n in r.notes:
                out.append(f"    {n}")
    noted = [r for r in [*p.repos, p.site] if r.notes and not r.blocked]
    if noted:
        out += ["", "Per-repository notes:"]
        for r in noted:
            out += [f"  {r.source or '(generated)'}: {n}" for n in r.notes]
    # what is snapshotted: the ref and commit per repository (the default branch of
    # each checkout, never the branch that happens to be checked out)
    snaps = [r for r in p.repos if r.source_commit]
    if snaps:
        out += ["", "Snapshots (the default branch of each checkout, at this commit):"]
        out += [f"  {r.source}: {r.ref} @ {r.source_commit[:12]}" for r in snaps]
    out += ["", "Renamed (exact tokens, idempotent):"]
    out += [f"  {rule}" for rule in p.rename_rules]
    out += ["", "Deliberately NOT renamed (extend the rename map to change this):"]
    out += [f"  {n}" for n in p.not_renamed]
    if p.notes:
        out += ["", "Notes:"] + [f"  {n}" for n in p.notes]
    out += ["", "Nothing has been created or pushed. Apply needs the typed org name "
            "(GUI/TUI) or --apply (CLI)."]
    return out


def result_lines(res: Result) -> list[str]:
    out = [f"Export run {res.stamp}: {len(res.repos) - len(res.failures)} done, "
           f"{len(res.failures)} skipped"]
    for r in res.repos:
        if r.skipped:
            out.append(f"  SKIPPED {r.target}: {r.skipped}")
        else:
            out.append(f"  {r.action:<28} {r.target}  {r.branch}  {r.commit[:12]}  {r.url}")
    if res.result_path:
        out.append(f"Result file: {res.result_path}")
    return out


#: A word PowerShell hands a program exactly as written (no quote, $, `, ;, comma,
#: brace, paren or @ for it to read as code).
#: PowerShell ends a single-quoted string at ANY of these, not only the ASCII one, so
#: each is doubled inside one: a value with a typographic apostrophe (a folder
#: named "Alex’ projects", or a brand read from a config someone sent) could
#: otherwise close the quote and run what followed as a command.
_PS_QUOTE = re.compile("(['\u2018\u2019\u201a\u201b])")
_PS_BARE = re.compile(r"[A-Za-z0-9_./\\:=+-]+")


def _terminal_line(argv: list[str], osname: str | None = None) -> str:
    """``argv`` as one line a person pastes into a terminal. On native Windows that is
    PowerShell (the Windows Terminal's and the Start menu's shell): POSIX quoting put
    every path with a backslash in single quotes, and a quoted first word is a string
    expression there, not a command. So a word PowerShell would read as code goes in
    its single quotes ('' for a quote inside) and the line starts with the call
    operator, which runs a quoted program path."""
    if (osname or os.name) != "nt":
        return " ".join(shlex.quote(a) for a in argv)
    return "& " + " ".join(a if _PS_BARE.fullmatch(a) else "'" + _PS_QUOTE.sub(r"\1\1", a) + "'"
                           for a in argv)


def _line_dir(path: str, osname: str | None = None) -> str:
    """A folder as the terminal line hands it over. On native Windows its trailing
    separators go: Windows PowerShell 5.1 wraps a word with a space in double quotes
    for the program, so 'C:\\My Exports\\' reached it as "C:\\My Exports\\" and that
    last backslash escaped the closing quote, which swallowed every word after it
    (--apply included) into an illegal folder name. A root keeps its separator:
    'C:\\' is the drive's root and 'C:' is not, and a share is named by
    '\\\\server\\share' alone. Elsewhere the folder is handed over as typed."""
    if (osname or os.name) != "nt":
        return path
    drive, rest = ntpath.splitdrive(path)
    tail = rest.rstrip("\\/")
    if tail or not rest:
        return drive + tail
    if drive[:1] in ("\\", "/"):        # a share's root: \\server\share
        return drive
    return drive + rest[0]               # C:\ or \ : the root itself


def cli_command(cfg: ExportConfig, verb: str = "PLAN", config_path: str = "",
                rename_map_path: str = "", osname: str | None = None) -> str:
    """The exact terminal command for this export (what the GUI and TUI hand over):
    :func:`config_from_args` of its parse is ``cfg`` again, which a test pins.

    ``config_path`` is the file the candidate came from — a saved-mesh record, an
    image config or a generic export config — and is ALWAYS handed over as
    ``--config FILE --domain D``: the domain's selected services, a file's
    ``skip_repos`` and the rest live only there, so a line spelling just
    ``--domain D --org O`` planned a smaller repository set than the step did
    (and, with ``--apply``, exported it, exit 0, no warning). Every picker the
    face lets a person change over the file (source folder, visibility, existing
    repositories, plan folder, brand, remote base) is then emitted as a flag ONLY
    where it differs from what the file alone would give, so the line stays short
    for the ordinary case and exact for every other. On native Windows the line is
    PowerShell's (:func:`_terminal_line`), and a folder there loses its trailing
    separators (:func:`_line_dir`): the same folder, spelled so Windows PowerShell 5.1
    cannot run it into the next word."""
    argv = [*_studio_cli(osname), "--org-export", verb]
    base: ExportConfig | None = None
    if config_path:
        # --domain picks the row when the file carries several; harmless otherwise
        argv += ["--config", config_path, "--domain", cfg.domain]
        try:
            base = load_config(config_path, generator_dir=cfg.generator_dir, domain=cfg.domain)
        except (OSError, ValueError):
            base = None                       # unreadable now: spell every value out
    else:
        argv += ["--domain", cfg.domain, "--org", cfg.org]
    if base is None:
        base = ExportConfig(domain=cfg.domain, org=cfg.org, generator_dir=cfg.generator_dir)
    if (cfg.source_dir or "") != (base.source_dir or "") or cfg.source_mode != base.source_mode:
        if cfg.source_dir:
            argv += ["--source-dir", _line_dir(cfg.source_dir, osname),
                     "--source-mode", cfg.source_mode]
        else:
            argv += ["--source-mode", cfg.source_mode]   # clone: the file's folder is dropped
    if rename_map_path:
        argv += ["--rename-map", rename_map_path]
    if cfg.out_dir and cfg.out_dir != base.out_dir:
        argv += ["--out", _line_dir(cfg.out_dir, osname)]
    if cfg.visibility != base.visibility:
        argv += ["--visibility", cfg.visibility]
    if cfg.update != base.update:
        argv += ["--update", cfg.update]
    if cfg.brand and cfg.brand != base.brand:
        argv += ["--brand", cfg.brand]
    if cfg.remote_base != base.remote_base:
        argv += ["--remote-base", cfg.remote_base]
    if verb == "APPLY":
        argv += ["--apply"]
    return _terminal_line(argv, osname)


# ── the CLI ────────────────────────────────────────────────────────────────────────
def add_cli_arguments(ap) -> None:
    """The ``--org-export`` family on the Studio's argparse parser (Qt-free)."""
    ap.add_argument("--org-export", choices=["PLAN", "APPLY"], default=None,
                    help="headless: export a domain's repositories to a GitHub org. "
                         "PLAN snapshots and writes the plan under --out (touches no "
                         "repository); APPLY creates/pushes and REFUSES without --apply.")
    ap.add_argument("--domain", default="",
                    help="with --org-export: the domain (or which row of --config)")
    ap.add_argument("--org", default="",
                    help="with --org-export: the GitHub organisation slug")
    ap.add_argument("--rename-map", metavar="FILE", default="",
                    help="with --org-export: extra rename rules merged over the defaults")
    ap.add_argument("--out", metavar="DIR", default="",
                    help="with --org-export: where the plan, work trees and result go "
                         "(default <generator>/out/org-export/<domain>)")
    ap.add_argument("--apply", action="store_true",
                    help="with --org-export APPLY: the required explicit confirmation")
    ap.add_argument("--visibility", choices=list(VISIBILITY_CHOICES), default=None,
                    help="with --org-export: visibility of repositories the export "
                         "CREATES (default private)")
    ap.add_argument("--update-via-branch", action="store_true",
                    help="with --org-export: push an existing non-empty repository to "
                         "export/<stamp> instead of refusing it")
    # the explicit spelling of the same choice, so a terminal line can say 'refuse'
    # over a config file that says 'branch' (the store_true flag cannot)
    ap.add_argument("--update", choices=list(UPDATE_CHOICES), default=None,
                    help="with --org-export: what to do with an existing non-empty "
                         "repository: refuse (default) or branch (= --update-via-branch)")
    ap.add_argument("--source-dir", default="",
                    help="with --org-export: the folder holding the hugmesh-* checkouts")
    ap.add_argument("--source-mode", choices=["existing", "clone"], default=None,
                    help="with --org-export: existing (--source-dir) or clone (.stack-src)")
    ap.add_argument("--brand", default="",
                    help="with --org-export: the brand prefix (default: from the org)")
    ap.add_argument("--remote-base", default="",
                    help="with --org-export: the git remote prefix (default "
                         "https://github.com/; a file:// path for an offline rehearsal)")
    ap.add_argument("--no-probe", action="store_true",
                    help="with --org-export PLAN: do not ask gh whether targets exist")


def config_from_args(args, generator_dir: str) -> ExportConfig:
    """The :class:`ExportConfig` a parsed ``--org-export`` command line describes:
    the file (``--config``, any of the three shapes) or ``--domain``/``--org``, then
    every flag over it. Kept apart from :func:`run_cli` so a test can prove that
    :func:`cli_command`'s line parses back to the very config the face planned,
    without running git. Raises ValueError on bad input (the CLI prints it, exit 2)."""
    if args.config:
        cfg = load_config(args.config, generator_dir=generator_dir,
                          domain=args.domain, org=args.org)
    else:
        if not (args.domain and args.org):
            raise ValueError("--org-export needs --config FILE, or --domain and --org")
        cfg = ExportConfig(domain=args.domain, org=args.org, generator_dir=generator_dir)
    if args.rename_map:
        cfg.rename_map = merge_rename_maps(cfg.rename_map or {},
                                           load_rename_map(args.rename_map))
    if args.out:
        cfg.out_dir = args.out
    if args.visibility:
        cfg.visibility = args.visibility
    if getattr(args, "update", None):
        cfg.update = args.update
    if args.update_via_branch:
        cfg.update = UPDATE_BRANCH
    if args.source_dir:
        cfg.source_dir = args.source_dir
        cfg.source_mode = args.source_mode or "existing"
    elif args.source_mode:
        cfg.source_mode = args.source_mode
        if args.source_mode == "clone":
            cfg.source_dir = ""           # clone reads .stack-src; a file's folder is moot
    if args.brand:
        cfg.brand = args.brand
    if args.remote_base:
        cfg.remote_base = args.remote_base
    if not cfg.generator_dir:
        cfg.generator_dir = generator_dir
    return cfg


def run_cli(args, generator_dir: str, out=print, err=None) -> int:
    """``--org-export PLAN|APPLY``. Exit 0 on a clean plan / apply, 1 when the plan
    is blocked or a repository was skipped, 2 on bad input."""
    import sys
    err = err or (lambda m: print(m, file=sys.stderr))
    try:
        cfg = config_from_args(args, generator_dir)
        problems = cfg.problems()
        if problems:
            for pr in problems:
                err(f"error: {pr}")
            return 2
        runner = SubprocessRunner()
        p = plan(cfg, runner, probe=not args.no_probe, progress=err)
    except (ValueError, OSError, RuntimeError) as exc:
        err(f"error: {exc}")
        return 2
    for line in plan_lines(p):
        out(line)
    if args.org_export == "PLAN":
        return 1 if p.blocked else 0
    if not args.apply:
        err("error: --org-export APPLY refused: pass --apply to confirm (the plan "
            "above is what it would do)")
        return 2
    if p.blocked:
        err("error: the plan is blocked; nothing is applied until every repository "
            "above is clean")
        return 1
    res = apply(p, runner, progress=lambda r: out(
        f"  {r.action:<28} {r.target}" + (f"  SKIPPED: {r.skipped}" if r.skipped else "")))
    for line in result_lines(res):
        out(line)
    return 1 if res.failures else 0
