"""scripts/check_workflow_yaml.py: _load parses with the unique-key SafeLoader
and nothing else. A repeated key and a Python tag are refused, and the script
never calls yaml.load, whose Loader argument a later edit can drop."""

import importlib.util
import pathlib
import re
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/check_workflow_yaml.py"
spec = importlib.util.spec_from_file_location("check_workflow_yaml", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class Load(unittest.TestCase):
    def test_plain_document(self):
        self.assertEqual(check._load("a: 1\nb: [x]\n"), {"a": 1, "b": ["x"]})

    def test_empty_document_is_none(self):
        self.assertIsNone(check._load(""))

    def test_repeated_key_refused(self):
        with self.assertRaises(yaml.YAMLError):
            check._load("a: 1\na: 2\n")

    def test_python_tag_refused(self):
        with self.assertRaises(yaml.YAMLError):
            check._load("!!python/object/apply:os.getcwd []\n")

    def test_two_documents_refused(self):
        with self.assertRaises(yaml.YAMLError):
            check._load("a: 1\n---\nb: 2\n")

    def test_no_yaml_load_call(self):
        self.assertIsNone(re.search(r"\byaml\.load\(", SCRIPT.read_text()))


if __name__ == "__main__":
    unittest.main()
