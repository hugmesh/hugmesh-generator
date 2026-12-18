"""The one place that answers "which domain is this mesh?" when nobody typed one.

THE PATTERN THAT KEEPS EVERY READER IN SYNC

* The brand record's superbrand ``public_name`` is the single source of truth for a
  mesh's public domain. ``brand_model.apply_record_to_*`` already writes it onto every
  configuration (``cluster_domain``), and refuses a typed domain that contradicts it.
* A configuration holds a COPY, never a second opinion: when both say something they
  must agree (``check_agrees``), otherwise the start is refused with a sentence.
* When nothing says anything, the default is derived from the BRAND NAME, in one
  function (``default_domain_for``): ``<brand>.net``. The literal brand ``hugmesh`` is
  the automated-testing default and keeps ``hugmesh.net``; every other brand gets its
  own name, so a mesh started for "acme" is "acme.net", never ``hugmesh.net``.

Everything that needs a fallback domain calls ``default_domain_for(brand)``. Adding a
new hard-coded ``hugmesh.net`` fallback in non-test code is what this module exists to
prevent (operator decision 30, hugmesh-generator#347).
"""
from __future__ import annotations

TEST_BRAND = "hugmesh"
TEST_DOMAIN = "hugmesh.net"
_TLD = "net"


def default_domain_for(brand: str = "") -> str:
    """The apex a mesh of ``brand`` gets when no domain was given: ``<brand>.net``,
    or the test default ``hugmesh.net`` for the testing brand or no brand at all."""
    b = (brand or "").strip().lower()
    if not b or b == TEST_BRAND:
        return TEST_DOMAIN
    return f"{b}.{_TLD}"


def check_agrees(typed: str, recorded: str) -> None:
    """Both set and different is a contradiction: ValueError, never a silent winner."""
    t, r = (typed or "").strip(), (recorded or "").strip()
    if t and r and t != r:
        raise ValueError(
            f"the brand record names the public domain {r}, but {t} was given: "
            "change the record or the flag, not both")


def resolve(typed: str = "", recorded: str = "", brand: str = "") -> str:
    """typed or recorded (they must agree), else the brand-derived default."""
    check_agrees(typed, recorded)
    return (typed or "").strip() or (recorded or "").strip() or default_domain_for(brand)
