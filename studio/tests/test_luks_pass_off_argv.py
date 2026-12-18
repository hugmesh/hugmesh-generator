"""The unattended LUKS passphrase never rides the build's process argv (#899).

#860 moved the Login Password off argv (tests/test_local_pass_off_argv.py) and left
``--luks-pass PASS`` with the same exposure: /proc/<pid>/cmdline, world-readable, for
the whole build, and ``docker inspect`` for the container's lifetime. Now
BuildDriver.run()/iter_run() stage it to a private 0600 file and pass
``--luks-pass-file PATH``; every builder reads it with
scripts/_passhash-lib.sh ph_read_pass_file.

The native test spawns a REAL process (a stand-in builder in a throwaway generator
dir, no elevation: the host is root-shaped) and reads that process's own /proc
cmdline. No assertion message ever includes the passphrase.
"""
from __future__ import annotations

import os
import stat
import sys

import pytest

from hugmesh_studio.core import build_driver as bd
from hugmesh_studio.core.build_driver import BuildDriver
from hugmesh_studio.core.config import ImageConfig
from hugmesh_studio.core.platform_info import HostInfo

THROWAWAY = "throwaway-luks-pw-3K"
LOGIN = "throwaway-login-pw-8M"
ROOT_HOST = HostInfo(os="linux", is_gentoo=True, has_docker=True, has_bash=True,
                     has_kvm=False, is_root=True, builder_image="hugmesh-builder")

linux_only = pytest.mark.skipif(not sys.platform.startswith("linux"),
                                reason="reads /proc/<pid>/cmdline")

# Stand-in builder: records its own argv (from /proc, i.e. what `ps` shows), the
# passphrase file's mode and a copy of its content into $PROBE_DIR, then exits 0.
FAKE_BUILDER = r"""#!/usr/bin/env bash
out="${PROBE_DIR:?}"
cp /proc/$$/cmdline "${out}/cmdline"
cp /proc/${PPID}/cmdline "${out}/parent-cmdline" 2>/dev/null || true
cat /proc/$$/environ > "${out}/environ" 2>/dev/null || true
f=""
while [ $# -gt 0 ]; do
    case "$1" in --luks-pass-file) f="$2"; shift 2 ;; *) shift ;; esac
done
[ -n "${f}" ] || { echo "no --luks-pass-file" > "${out}/err"; exit 3; }
stat -c '%a' "${f}" > "${out}/mode"
stat -c '%a' "$(dirname "${f}")" > "${out}/dirmode"
cp "${f}" "${out}/content"
echo "${f}" > "${out}/path"
echo "fake build done"
"""


def _cfg(**kw) -> ImageConfig:
    base = dict(mode="standalone", role="standalone-thick", platform="x86",
                local_user="alex", local_pass=LOGIN, encrypt_root=True,
                luks_pass=THROWAWAY)
    base.update(kw)
    return ImageConfig(**base)


def _gen_dir(tmp_path, cfg: ImageConfig, body: str = FAKE_BUILDER) -> str:
    gen = tmp_path / "gen"
    gen.mkdir()
    script = gen / cfg.builder_script
    script.write_text(body)
    script.chmod(0o755)
    return str(gen)


@linux_only
@pytest.mark.parametrize("cfg_kw", [
    dict(),
    dict(mode="mesh", role="laptop"),
    dict(mode="cloud", role="rpi5-desktop", platform="rpi5"),
])
def test_native_build_argv_never_carries_the_passphrase(tmp_path, monkeypatch, cfg_kw):
    cfg = _cfg(**cfg_kw)
    args = cfg.to_cli_args()
    assert ("--luks-pass", THROWAWAY) in zip(args, args[1:])
    probe = tmp_path / "probe"
    probe.mkdir()
    monkeypatch.setenv("PROBE_DIR", str(probe))
    monkeypatch.setenv("TMPDIR", str(tmp_path / "t"))
    (tmp_path / "t").mkdir()
    drv = BuildDriver(_gen_dir(tmp_path, cfg), ROOT_HOST, workdir=str(tmp_path / "out"))
    spawned: list[list[str]] = []
    real_spawn = drv._spawn

    def spy(cmd, backend):
        spawned.append(list(cmd))
        return real_spawn(cmd, backend)
    monkeypatch.setattr(drv, "_spawn", spy)
    lines: list[str] = []
    rc = drv.run(cfg, backend="native", on_line=lines.append)
    assert rc == 0, ("stand-in builder failed: " + (probe / "err").read_text()
                     if (probe / "err").exists() else f"rc={rc}")
    secret = THROWAWAY.encode()
    assert spawned and not any(THROWAWAY in a for a in spawned[0]), \
        "the spawned argv carries the LUKS passphrase"
    assert "--luks-pass-file" in spawned[0] and "--luks-pass" not in spawned[0]
    # the login password still rides its own file alongside
    assert "--local-pass-file" in spawned[0] and not any(LOGIN in a for a in spawned[0])
    assert secret not in (probe / "cmdline").read_bytes(), "/proc/<pid>/cmdline carries it"
    assert secret not in (probe / "parent-cmdline").read_bytes()
    assert secret not in (probe / "environ").read_bytes(), "/proc/<pid>/environ carries it"
    assert not any(THROWAWAY in ln for ln in lines), "the build log carries it"
    assert (probe / "content").read_bytes() == secret, "builder read a different passphrase"
    assert (probe / "mode").read_text().strip() == "600"
    assert (probe / "dirmode").read_text().strip() == "700"
    staged = (probe / "path").read_text().strip()
    assert not os.path.exists(staged) and not os.path.exists(os.path.dirname(staged)), \
        "the staged passphrase file outlived the run"
    assert not str(staged).startswith(str(tmp_path / "out")), "staged under the build workdir"


@linux_only
def test_iter_run_stages_and_removes_the_file_too(tmp_path, monkeypatch):
    cfg = _cfg()
    probe = tmp_path / "probe"
    probe.mkdir()
    monkeypatch.setenv("PROBE_DIR", str(probe))
    drv = BuildDriver(_gen_dir(tmp_path, cfg), ROOT_HOST, workdir=str(tmp_path / "out"))
    lines = list(drv.iter_run(cfg, backend="native"))
    assert "fake build done" in lines
    assert (probe / "content").read_bytes() == THROWAWAY.encode()
    assert THROWAWAY.encode() not in (probe / "cmdline").read_bytes()
    assert not os.path.exists((probe / "path").read_text().strip())


@linux_only
def test_failed_build_still_removes_the_passphrase_file(tmp_path, monkeypatch):
    cfg = _cfg()
    body = ('#!/usr/bin/env bash\nwhile [ $# -gt 0 ]; do [ "$1" = --luks-pass-file ] '
            '&& echo "$2" > "$PROBE_DIR/path"; shift; done\nexit 7\n')
    probe = tmp_path / "probe"
    probe.mkdir()
    monkeypatch.setenv("PROBE_DIR", str(probe))
    drv = BuildDriver(_gen_dir(tmp_path, cfg, body), ROOT_HOST, workdir=str(tmp_path / "out"))
    assert drv.run(cfg, backend="native") == 7
    staged = (probe / "path").read_text().strip()
    assert staged and not os.path.exists(staged)


def test_no_passphrase_stages_nothing(tmp_path):
    cfg = _cfg(luks_pass="")
    drv = BuildDriver(str(tmp_path), ROOT_HOST, workdir=str(tmp_path / "out"))
    cleanup = drv._stage_luks_pass(cfg)
    assert getattr(drv, "_luks_pass_file", None) is None
    cleanup()
    assert "--luks-pass-file" not in drv.command(cfg, "native")


def test_docker_argv_mounts_the_file_and_never_carries_the_passphrase(tmp_path):
    cfg = _cfg()
    drv = BuildDriver(str(tmp_path), ROOT_HOST, workdir=str(tmp_path / "out"))
    cleanup = drv._stage_luks_pass(cfg)
    try:
        staged = drv._luks_pass_file
        assert stat.S_IMODE(os.stat(staged).st_mode) == 0o600
        cmd = drv.command(cfg, "docker")
        assert not any(THROWAWAY in a for a in cmd), \
            "docker run argv (docker inspect) carries the LUKS passphrase"
        assert f"{staged}:{bd.DOCKER_LUKS_PASS_PATH}:ro" in cmd
        assert f"--luks-pass-file {bd.DOCKER_LUKS_PASS_PATH}" in cmd[-1]
    finally:
        cleanup()
    assert not os.path.exists(staged)


def test_the_preview_command_still_shows_the_plain_flag(tmp_path):
    """Nothing is staged outside a run, so the preview / --print-cmd channel keeps
    ``--luks-pass PASS`` exactly as ImageConfig emits it."""
    cfg = _cfg()
    drv = BuildDriver(str(tmp_path), ROOT_HOST, workdir=str(tmp_path / "out"))
    cmd = drv.command(cfg, "native")
    assert ("--luks-pass", THROWAWAY) in zip(cmd, cmd[1:])


def test_swap_only_touches_the_structured_pair():
    argv = ["--role", "x", "--luks-pass", THROWAWAY, "--y", THROWAWAY]
    out = bd._swap_luks_pass(argv, THROWAWAY, "/p")
    assert out == ["--role", "x", "--luks-pass-file", "/p", "--y", THROWAWAY]
    assert bd._swap_luks_pass(["--a"], THROWAWAY, "/p") == ["--a"]
