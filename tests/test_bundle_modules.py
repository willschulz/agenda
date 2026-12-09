"""The app bundle copies the server's Python modules by name
(mac/Agenda/scripts/assemble-app.sh). A module the server imports but the
list leaves out passes every test here and then fails at launch in the
installed app, so check the list covers every local import."""
import ast
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def _local_imports(path: Path, seen: set[str]) -> None:
    tree = ast.parse(path.read_text())
    for node in ast.walk(tree):
        names = []
        if isinstance(node, ast.Import):
            names = [a.name.split(".")[0] for a in node.names]
        elif isinstance(node, ast.ImportFrom) and node.module and node.level == 0:
            names = [node.module.split(".")[0]]
        for name in names:
            module = ROOT / f"{name}.py"
            if module.exists() and name not in seen:
                seen.add(name)
                _local_imports(module, seen)


class BundleModulesTests(unittest.TestCase):
    def test_every_module_the_server_imports_is_bundled(self):
        imported: set[str] = set()
        _local_imports(ROOT / "main.py", imported)
        script = (ROOT / "mac/Agenda/scripts/assemble-app.sh").read_text()
        bundled = set(re.findall(r'\$REPO_DIR/(\w+)\.py', script))
        missing = sorted(imported - bundled)
        self.assertEqual(missing, [], f"imported by the server but not bundled: {missing}")


if __name__ == "__main__":
    unittest.main()
