"""Public static pages (core/public_pages.py, Domain.pages): the one definition of a page, its
limits, and how a domain row carries a list of them."""
from __future__ import annotations

import json

import pytest

from hugmesh_studio.core import public_pages as pp
from hugmesh_studio.core.config import DOMAIN_OMIT_WHEN_EMPTY, Domain, ImageConfig

OK = {"slug": "about-us", "title": "About us", "html": "<p>Hello</p>"}


def test_the_slug_rule_is_the_shells_own():
    for good in ("a", "about-us", "x1", "0", "a" * 40, "a-b-c"):
        assert pp.SLUG_RE.fullmatch(good), good
    for bad in ("", "-a", "A", "a b", "a/b", "../x", "a" * 41, "ünï", "a_b", "a.b", "a\n"):
        assert not pp.SLUG_RE.fullmatch(bad), bad


def test_slugify_makes_a_usable_slug_or_nothing():
    assert pp.slugify("About us!") == "about-us"
    assert pp.slugify("  House   rules  ") == "house-rules"
    assert pp.slugify("***") == "" and pp.slugify("") == ""
    assert pp.SLUG_RE.fullmatch(pp.slugify("x" * 100))
    assert not pp.slugify("a" * 39 + "-b").endswith("-")


def test_text_to_html_escapes_and_wraps_paragraphs():
    assert pp.text_to_html("a & b") == "<p>a &amp; b</p>"
    assert pp.text_to_html("one\n\ntwo\nlines") == "<p>one</p>\n<p>two<br>\nlines</p>"
    assert pp.text_to_html("<script>x</script>") == "<p>&lt;script&gt;x&lt;/script&gt;</p>"
    assert pp.text_to_html("") == ""


@pytest.mark.parametrize("bad,words", [
    (dict(OK, slug="Bad Slug"), "lowercase letters"),
    (dict(OK, title="  "), "needs a title"),
    (dict(OK, title="x" * 61), "longer than 60"),
    (dict(OK, html=7), "must be text"),
    (dict(OK, html="x" * (pp.HTML_MAX + 1)), "KiB"),
    (dict(OK, html="a\x00b"), "NUL"),
])
def test_one_bad_page_is_named_in_words(bad, words):
    assert words in pp.page_problem(bad)
    assert pp.pages_problems([bad])


def test_a_good_page_has_no_problem_and_the_list_rules_hold():
    assert pp.page_problem(OK) == "" and pp.pages_problems([OK]) == []
    assert "used twice" in pp.pages_problems([OK, dict(OK, title="Again")])[0]
    many = [dict(OK, slug=f"p{i}") for i in range(pp.MAX_PAGES + 1)]
    assert "at most 12" in pp.pages_problems(many)[0]
    assert pp.pages_problems([dict(OK, slug=f"p{i}") for i in range(pp.MAX_PAGES)]) == []
    assert pp.pages_problems(None) == [] and pp.pages_problems([]) == []
    assert pp.pages_problems(["junk"])


def test_clean_keeps_only_the_three_string_keys_and_drops_junk_rows():
    got = pp.clean([{"slug": "a", "title": " T ", "html": "<p/>", "extra": 1}, "junk", None, {"slug": 3}])
    assert got == [{"slug": "a", "title": "T", "html": "<p/>"}, {"slug": "3", "title": "", "html": ""}]
    assert pp.clean(None) == [] and pp.clean("x") == [] and pp.clean({}) == []


def test_the_index_is_what_the_shell_reads_slug_and_title_only_in_order():
    text = pp.index_json_text([OK, dict(OK, slug="rules", title=" Rules ", html="<p>x</p>")])
    assert json.loads(text) == {"pages": [{"slug": "about-us", "title": "About us"},
                                          {"slug": "rules", "title": "Rules"}]}
    assert "html" not in text and text.endswith("\n")
    assert json.loads(pp.index_json_text([])) == {"pages": []}


# ── the Domain row ─────────────────────────────────────────────────────────────────────────
def test_a_domain_with_no_pages_is_written_exactly_as_before():
    assert "pages" in DOMAIN_OMIT_WHEN_EMPTY
    d = Domain(name="a.example")
    assert d.pages == []
    cfg = ImageConfig(domains=[d])
    row = cfg.to_dict()["domains"][0]
    assert "pages" not in row


def test_pages_round_trip_through_a_saved_config():
    cfg = ImageConfig(domains=[Domain(name="a.example", pages=[OK])])
    row = cfg.to_dict()["domains"][0]
    assert row["pages"] == [OK]
    back = ImageConfig.from_dict(json.loads(json.dumps(cfg.to_dict())))
    assert back.domains[0].pages == [OK]


@pytest.mark.parametrize("raw", ["x", 7, {"slug": "a"}])
def test_a_saved_config_with_junk_pages_fails_loudly(raw):
    d = ImageConfig(domains=[Domain(name="a.example")]).to_dict()
    d["domains"][0]["pages"] = raw
    with pytest.raises(ValueError, match="a.example"):
        ImageConfig.from_dict(d)


def test_a_saved_config_with_a_bad_page_says_which_problem():
    d = ImageConfig(domains=[Domain(name="a.example")]).to_dict()
    d["domains"][0]["pages"] = [dict(OK, slug="Bad Slug")]
    with pytest.raises(ValueError, match="lowercase letters"):
        ImageConfig.from_dict(d)


# ── editing ────────────────────────────────────────────────────────────────────────────────
def test_add_update_remove_move_keep_the_rules():
    p = pp.add([], "about-us", "About us")
    assert p == [{"slug": "about-us", "title": "About us", "html": "<p>About us</p>"}]
    p = pp.add(p, "rules", "Rules", "<p>x</p>")
    with pytest.raises(ValueError, match="already"):
        pp.add(p, "rules", "Again")
    with pytest.raises(ValueError, match="lowercase"):
        pp.add(p, "Bad Slug", "T")
    with pytest.raises(ValueError, match="at most 12"):
        pp.add([dict(OK, slug=f"p{i}") for i in range(12)], "extra", "E")
    assert pp.update(p, "rules", title=" Ground rules ")[1]["title"] == "Ground rules"
    assert pp.update(p, "rules", slug="house")[1]["slug"] == "house"
    with pytest.raises(ValueError, match="needs a title"):
        pp.update(p, "rules", title=" ")
    with pytest.raises(ValueError, match="unknown page field"):
        pp.update(p, "rules", colour="red")
    assert [q["slug"] for q in pp.move(p, "rules", -1)] == ["rules", "about-us"]
    assert [q["slug"] for q in pp.move(p, "about-us", -1)] == ["about-us", "rules"]   # end stays
    assert [q["slug"] for q in pp.remove(p, "about-us")] == ["rules"]
    with pytest.raises(ValueError, match="no page"):
        pp.remove(p, "ghost")
    assert p[0]["slug"] == "about-us"                  # inputs are never mutated


def test_the_text_commands_edit_a_list_and_refuse_in_words():
    pages, msg = pp.apply_command([], "add about-us About us")
    assert msg.startswith("added") and pages[0]["title"] == "About us"
    pages, _ = pp.apply_command(pages, "text about-us Hello & welcome\n\nBe kind")
    assert pages[0]["html"] == "<p>Hello &amp; welcome</p>" or "<p>Hello &amp; welcome" in pages[0]["html"]
    pages, msg = pp.apply_command(pages, "html about-us @f.html", read_file=lambda p: "<h2>Hi</h2>")
    assert pages[0]["html"] == "<h2>Hi</h2>" and "f.html" in msg
    same, msg = pp.apply_command(pages, "html about-us @f.html")
    assert same == pages and "reads the body" in msg
    same, msg = pp.apply_command(pages, "html about-us @f.html", read_file=lambda p: (_ for _ in ()).throw(OSError("nope")))
    assert same == pages and "nope" in msg
    pages, _ = pp.apply_command(pages, "add rules Rules")
    pages, _ = pp.apply_command(pages, "up rules")
    assert [p["slug"] for p in pages] == ["rules", "about-us"]
    pages, msg = pp.apply_command(pages, "rm rules")
    assert [p["slug"] for p in pages] == ["about-us"] and "removed" in msg
    for bad, words in (("add", "pg add"), ("add x", "title"), ("rm ghost", "no page"),
                       ("add BAD t", "lowercase"), ("frobnicate x", "pages:")):
        same, msg = pp.apply_command(pages, bad)
        assert same == pages and words in msg, (bad, msg)
    assert "about-us (About us)" in pp.apply_command(pages, "list")[1]
    assert "no pages yet" in pp.apply_command([], "")[1]
