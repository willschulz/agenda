"""The closed status picker must not catch clicks.

_hideStatusPicker() only removes .visible, so the picker stays laid out at
opacity 0. Without pointer-events: none it silently took later clicks on
that spot and applied a status to the todo it was last opened for.
"""

import re
import unittest
from pathlib import Path

INDEX = Path(__file__).resolve().parent.parent / "static" / "index.html"


class StatusPickerHiddenTests(unittest.TestCase):
    def test_hidden_picker_ignores_pointer(self):
        html = INDEX.read_text()
        self.assertRegex(
            html,
            r"#status-picker:not\(\.visible\)\s*\{[^}]*pointer-events:\s*none",
        )

    def test_hide_still_only_toggles_visible(self):
        # If hiding ever starts using display:none, this test (and the CSS rule)
        # can go; until then the rule above is what keeps clicks safe.
        html = INDEX.read_text()
        body = re.search(r"function _hideStatusPicker\(\) \{(.*?)\n\}", html, re.S).group(1)
        self.assertIn("classList.remove('visible')", body)


if __name__ == "__main__":
    unittest.main()
