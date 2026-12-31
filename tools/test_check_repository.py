import tempfile
import unittest
from pathlib import Path

from check_repository import problems

SOME_ID = "-".join(("12345678", "90ab", "cdef", "1234", "567890abcdef"))


class Problems(unittest.TestCase):
    def check(self, files):
        with tempfile.TemporaryDirectory() as root:
            for name, text in files.items():
                path = Path(root, name)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, "utf-8")
            return list(problems(root, list(files)))

    def test_good_files(self):
        self.assertEqual([], self.check({
            "README.md": "[here](docs/a.md#part) [there](https://example.com)\n```\n[x](nowhere)\n```\n", "docs/a.md": "",
            "a.json": "{}", ".env.example": "", "log-analytics/queries/a.kql": "// What?\nHeartbeat",
            "automations/README.md": "", "automations/one/README.md": "", "automations/one/run.ps1": ""}))

    def test_private_files(self):
        for name in (".env", "a/.env.production", "a.pfx", "local.settings.json", "main.local.bicepparam", "a.tfstate"):
            self.assertEqual(1, len(self.check({name: ""})), name)

    def test_ids(self):
        found = self.check({"a.bicep": f"\nvar x = '{SOME_ID.upper()}'"})
        self.assertEqual(1, len(found))
        self.assertIn("a.bicep:2", found[0])
        self.assertNotIn(SOME_ID, found[0].lower())
        self.assertEqual([], self.check({"a.bicep": SOME_ID, "tools/allowed-ids.txt": SOME_ID + "  # public"}))
        self.assertEqual([], self.check({"a.bicep": "00000000-0000-0000-0000-000000000000"}))
        self.assertEqual([], self.check({"a.json": '"00000000-0000-0000-0000-0000000000a1"'}))
        self.assertEqual(1, len(self.check({"a.json": '"00000000-0000-0000-0000-%s"' % "123400000001"})))

    def test_broken_files(self):
        for name, text in {"a.json": "{", "a.kql": "Heartbeat", "a.md": "[x](gone.md)", "b.md": '<img src="gone.svg">',
                           "automations/one/run.ps1": ""}.items():
            self.assertEqual(1, len(self.check({name: text})), name)


if __name__ == "__main__":
    unittest.main()
