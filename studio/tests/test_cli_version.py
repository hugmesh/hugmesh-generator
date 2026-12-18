"""``--version`` prints the Studio's version and exits 0 without starting anything."""
import subprocess
import sys
import os

from hugmesh_studio import __version__

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def test_version_flag_prints_the_package_version():
    r = subprocess.run([sys.executable, "-m", "hugmesh_studio", "--version"], cwd=ROOT,
                       capture_output=True, text=True, timeout=60)
    assert r.returncode == 0, r.stderr
    assert r.stdout.strip() == f"hugmesh-studio {__version__}"
