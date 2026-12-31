#!/usr/bin/env python3
"""Refresh the parts of azuredeploy.json that come from other files in this package.

Table schemas, streams and transformations come from ../function-app/Deploy/dcr-config*.json, and
the workbooks from ../workbooks. Everything else in the template is written by hand and stays as it is.

    python3 update_template.py            write azuredeploy.json
    python3 update_template.py --check    only report whether it is up to date
"""
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
TEMPLATE = HERE / "azuredeploy.json"
CONFIG = HERE.parent / "function-app" / "Deploy"
WORKBOOKS = HERE.parent / "workbooks"

# Key in the template, config file, table prefix. The prefix must match -CustomLogs in the agent.
RULES = [
    ("workstations", "dcr-config.Inventory.json", "Workstations_"),
    ("servers", "dcr-config.ServerInventory.json", "Servers_"),
    ("oembios", "dcr-config.OemBios.json", ""),
]
DEFAULT_TRANSFORM = "source | extend TimeGenerated = now()"
# Azure accepts at most 131,072 characters in one text of a template.
MAX_TEXT = 100_000


def read(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def columns(mapping):
    result = [{"name": name, "type": kind} for name, kind in mapping.items()]
    if "TimeGenerated" not in mapping:
        result.insert(0, {"name": "TimeGenerated", "type": "datetime"})
    return result


def schema():
    tables, rules = [], []
    for key, file, prefix in RULES:
        config = read(CONFIG / file)
        streams, flows = {}, []
        for log in config["logTypes"]:
            table = {"name": prefix + log["tableName"], "columns": columns(log["columns"])}
            if "retentionInDays" in config:
                table["retentionInDays"] = config["retentionInDays"]
                table["totalRetentionInDays"] = config.get("totalRetentionInDays", config["retentionInDays"])
            tables.append(table)
            stream = f"Custom-{prefix}{log['name']}"
            streams[stream] = {"columns": columns(log.get("streamColumns") or log["columns"])}
            flows.append({
                "streams": [stream],
                "destinations": ["laDest"],
                "transformKql": log.get("transformKql") or DEFAULT_TRANSFORM,
                "outputStream": "Custom-" + table["name"],
            })
        rules.append({"name": f"dcr-enhanced-inventory-{key}", "streamDeclarations": streams, "dataFlows": flows})
    return tables, rules


def workbooks():
    result = []
    for entry in read(WORKBOOKS / "Deploy" / "workbooks.manifest.json")["workbooks"]:
        text = json.dumps(read(WORKBOOKS / entry["folder"] / "workbook.json"), ensure_ascii=False, separators=(",", ":"))
        parts = []
        while text:
            size = min(MAX_TEXT, len(text))
            # A text that starts with "[" would be read as an expression.
            while size < len(text) and text[size] == "[":
                size -= 1
            parts.append(text[:size])
            text = text[size:]
        result.append({"folder": entry["folder"], "displayName": entry["displayName"], "content": parts})
    return result


def nested(template, name):
    return next(r for r in template["resources"] if r["name"] == name)["properties"]["template"]


def main():
    template = read(TEMPLATE)
    tables, rules = schema()
    nested(template, "ei-tables")["variables"]["tables"] = tables
    nested(template, "ei-data")["variables"]["rules"] = rules
    nested(template, "ei-workbooks")["variables"]["workbooks"] = workbooks()

    text = json.dumps(template, indent=2, ensure_ascii=False) + "\n"
    # One line per column keeps a schema change readable in a diff.
    text = re.sub(r'\{\s+("name": "[^"]*"),\s+("type": "[^"]*")\s+\}', r"{ \1, \2 }", text)
    if "--check" in sys.argv[1:]:
        if TEMPLATE.read_text(encoding="utf-8") != text:
            print("azuredeploy.json is not up to date: run python3 update_template.py")
            return 1
        print("azuredeploy.json is up to date")
        return 0
    TEMPLATE.write_text(text, encoding="utf-8", newline="\n")
    print(f"{len(tables)} tables, {len(rules)} rules, {len(template['resources'])} resources, {len(text) // 1024} KB")
    return 0


if __name__ == "__main__":
    sys.exit(main())
