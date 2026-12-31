"""The page editors' GitHub connection in the Studio (hugmesh-generator#1609, phase 4).

Two boxes, Qt widgets only; every rule is the core's (core/page_editors.py for the setting,
core/page_editors_check.py for what it shows and for the running mesh's check):

* :class:`PageEditorsBox` sits on the Domain services step, under "Public pages". It sets the
  GitHub organisation and the pages and settings repositories ONCE for the whole mesh, shows
  what that turns into (the connection, the editor mode, where the token comes from) and how
  to make the token. In the Docker lane it also takes the PATH of a token file; the Studio
  never opens that file.
* :class:`PageEditorsCheckBox` sits under the running mesh. It shows what this Studio set and,
  on a press, asks the running mesh's admin service whether its token can read and push to
  each repository and use its pull requests. The check runs off the GUI thread and is
  read-only at GitHub.

Neither box opens a dialog of its own (the page rule: a modal hangs the offscreen suite);
the token file's Browse button is the shared picker every page uses.
"""
from __future__ import annotations

import html

from ..qt import QtCore, QtWidgets, Signal
from ..styles import ERROR, OK, WARN, muted
from ...core import page_editors
from ...core import page_editors_check as pec
from ._widgets import _file_picker, own_probe

BOX_TITLE = "Page editors on GitHub (every domain of this mesh)"
CHECK_TITLE = "Page editors' GitHub connection on the running mesh"
CHECK_BUTTON = "Check the token"


def rows_html(rows) -> str:
    """The connection rows as a small table; a row with a problem says it in orange."""
    if not rows:
        return ("<i>Off.</i> The admin console's page and settings editors stay dark: they "
                "say that editing from the web is not set up.")
    out = ["<table cellspacing='0' cellpadding='1'>"]
    for r in rows:
        tail = (f"<br><span style='color:{WARN}'>{html.escape(r.problem)}</span>"
                if r.problem else "")
        out.append(f"<tr><td valign='top'><b>{html.escape(r.label)}:</b>&nbsp;</td>"
                   f"<td>{html.escape(r.value)}{tail}</td></tr>")
    out.append("</table>")
    return "".join(out)


class PageEditorsBox(QtWidgets.QGroupBox):
    """The setting's editor. ``lane`` is ``"docker"`` (a token file on this computer) or
    ``"image"`` (the token goes in the cluster's secret; no path is taken). :attr:`changed`
    fires after each edit; :meth:`value` is the stored form (``page_editors.clean``)."""

    changed = Signal()

    def __init__(self, lane: str = "docker", parent=None) -> None:
        super().__init__(BOX_TITLE, parent)
        self.setObjectName("page_editors_box")
        self.setAccessibleName("Page editors on GitHub for every domain of this mesh")
        self.lane = "image" if lane == "image" else "docker"
        self._keys = page_editors.KEYS if self.lane == "docker" else page_editors.IMAGE_KEYS
        self._loading = False
        g = QtWidgets.QGridLayout(self)
        self.intro = QtWidgets.QLabel(
            "The admin console's page and app settings editors open a pull request on GitHub "
            "when an admin saves. Set the organisation and the repositories once; every "
            "domain uses them. Leave the organisation empty to keep the editors off.")
        self.intro.setWordWrap(True)
        self.intro.setStyleSheet(muted())
        g.addWidget(self.intro, 0, 0, 1, 3)
        self.org = self._field("page_editors_org", "GitHub organisation",
                               "e.g. exampleorg")
        self.pages_repo = self._field(
            "page_editors_pages_repo", "Pages repository",
            f"e.g. hugmesh-host-shell-{page_editors.DOMAIN_TOKEN}")
        self.pages_repo.setToolTip(
            f"{page_editors.DOMAIN_TOKEN} stands for each domain, with its dots as dashes, so "
            "each domain can keep its pages in its own repository.")
        self.settings_repo = self._field("page_editors_settings_repo",
                                         "Settings repository (optional)", "e.g. gitops")
        rows = [("GitHub organisation:", self.org),
                ("Pages repository:", self.pages_repo),
                ("Settings repository:", self.settings_repo)]
        self.token_file = None
        self.token_browse = None
        if self.lane == "docker":
            self.token_file = self._field("page_editors_token_file", "Token file",
                                          "full path of a file that holds the token")
            self.token_file.setToolTip(
                "The admin service reads the token from this file, mounted as a secret. The "
                "Studio never opens, copies or saves the token.")
            self.token_browse = _file_picker(self, self.token_file, "Token file")
            self.token_browse.setObjectName("page_editors_token_browse")
            self.token_browse.setAccessibleName("Choose the token file")
            rows.append(("Token file:", self.token_file))
        for i, (label, w) in enumerate(rows, start=1):
            lab = QtWidgets.QLabel(label)
            lab.setBuddy(w)
            g.addWidget(lab, i, 0)
            g.addWidget(w, i, 1, 1, 1 if w is self.token_file else 2)
            if w is self.token_file:
                g.addWidget(self.token_browse, i, 2)
        n = len(rows) + 1
        self.connection = QtWidgets.QLabel("")
        self.connection.setObjectName("page_editors_connection")
        self.connection.setWordWrap(True)
        self.connection.setTextFormat(QtCore.Qt.TextFormat.RichText)
        g.addWidget(self.connection, n, 0, 1, 3)
        where = ("Put it in a file on this computer and name the file above."
                 if self.lane == "docker" else
                 f"Put it in the cluster secret {pec.CLUSTER_SECRET} (key token) on the "
                 "running mesh. The image never carries it.")
        self.guidance = QtWidgets.QLabel(
            "<b>The token.</b> " + " ".join(html.escape(s) for s in pec.TOKEN_GUIDANCE)
            + " " + html.escape(where))
        self.guidance.setObjectName("page_editors_guidance")
        self.guidance.setWordWrap(True)
        self.guidance.setStyleSheet(muted())
        g.addWidget(self.guidance, n + 1, 0, 1, 3)
        g.setColumnStretch(1, 1)
        self._paint()

    def _field(self, name: str, accessible: str, hint: str) -> QtWidgets.QLineEdit:
        w = QtWidgets.QLineEdit()
        w.setObjectName(name)
        w.setAccessibleName(accessible)
        w.setPlaceholderText(hint)
        w.textChanged.connect(self._edited)
        return w

    # ---- model ---------------------------------------------------------------------------
    def _raw(self) -> dict:
        raw = {"org": self.org.text(), "pages_repo": self.pages_repo.text(),
               "settings_repo": self.settings_repo.text()}
        if self.token_file is not None:
            raw["token_file"] = self.token_file.text()
        return raw

    def value(self) -> dict:
        """The setting as it is stored (empty keys omitted; {} when every field is empty)."""
        return page_editors.clean(self._raw(), self._keys)

    def problems(self) -> list[str]:
        return page_editors.problems(self.value(), self._keys)

    def set_value(self, raw) -> None:
        """Show ``raw`` (a stored setting). Keys this lane does not take are dropped."""
        pe = page_editors.clean(raw, self._keys)
        self._loading = True
        try:
            self.org.setText(pe.get("org", ""))
            self.pages_repo.setText(pe.get("pages_repo", ""))
            self.settings_repo.setText(pe.get("settings_repo", ""))
            if self.token_file is not None:
                self.token_file.setText(pe.get("token_file", ""))
        finally:
            self._loading = False
        self._paint()

    # ---- view ----------------------------------------------------------------------------
    def _edited(self, _text: str = "") -> None:
        self._paint()
        if not self._loading:
            self.changed.emit()

    def _paint(self) -> None:
        self.connection.setText(rows_html(pec.connection_rows(self.value(), self.lane)))


class _CheckJob(QtCore.QThread):
    """Run the check off the GUI thread. ``run_check`` never raises; this guards anyway, since
    an exception escaping run() would leave the button disabled for good."""

    result = Signal(object)

    def __init__(self, fn, parent=None):
        super().__init__(parent)
        self._fn = fn

    def run(self):
        try:
            self.result.emit(self._fn())
        except Exception as e:                       # noqa: BLE001 — never kill the box
            self.result.emit(pec.CheckResult(error=f"the check could not run: {e}"))


class PageEditorsCheckBox(QtWidgets.QGroupBox):
    """What this Studio set, and the running mesh's own answer.

    ``setting`` returns the current setting (a dict); ``front_door`` returns ``(url, CA file)``
    of the mesh on this computer, or ``("", "")`` when none runs; ``runner`` (tests) replaces
    :func:`page_editors_check.run_check`."""

    def __init__(self, setting=None, front_door=None, lane: str = "docker", runner=None,
                 parent=None) -> None:
        super().__init__(CHECK_TITLE, parent)
        self.setObjectName("page_editors_check_box")
        self.setAccessibleName(CHECK_TITLE)
        self._setting = setting or (lambda: {})
        self._front_door = front_door or (lambda: ("", ""))
        self._lane = "image" if lane == "image" else "docker"
        self._runner = runner or pec.run_check
        self._job = None
        v = QtWidgets.QVBoxLayout(self)
        self.set_here = QtWidgets.QLabel("")
        self.set_here.setObjectName("page_editors_set_here")
        self.set_here.setWordWrap(True)
        self.set_here.setTextFormat(QtCore.Qt.TextFormat.RichText)
        v.addWidget(self.set_here)
        row = QtWidgets.QHBoxLayout()
        row.setContentsMargins(0, 0, 0, 0)
        self.domain = QtWidgets.QLineEdit()
        self.domain.setObjectName("page_editors_check_domain")
        self.domain.setAccessibleName("Domain to check")
        self.domain.setPlaceholderText("domain (needed when the pages repository is per domain)")
        self.check_btn = QtWidgets.QPushButton(CHECK_BUTTON)
        self.check_btn.setObjectName("page_editors_check")
        self.check_btn.setMinimumHeight(28)
        self.check_btn.setToolTip(
            "Asks the running mesh's admin service whether its token can read and push to "
            "each repository and use its pull requests. Read-only at GitHub. It needs a "
            "superadmin's token in Vault or in HUGMESH_ADMIN_TOKEN.")
        self.check_btn.clicked.connect(self.start_check)
        row.addWidget(self.domain, 1)
        row.addWidget(self.check_btn)
        v.addLayout(row)
        self.state = QtWidgets.QLabel("")
        self.state.setObjectName("page_editors_check_state")
        self.state.setWordWrap(True)
        self.state.setTextInteractionFlags(QtCore.Qt.TextInteractionFlag.TextSelectableByMouse)
        v.addWidget(self.state)
        self.refresh()

    def refresh(self) -> None:
        """Re-read what this Studio set (cheap; no network)."""
        try:
            rows = pec.connection_rows(self._setting() or {}, self._lane)
        except Exception:                            # noqa: BLE001 — called from slots
            rows = []
        self.set_here.setText("<b>Set in this Studio:</b>" + rows_html(rows))

    def showEvent(self, event) -> None:          # noqa: N802 — Qt's name
        super().showEvent(event)
        self.refresh()                           # the step may have changed it since

    def busy(self) -> bool:
        return self._job is not None

    def start_check(self) -> None:
        if self._job is not None:
            return
        try:
            door, ca = self._front_door() or ("", "")
        except Exception:                            # noqa: BLE001
            door, ca = "", ""
        domain = self.domain.text().strip()
        self.refresh()
        self.check_btn.setEnabled(False)
        self.state.setStyleSheet(muted())
        self.state.setText("Checking with the running mesh…")
        runner = self._runner
        job = own_probe(self, "_job",
                        _CheckJob(lambda: runner(door, domain=domain, cafile=ca)))
        job.result.connect(self._done)
        job.start()

    def _done(self, res) -> None:
        try:
            self.check_btn.setEnabled(True)
            lines = pec.describe(res)
            colour = OK if res.ok else (ERROR if res.error else WARN)
            self.state.setStyleSheet(f"color: {colour};")
            self.state.setText("\n".join(lines))
        except Exception:                            # noqa: BLE001 — a slot must not raise
            self.check_btn.setEnabled(True)
