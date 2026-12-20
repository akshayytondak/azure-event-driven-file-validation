"""Checks a CSV file against a contract. Plain Python: no Azure code, so it is easy to test."""
import csv, datetime, io, re
from decimal import Decimal

PATTERNS = {"integer": r"-?[0-9]+", "decimal": r"-?[0-9]+(\.[0-9]+)?", "date": r"[0-9]{4}-[0-9]{2}-[0-9]{2}"}


def _bad_value(text, column):
    """Returns the name of the broken rule, or None."""
    if text == "":
        return "required" if column.get("required") else None
    kind = column["type"]
    if kind in PATTERNS and not re.fullmatch(PATTERNS[kind], text):
        return f"not_{kind}"
    if kind == "date":
        try:
            datetime.date.fromisoformat(text)
        except ValueError:
            return "not_date"
    if "min" in column and Decimal(text) < Decimal(str(column["min"])):
        return "below_min"
    if "allowed" in column and text not in column["allowed"]:
        return "not_allowed"
    return None


def validate(data: bytes, contract: dict, max_errors: int = 100) -> dict:
    """Errors name the line, column and rule, never the value: a bad value can be personal data."""
    errors, total, rows = [], 0, 0

    def add(line, column, rule):
        nonlocal total
        total += 1
        if len(errors) < max_errors:
            errors.append({"line": line, "column": column, "rule": rule})

    def result():
        return {"rows": rows, "error_count": total, "errors": errors}

    try:
        text = data.decode("utf-8-sig")
    except UnicodeDecodeError:
        add(None, None, "not_utf8")
        return result()
    if not text.strip():
        add(None, None, "empty_file")
        return result()

    columns = contract["columns"]
    names = [c["name"] for c in columns]
    reader = csv.reader(io.StringIO(text, newline=""), strict=True)
    try:
        header = next(reader)
        if header != names:
            for name in names:
                if name not in header:
                    add(1, name, "missing_column")
            if total == 0:
                add(1, None, "wrong_columns")  # extra, repeated or in another order
            return result()
        seen = set()
        for row in reader:
            if not row:
                continue  # blank line
            rows += 1
            line = reader.line_num
            if len(row) != len(names):
                add(line, None, "wrong_column_count")
                continue
            for value, column in zip(row, columns):
                rule = _bad_value(value.strip(), column)
                if rule:
                    add(line, column["name"], rule)
            key = row[names.index(contract["key"])].strip()
            if key and key in seen:
                add(line, contract["key"], "duplicate_key")
            seen.add(key)
    except csv.Error:
        add(reader.line_num, None, "broken_csv")
    if rows == 0 and total == 0:
        add(None, None, "no_rows")
    return result()
