"""mesh_domain: the one fallback for a mesh's domain (decision 30, #347)."""
import pytest

from hugmesh_studio.core import mesh_domain as md
from hugmesh_studio.core.local_mesh_bootstrap import LocalMeshBootstrapConfig


def test_test_brand_and_no_brand_keep_the_test_default():
    assert md.default_domain_for("") == "hugmesh.net"
    assert md.default_domain_for("hugmesh") == "hugmesh.net"
    assert md.default_domain_for(" HugMesh ") == "hugmesh.net"


def test_any_other_brand_gets_its_own_name_never_hugmesh():
    assert md.default_domain_for("acme") == "acme.net"
    assert "hugmesh" not in md.default_domain_for("acme")


def test_typed_or_recorded_wins_over_the_default():
    assert md.resolve(typed="x.org", brand="acme") == "x.org"
    assert md.resolve(recorded="y.org", brand="acme") == "y.org"
    assert md.resolve(typed="y.org", recorded="y.org", brand="acme") == "y.org"


def test_typed_and_recorded_that_differ_are_refused():
    with pytest.raises(ValueError, match="change the record or the flag"):
        md.resolve(typed="x.org", recorded="y.org", brand="acme")


def test_the_bootstrap_config_uses_the_brand_derived_default():
    assert LocalMeshBootstrapConfig().resolved_domain() == "hugmesh.net"
    assert LocalMeshBootstrapConfig(brand="acme").resolved_domain() == "acme.net"
    assert LocalMeshBootstrapConfig(brand="acme", cluster_domain="x.org").resolved_domain() == "x.org"


def test_java_libs_defaults_to_packages_and_reaches_the_make_environment():
    from hugmesh_studio.core.local_mesh_bootstrap import LocalMeshBootstrapConfig
    from hugmesh_studio.core.local_stack_node import LocalStackNode
    assert LocalMeshBootstrapConfig().java_libs == "packages"
    assert LocalMeshBootstrapConfig(java_libs="source").to_dict()["java_libs"] == "source"
    import inspect
    assert inspect.signature(LocalStackNode.__init__).parameters["java_libs"].default == "packages"


def test_tui_command_carries_java_libs_only_when_source():
    from hugmesh_studio.core.local_mesh_domains import LocalMeshDomains
    from hugmesh_studio.tui.localmesh import bootstrap_command
    md = LocalMeshDomains()
    assert "--java-libs" not in bootstrap_command(md, False)
    assert bootstrap_command(md, False, java_libs="source")[-2:] == ["--java-libs", "source"]


def test_cli_refuses_a_bad_java_libs_value():
    import pytest
    from hugmesh_studio.core import local_mesh_bootstrap as b
    with pytest.raises(SystemExit) as e:
        b.main(["plan", "--java-libs", "nope"])
    assert e.value.code == 2


def test_gui_checkbox_drives_java_libs(tmp_path, monkeypatch):
    import os, types
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    from PySide6 import QtWidgets
    QtWidgets.QApplication.instance() or QtWidgets.QApplication([])
    from hugmesh_studio.gui.pages.localmesh import LocalMeshPage
    page = LocalMeshPage(types.SimpleNamespace(
        generator_dir=os.path.dirname(os.getcwd()), localmesh_selected=True))
    page.mount_brand()
    box = page.java_libs_source
    assert not box.isChecked()
    assert page.collect_bootstrap().java_libs == "packages"
    box.setChecked(True)
    assert page.collect_bootstrap().java_libs == "source"
