"""Small machine-readable execution report helpers."""
from datetime import datetime, timezone
import json
from pathlib import Path

def write_report(records, path="artifacts/ci-report.json"):
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps({"generated_at": datetime.now(timezone.utc).isoformat(), "commands": records}, indent=2) + "\n", encoding="utf-8")
