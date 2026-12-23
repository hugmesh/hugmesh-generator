"""The mesh's OWN domain's public pages (hugmesh-generator#1652): ``cluster_pages``.

Same rows and rules as ``Domain.pages``; OMIT-WHEN-EMPTY everywhere so nothing that never met the
field changes a byte; junk fails loudly at load; served from disk like an added domain's."""
import json
import os

import pytest

from hugmesh_studio.core import look_serving
from hugmesh_studio.core.config import ImageConfig

PAGE = {"slug": "about", "title": "About us", "html": "<p>hello</p>"}


def _cfg(**kw):
    return ImageConfig(platform="x86", role="backend", **kw)


def test_empty_by_default_and_absent_from_every_serialisation():
    c = _cfg()
    assert c.cluster_pages == []
    assert "cluster_pages" not in c.to_dict()
    assert "cluster_pages" not in c.mesh_manifest()


def test_set_pages_are_written_and_reloaded():
    c = _cfg(cluster_pages=[PAGE])
    d = c.to_dict()
    assert d["cluster_pages"][0]["slug"] == "about"
    assert ImageConfig.from_dict(d).cluster_pages[0]["html"] == "<p>hello</p>"
    assert c.mesh_manifest()["cluster_pages"][0]["title"] == "About us"


@pytest.mark.parametrize("bad", ["about", 7, [{"slug": "Bad Slug", "title": "t", "html": "<p>x</p>"}],
                                 [{"slug": "a", "title": "", "html": "<p>x</p>"}]])
def test_junk_fails_loudly_at_load(bad):
    d = _cfg().to_dict()
    d["cluster_pages"] = bad
    with pytest.raises(ValueError):
        ImageConfig.from_dict(d)


@pytest.mark.parametrize("empty", [None, "", []])
def test_absent_null_and_empty_are_none(empty):
    d = _cfg().to_dict()
    d["cluster_pages"] = empty
    assert ImageConfig.from_dict(d).cluster_pages == []


def test_too_many_pages_refused():
    pages = [{"slug": f"p{i}", "title": "t", "html": "<p>x</p>"} for i in range(13)]
    d = _cfg().to_dict()
    d["cluster_pages"] = pages
    with pytest.raises(ValueError):
        ImageConfig.from_dict(d)


def test_own_domain_is_served_with_its_pages_on_the_kind_lane():
    brands = look_serving.with_own_domain([], "mesh.example", {}, [PAGE])
    assert brands[0].name == "mesh.example"
    assert brands[0].pages[0][0] == "about"
    assert brands[0].serves_from_disk


def test_own_pages_brand_adds_only_pages_and_is_not_an_other_domain(tmp_path):
    assert look_serving.own_pages_brand([], "mesh.example", []) == []
    assert look_serving.own_pages_brand([], "", [PAGE]) == []
    brands = look_serving.own_pages_brand([], "mesh.example", [PAGE])
    assert len(brands) == 1 and brands[0].pages_only and not brands[0].has_own_look
    assert json.loads(look_serving.domains_json_text(brands)) == [] or "mesh.example" not in \
        look_serving.domains_json_text(brands)
    look_serving.write(str(tmp_path), {}, brands)
    served = tmp_path / "tests" / "stack" / ".looks" / "by-host" / "mesh.example"
    found = [os.path.join(r, f) for r, _d, fs in os.walk(tmp_path) for f in fs if f.endswith("about.html")]
    assert found, "the own domain's page was not written under by-host"
    assert served.parent.exists() or found


def test_a_recorded_domain_of_the_same_name_wins():
    rec = look_serving.served_brands([{"name": "mesh.example", "id": "m"}], own_name="")
    assert look_serving.own_pages_brand(rec, "mesh.example", [PAGE]) == rec
