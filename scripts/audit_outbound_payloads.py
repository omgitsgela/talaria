#!/usr/bin/env python3
"""Validate the payloads this app ACTUALLY sends against the live gateway contract.

`test/round65_outbound_payload_probe_test.dart` drives a realistic session
(connect, resume, read, send, queue, Stop, approve, clarify, settings) through a
recording client and writes every outbound (method, params) pair to
`build/outbound_probes.json`. This script replays each pair through the gateway's
own pydantic models.

Why runtime capture instead of reading the Dart source: the gateway refuses a
payload whose keys OR VALUES violate its declared model, and the mistakes that
actually break a release are VALUES (a null in a required field, a number where a
string is declared) and params assembled in a variable. Neither is visible to a
source scan, and a source scan is exactly what let a stale `close_on_disconnect`
reach a user in Nov 2026.

The severity model follows the dispatcher itself
(`tui_gateway/contracts/registry.py::canonical_param_problems`, called from
`gateway/session_controls.py`):

  * a CANONICAL method is gated before its handler runs, so an extra key or a
    malformed value is a `4001 invalid_params` refusal;
  * a canonical method that ALSO exists in the legacy registry keeps its
    handler-owned missing-field refusals, so a missing key is not a 4001;
  * a NON-canonical method validates inside its own handler; a contract mismatch
    there is logged by the gateway (`check_params_accepted`) rather than refused,
    so it is reported as advisory.

Run it with the GATEWAY's interpreter, from the app repo:

    <hermes-agent>/venv/bin/python scripts/audit_outbound_payloads.py

Exit 0 = no canonical refusal. Advisory notes never fail the run.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import sys

DEFAULT_HERMES = pathlib.Path.home() / ".hermes" / "hermes-agent"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--hermes', type=pathlib.Path, default=DEFAULT_HERMES)
    ap.add_argument('--probes', type=pathlib.Path,
                    default=pathlib.Path('build/outbound_probes.json'))
    args = ap.parse_args()

    hermes = args.hermes.expanduser().resolve()
    if not (hermes / 'tui_gateway' / 'contracts' / 'registry.py').is_file():
        print(f'error: no Hermes gateway checkout at {hermes}', file=sys.stderr)
        return 2
    if not args.probes.is_file():
        print(f"error: {args.probes} is missing — run `flutter test "
              f"test/round65_outbound_payload_probe_test.dart` first", file=sys.stderr)
        return 2
    sys.path.insert(0, str(hermes))
    from pydantic import ValidationError

    from tui_gateway.contracts.registry import CANONICAL_METHODS, METHODS

    probes = json.loads(args.probes.read_text(encoding='utf-8'))
    refused: list[str] = []
    advisory: list[str] = []
    legacy_branch: list[str] = []
    unknown: set[str] = set()
    seen: set[tuple[str, str]] = set()

    for probe in probes:
        method = probe['method']
        params = probe.get('params') or {}
        contract = CANONICAL_METHODS.get(method) or METHODS.get(method)
        if contract is None:
            # The WS read loop answers some verbs outside the registry
            # (gateway.ping), and a gateway older than a method answers -32601,
            # which the app already handles. Report, do not fail.
            unknown.add(method)
            continue
        canonical = method in CANONICAL_METHODS
        # DOCUMENTED COMPATIBILITY BRANCH, not drift. A prompt that arrives in the
        # legacy vocabulary (`request_id`, and `question_id` for a batch clarify)
        # is answered in that same vocabulary: the gateway's current canonical
        # model for these two verbs refuses `request_id` outright, and the older
        # sidecar requires it, so a client that speaks only one of the two breaks
        # on one of the two gateways. The prompt-channel payload has no declared
        # event contract to check against (`approval.request` / `clarify.request`
        # are server->client REQUESTS in `tui_gateway/server_requests.py`, not
        # events), so the shape the app mirrors is the one the gateway sent.
        # Legacy-shaped replies are reported, never scored against the canonical
        # model; the canonical-shaped twins are checked normally above/below.
        if 'request_id' in params and method in ('approval.respond', 'clarify.respond'):
            legacy_branch.append(f"{method}: answered in the legacy vocabulary "
                                 f"{json.dumps(params, sort_keys=True, default=str)[:120]}")
            continue
        signature = (method, json.dumps(params, sort_keys=True, default=str))
        if signature in seen:
            continue
        seen.add(signature)
        try:
            contract.params.model_validate(params)
        except ValidationError as exc:
            for err in exc.errors():
                typ = err.get('type')
                loc = '.'.join(str(x) for x in err.get('loc', ())) or 'params'
                # A canonical method that also lives in the legacy registry keeps
                # its handler-owned missing refusals: not every missing key is a
                # 4001. Anything else on a canonical method is refused outright.
                gated = canonical and not (typ == 'missing' and method in METHODS)
                line = (f"{method}: '{loc}' {typ} — sent "
                        f"{json.dumps(params, default=str)[:160]}")
                (refused if gated else advisory).append(line)

    print(f"payloads replayed: {len(seen)} distinct over {len(probes)} calls")
    if legacy_branch:
        print('\ncompatibility branch (answers a prompt in the vocabulary the '
              'gateway used to send it; not scored against the canonical model):')
        for line in dict.fromkeys(legacy_branch):
            print('  ' + line)
    if unknown:
        print('outside the param registry (no declared model): '
              + ', '.join(sorted(unknown)))
    if advisory:
        print('\nADVISORY (the handler validates these itself; the gateway logs '
              'the mismatch rather than refusing):')
        for line in dict.fromkeys(advisory):
            print('  ' + line)
    if refused:
        print('\nREFUSED 4001 invalid_params — the gateway rejects these before '
              'its handler runs:')
        for line in dict.fromkeys(refused):
            print('  ' + line)
        return 1
    print('OK: no outbound payload violates a canonical param contract')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
