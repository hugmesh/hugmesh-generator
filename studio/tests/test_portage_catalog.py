"""portage_catalog: version ordering, indexing a md5-cache tree, search, status, the
refetch contract (a failed sync keeps the old index)."""
import os

import pytest

from hugmesh_studio.core import portage_catalog as pc


def _entry(tree, cat, pf, **kv):
    d = os.path.join(tree, "metadata", "md5-cache", cat)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, pf), "w") as fh:
        for k, v in kv.items():
            fh.write(f"{k}={v}\n")


@pytest.fixture()
def tree(tmp_path):
    t = str(tmp_path / "gentoo")
    _entry(t, "www-client", "lynx-2.9.0", DESCRIPTION="Text browser", KEYWORDS="amd64 ~arm64", IUSE="ssl +nls", SLOT="0")
    _entry(t, "www-client", "lynx-2.9.2", DESCRIPTION="Text web browser", KEYWORDS="amd64 arm64", IUSE="ssl +nls idn", SLOT="0")
    _entry(t, "www-client", "firefox-bin-162.0.1", DESCRIPTION="Firefox binary", KEYWORDS="-* amd64 ~arm64")
    _entry(t, "x11-terms", "xterm-390-r1", DESCRIPTION="Terminal emulator", KEYWORDS="amd64 arm64")
    _entry(t, "dev-libs", "libfoo-bar-1.0_rc1", DESCRIPTION="rc build", KEYWORDS="~amd64")
    _entry(t, "dev-libs", "libfoo-bar-1.0", DESCRIPTION="release", KEYWORDS="amd64")
    return t


def test_version_key_orders_gentoo_versions():
    v = pc.version_key
    assert v("2.9.2") > v("2.9.0") > v("2.8.10")
    assert v("1.0") > v("1.0_rc1") > v("1.0_beta2") > v("1.0_alpha1")
    assert v("1.0_p1") > v("1.0")
    assert v("1.0-r2") > v("1.0-r1") > v("1.0")
    assert v("1.0b") > v("1.0a")


def test_split_pf():
    assert pc.split_pf("lynx-2.9.2") == ("lynx", "2.9.2")
    assert pc.split_pf("xterm-390-r1") == ("xterm", "390-r1")
    assert pc.split_pf("libfoo-bar-1.0_rc1") == ("libfoo-bar", "1.0_rc1")
    assert pc.split_pf("firefox-bin-162.0.1") == ("firefox-bin", "162.0.1")


def test_build_index_picks_newest_and_unions_keywords(tree, tmp_path):
    db = str(tmp_path / "i.sqlite")
    assert pc.build_index(tree, db) == 4
    lynx = pc.info("www-client/lynx", arch="arm64", db=db)
    assert lynx["latest"] == "2.9.2" and lynx["versions"] == 2
    assert lynx["description"] == "Text web browser"
    assert lynx["arch_status"] == "stable"
    assert pc.info("dev-libs/libfoo-bar", db=db)["latest"] == "1.0"
    assert pc.info("www-client/firefox-bin", arch="arm64", db=db)["arch_status"] == "testing"
    assert pc.info("www-client/firefox-bin", arch="riscv", db=db)["arch_status"] == "masked"


def test_search_and_categories(tree, tmp_path):
    db = str(tmp_path / "i.sqlite")
    pc.build_index(tree, db)
    assert [r["cp"] for r in pc.search("browser", db=db)] == ["www-client/lynx"]
    assert [r["cp"] for r in pc.search("term", category="x11-terms", db=db)] == ["x11-terms/xterm"]
    assert {c for c, _ in pc.categories(db)} == {"www-client", "x11-terms", "dev-libs"}
    assert pc.search("lynx", db=db)[0]["name"] == "lynx"          # exact name first
    assert pc.search("zzz-nothing", db=db) == []


def test_use_flags_and_arch_status():
    assert pc.use_flags("ssl +nls -x") == [("ssl", False), ("nls", True), ("x", False)]
    assert pc.arch_status("amd64 ~arm64 -riscv", "amd64") == "stable"
    assert pc.arch_status("-* amd64", "arm64") == "masked"
    assert pc.arch_status("amd64", "arm64") == "none"


def test_status_absent_and_stale(tree, tmp_path):
    db = str(tmp_path / "i.sqlite")
    assert pc.status(db)["present"] is False
    pc.build_index(tree, db)
    st = pc.status(db)
    assert st["present"] and st["count"] == 4 and not st["stale"]
    assert pc.status(db, now=st["indexed_at"] + pc.STALE_AFTER_S + 5)["stale"] is True


def test_build_index_without_a_synced_tree_names_the_fix(tmp_path):
    with pytest.raises(FileNotFoundError, match="run the sync first"):
        pc.build_index(str(tmp_path / "empty"), str(tmp_path / "i.sqlite"))


def test_sync_argv_runs_emerge_sync_in_the_builder_image():
    argv = pc.sync_argv("/t", engine="docker")
    assert argv[:3] == ["docker", "run", "--rm"] and argv[-3:] == ["emerge", "--sync", "gentoo"]
    assert "/t:/var/db/repos/gentoo" in argv


def test_refetch_keeps_old_index_when_sync_fails(tree, tmp_path, monkeypatch):
    monkeypatch.setattr(pc, "catalog_dir", lambda: str(tmp_path / "cat"))
    os.makedirs(str(tmp_path / "cat"))
    pc.build_index(tree, pc.index_path())
    with pytest.raises(RuntimeError, match="previous catalog was kept"):
        pc.refetch(argv_runner=lambda argv: (2, ["!!! sync failed"]), engine="docker")
    assert pc.status()["count"] == 4


def test_refetch_reindexes_after_a_good_sync(tree, tmp_path, monkeypatch):
    monkeypatch.setattr(pc, "catalog_dir", lambda: str(tmp_path / "cat"))
    os.makedirs(str(tmp_path / "cat"))
    seen = []

    def runner(argv):
        # the "sync" lands the tree where the real one would
        import shutil
        shutil.copytree(tree, pc.tree_dir(), dirs_exist_ok=True)
        return 0, [">>> Syncing repository 'gentoo'"]

    assert pc.refetch(seen.append, argv_runner=runner, engine="docker") == 4
    assert seen[-1] == "==> Catalog: 4 packages indexed"
