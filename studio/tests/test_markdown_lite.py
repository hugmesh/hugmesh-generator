"""The Markdown subset for public pages: what it renders and, above all, what it refuses."""
from hugmesh_studio.core import markdown_lite as md, public_pages as pp


def test_the_subset_renders():
    assert md.to_html("# T\n\nhello **b** and *i* and `c`") == (
        "<h1>T</h1>\n<p>hello <strong>b</strong> and <em>i</em> and <code>c</code></p>")
    assert md.to_html("- a\n- b") == "<ul><li>a</li><li>b</li></ul>"
    assert md.to_html("1. a\n2. b") == "<ol><li>a</li><li>b</li></ol>"
    assert md.to_html("> q\n> r") == "<blockquote><p>q<br>\nr</p></blockquote>"
    assert md.to_html("---") == "<hr>"
    assert md.to_html("```\n<b>x</b>\n```") == "<pre><code>&lt;b&gt;x&lt;/b&gt;</code></pre>"
    assert md.to_html("") == "" and md.to_html("   \n\n") == ""


def test_raw_html_is_escaped_never_passed_through():
    out = md.to_html("<script>alert(1)</script> <img src=x onerror=y>")
    assert "<script" not in out and "<img" not in out
    assert "&lt;script&gt;" in out


def test_only_safe_links_survive():
    assert '<a href="https://a.example/x" rel="noopener noreferrer">go</a>' in md.to_html("[go](https://a.example/x)")
    assert 'href="mailto:a@b.example"' in md.to_html("[m](mailto:a@b.example)")
    assert 'href="/p/about"' in md.to_html("[a](/p/about)")
    for bad in ("javascript:alert(1)", "JaVaScRiPt:x", "data:text/html,x", "vbscript:x"):
        out = md.to_html(f"[click]({bad})")
        assert "<a" not in out and "href" not in out and "click" in out, bad
    q = md.to_html('[x](https://a.example/"onmouseover=y)')
    assert 'href="https://a.example/&quot;onmouseover=y"' in q      # the quote cannot end the attribute


def test_code_spans_are_not_reinterpreted():
    assert md.to_html("`**not bold** <b>`") == "<p><code>**not bold** &lt;b&gt;</code></p>"


def test_the_text_face_reads_markdown_and_audience():
    pages = pp.add([], "about", "About")
    pages, msg = pp.apply_command(pages, "md about # Hi\\n\\nsome **text**")
    assert "<h1>Hi</h1>" in pages[0]["html"] and "<strong>text</strong>" in pages[0]["html"], msg
    pages, _ = pp.apply_command(pages, "html about @x.md", read_file=lambda p: "# F")
    assert pages[0]["html"] == "<h1>F</h1>"
    pages, _ = pp.apply_command(pages, "html about @x.html", read_file=lambda p: "# F")
    assert pages[0]["html"] == "# F"                   # only a .md file is converted


def test_audience_is_validated_stored_only_when_not_default_and_written_to_the_index():
    pages = pp.add([], "team", "Team")
    pages, msg = pp.apply_command(pages, "audience team admin")
    assert pages[0]["audience"] == "admin", msg
    assert '"audience": "admin"' in pp.index_json_text(pages)
    assert pp.clean(pages)[0]["audience"] == "admin"
    pages, _ = pp.apply_command(pages, "audience team public")
    assert "audience" not in pages[0] and "audience" not in pp.index_json_text(pages)
    same, msg = pp.apply_command(pages, "audience team wizard")
    assert same == pages and "one of" in msg
    assert pp.pages_problems([{"slug": "a", "title": "A", "html": "", "audience": "root"}])
    for who in pp.AUDIENCES:
        assert not pp.pages_problems([{"slug": "a", "title": "A", "html": "", "audience": who}])
