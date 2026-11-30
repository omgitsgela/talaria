#!/usr/bin/env python3
"""Regenerate Talaria's gateway contract fixture from a Hermes checkout.

Run with the GATEWAY's interpreter (it needs the gateway's pydantic models):

    <hermes-agent>/venv/bin/python scripts/gen_contract_fixture.py \
        --out test/data/gateway_contract_params.json

The fixture is what `test/contract_parity_test.dart` checks this app's outbound
RPCs against. A canonical Hermes gateway refuses an unknown or missing param key
with `4001 invalid_params` before the handler ever runs, so a key this app keeps
sending after a gateway update is a dead feature -- `session.create` +
`close_on_disconnect` broke sign-in that way in Nov 2026.

`--hermes` defaults to the checkout on this machine; pass it explicitly so a
missing checkout is an error rather than a stale fixture.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

DEFAULT_HERMES = pathlib.Path.home() / ".hermes" / "hermes-agent"


def app_called_methods(root: pathlib.Path) -> list[str]:
    """Method names this app sends over the WebSocket."""
    found: set[str] = set()
    call = re.compile(r"\brequest\(\s*\n?\s*'([a-z0-9_.]+)'\s*,")
    for path in root.rglob("*.dart"):
        found.update(call.findall(path.read_text(encoding="utf-8")))
    return sorted(found)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--hermes", type=pathlib.Path, default=DEFAULT_HERMES)
    ap.add_argument("--app", type=pathlib.Path, default=pathlib.Path.cwd())
    ap.add_argument("--out", type=pathlib.Path, required=True)
    args = ap.parse_args()

    hermes = args.hermes.expanduser().resolve()
    if not (hermes / "tui_gateway" / "contracts" / "registry.py").is_file():
        print(f"error: no Hermes gateway checkout at {hermes}", file=sys.stderr)
        return 2
    sys.path.insert(0, str(hermes))
    try:
        from tui_gateway.contracts.registry import CANONICAL_METHODS, METHODS
    except Exception as exc:  # noqa: BLE001 - report, do not traceback
        print(f"error: cannot import the gateway contracts from {hermes}: {exc}",
              file=sys.stderr)
        return 2

    out = {
        "_note": "Generated from the Hermes gateway wire contracts "
                 "(tui_gateway/contracts). Do not hand-edit.",
        "_generated_from": hermes.name,
        "methods": {},
    }
    for name in app_called_methods(args.app / "lib"):
        canonical, legacy = CANONICAL_METHODS.get(name), METHODS.get(name)
        if canonical is None and legacy is None:
            out["methods"][name] = {"canonical": None, "legacy": None,
                                    "_unknown_to_gateway": True}
            continue
        entry = {
            "canonical": sorted(canonical.params.model_fields) if canonical else None,
            "legacy": sorted(legacy.params.model_fields) if legacy else None,
        }
        if canonical is not None:
            entry["canonical_required"] = sorted(
                f for f, info in canonical.params.model_fields.items() if info.is_required())
        out["methods"][name] = entry

    dest = args.out.expanduser()
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(json.dumps(out, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    unknown = [n for n, e in out["methods"].items() if e.get("_unknown_to_gateway")]
    print(f"wrote {dest} ({len(out['methods'])} methods)")
    if unknown:
        print("unknown to the gateway: " + ", ".join(unknown))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
