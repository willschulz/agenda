"""requirements.txt decides which packages ship in the app, so every line in it
must name one exact version."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def requirement_lines(name: str) -> list[str]:
    lines = (line.split("#")[0].strip() for line in (ROOT / name).read_text().splitlines())
    return [line for line in lines if line]


def package_name(line: str) -> str:
    return re.match(r"[A-Za-z0-9._-]+", line).group().lower()


class RequirementsTest(unittest.TestCase):
    def test_every_package_is_pinned_to_one_version(self) -> None:
        for line in requirement_lines("requirements.txt"):
            with self.subTest(line=line):
                self.assertRegex(line, r"^[A-Za-z0-9._-]+==[0-9][^\s*,]*(\s*;.*)?$")

    def test_direct_packages_are_in_the_pinned_list(self) -> None:
        pinned = {package_name(line) for line in requirement_lines("requirements.txt")}
        for line in requirement_lines("requirements.in"):
            self.assertIn(package_name(line), pinned)


if __name__ == "__main__":
    unittest.main()
