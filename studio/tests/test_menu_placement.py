"""The per-domain menu position (core/menu_placement.py, Domain.menu_placement): the value
rules, the saved shape, the strict loader, and the TUI command. The GUI row is walked in
test_domain_services_menu_placement_gui.py (Qt)."""
from __future__ import annotations

import pytest

from hugmesh_studio.core import menu_placement as mp
from hugmesh_studio.core.config import Domain, DOMAIN_FIELDS, DOMAIN_OMIT_WHEN_EMPTY


def test_placements_are_the_shells_own_list():
    assert mp.PLACEMENTS == ("top", "left", "right", "bottom")      # shell-options.service.ts


@pytest.mark.parametrize("raw,want", [("left", "left"), (" Right ", "right"), ("bottom", "bottom"),
                                      ("top", ""), ("", ""), (None, ""), ("sideways", ""),
                                      (3, ""), (["left"], "")])
def test_clean_stores_the_default_and_junk_as_empty(raw, want):
    assert mp.clean(raw) == want


@pytest.mark.parametrize("raw,ok", [(None, True), ("", True), ("top", True), ("LEFT", True),
                                    ("sideways", False), (3, False)])
def test_problem_is_empty_only_for_a_placement_or_unset(raw, ok):
    assert (mp.problem(raw) == "") is ok


def test_the_cycle_visits_every_position_and_returns():
    seen, cur = [], ""
    for _ in range(len(mp.PLACEMENTS)):
        cur = mp.next_after(cur)
        seen.append(cur or "top")
    assert seen == ["left", "right", "bottom", "top"]


def test_the_field_is_omitted_from_a_saved_row_until_it_is_chosen():
    assert "menu_placement" in DOMAIN_FIELDS and "menu_placement" in DOMAIN_OMIT_WHEN_EMPTY
    assert Domain.__dataclass_fields__["menu_placement"].default == ""


def test_a_hand_written_row_with_junk_fails_loudly_at_load():
    from hugmesh_studio.core.config import ImageConfig
    with pytest.raises(ValueError, match="menu_placement must be one of"):
        ImageConfig._domain_from_dict({"name": "blog.example", "menu_placement": "diagonal"})


def test_a_valid_row_round_trips_through_the_loader():
    from hugmesh_studio.core.config import ImageConfig
    d = ImageConfig._domain_from_dict({"name": "blog.example", "menu_placement": "Right"})
    assert d.menu_placement == "right"
    assert ImageConfig._domain_from_dict({"name": "blog.example"}).menu_placement == ""
