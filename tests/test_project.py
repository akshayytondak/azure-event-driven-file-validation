"""Offline checks: no Azure account needed. Run with: python -m unittest discover tests"""
import json, pathlib, sys, unittest
ROOT = pathlib.Path(__file__).parent.parent
sys.path.insert(0, str(ROOT / "function"))
from azure.core.exceptions import ResourceNotFoundError
from validate import validate
import function_app

CONTRACT = json.loads((ROOT / "function/contracts/orders.json").read_text())
HEADER = "order_id,order_date,store,status,quantity,unit_price,note\n"
GOOD = "1,2026-03-01,Harbour,new,2,19.90,\n"

def rules(text):
    data = text if isinstance(text, bytes) else text.encode()
    return [(e["line"], e["column"], e["rule"]) for e in validate(data, CONTRACT)["errors"]]

class Validation(unittest.TestCase):
    def test_samples(self):
        sample = lambda n: rules((ROOT / "samples" / n).read_bytes())
        self.assertEqual(sample("good.csv"), [])
        self.assertEqual(sample("empty.csv"), [(None, None, "empty_file")])
        self.assertEqual(sample("missing_column.csv"), [(1, "quantity", "missing_column")])
        self.assertEqual([r for _, _, r in sample("bad_values.csv")],
            ["not_date", "not_allowed", "not_integer", "below_min", "duplicate_key", "required", "wrong_column_count"])

    def test_awkward_files(self):
        self.assertEqual(rules(HEADER), [(None, None, "no_rows")])
        self.assertEqual(rules("\ufeff" + HEADER + GOOD), [])                      # Excel adds a BOM
        self.assertEqual(rules((HEADER + GOOD).replace("\n", "\r\n")), [])          # Windows line ends
        self.assertEqual(rules(HEADER + GOOD + "\n"), [])                           # blank last line
        self.assertEqual(rules(b"\xff\xfe\x00"), [(None, None, "not_utf8")])
        self.assertEqual(rules(HEADER + '1,"never closed\n')[0][2], "broken_csv")
        self.assertEqual(rules(HEADER.replace("note", "note,extra"))[0][2], "wrong_columns")
        for price in ("NaN", "Infinity", "1e5", "1,5", "١"):
            self.assertIn(rules(HEADER + f'1,2026-03-01,Harbour,new,2,"{price}",\n')[0][2], ("not_decimal",))

    def test_reports_never_contain_values(self):
        out = json.dumps(validate((HEADER + "1,2026-03-01,Harbour,SECRET,2,x,\n").encode(), CONTRACT))
        self.assertNotIn("SECRET", out)

    def test_error_list_is_capped_but_counted(self):
        result = validate((HEADER + "x\n" * 250).encode(), CONTRACT)
        self.assertEqual((len(result["errors"]), result["error_count"]), (100, 250))

class FakeLake:
    """Just enough of the Data Lake client to test moves and retries."""
    def __init__(self, files): self.files, self.fail_move = files, False
    def get_file_system_client(self, name):
        class FS: create_directory = staticmethod(lambda path: None)
        return FS
    def get_file_client(self, container, path):
        lake, key = self, f"{container}/{path}"
        class File:
            def get_file_properties(self):
                if key not in lake.files: raise ResourceNotFoundError("gone")
                return type("P", (), {"etag": '"0x8DABC"', "size": len(lake.files[key])})
            def download_file(self, **_): return type("D", (), {"readall": staticmethod(lambda: lake.files[key])})
            def upload_data(self, data, overwrite): lake.files[key] = data
            def rename_file(self, new, **_):
                if lake.fail_move: raise ConnectionError("stopped here")
                lake.files[new] = lake.files.pop(key)
        return File()

class Moving(unittest.TestCase):
    good = (HEADER + GOOD).encode()

    def test_good_and_bad_go_to_different_places(self):
        lake = FakeLake({"landing/orders/a.csv": self.good, "landing/orders/b.csv": b"", "landing/c.csv": self.good})
        for p in ("orders/a.csv", "orders/b.csv", "c.csv"): function_app.process(p, lake)
        self.assertEqual({k for k in lake.files if not k.startswith("reports/")},
            {"validated/orders/a__8dabc.csv", "quarantine/orders/b__8dabc.csv", "quarantine/c__8dabc.csv"})

    def test_second_delivery_does_nothing(self):
        lake = FakeLake({"landing/orders/a.csv": self.good})
        self.assertEqual(function_app.process("orders/a.csv", lake)["status"], "validated")
        before = dict(lake.files)
        self.assertIsNone(function_app.process("orders/a.csv", lake))
        self.assertEqual(lake.files, before)

    def test_retry_after_a_failed_move(self):
        lake = FakeLake({"landing/orders/a.csv": self.good}); lake.fail_move = True
        with self.assertRaises(ConnectionError): function_app.process("orders/a.csv", lake)
        self.assertIn("landing/orders/a.csv", lake.files)
        lake.fail_move = False
        function_app.process("orders/a.csv", lake)
        self.assertEqual(set(lake.files), {"validated/orders/a__8dabc.csv", "reports/orders/a__8dabc.json"})

class Config(unittest.TestCase):
    def test_contracts_are_well_formed(self):
        for path in (ROOT / "function/contracts").glob("*.json"):
            c = json.loads(path.read_text()); names = [x["name"] for x in c["columns"]]
            self.assertEqual(len(names), len(set(names)))
            self.assertIn(c["key"], names)
            for x in c["columns"]:
                self.assertIn(x["type"], ("integer", "decimal", "date", "string"))
                if "min" in x: self.assertIn(x["type"], ("integer", "decimal"))

    def test_no_storage_keys(self):
        bicep = (ROOT / "infra/main.bicep").read_text()
        self.assertIn("allowSharedKeyAccess: false", bicep)
        self.assertNotIn("listKeys", bicep)

if __name__ == "__main__":
    unittest.main()
