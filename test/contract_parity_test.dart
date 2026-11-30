import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Every outbound RPC must stay inside the gateway's declared param set.
///
/// The Hermes gateway declares its wire contract in Python
/// (`tui_gateway/contracts/`), and a canonical gateway enforces it: an unknown
/// or missing key answers `4001 invalid_params` before the handler runs, so one
/// stale key in this app is a feature that silently dies the next time the
/// gateway is updated. That is exactly how sign-in broke in Nov 2026
/// (`session.create` + `close_on_disconnect`), which is why this guard exists.
///
/// This covers OUTBOUND params. The other half — the reply keys the app READS —
/// is checked by `scripts/check_result_shapes.py`, which runs against a Hermes
/// checkout (it needs the gateway's pydantic models, so it cannot live here).
/// Run both after a gateway update; see `scripts/gen_contract_fixture.py` for
/// how the fixture is produced.
///
/// `test/data/gateway_contract_params.json` is generated from the gateway
/// checkout, not hand-written:
///
///   hermes-agent/venv/bin/python scripts/gen_contract_fixture.py \
///       --out /home/angela/talaria/test/data/gateway_contract_params.json
///
/// The fixture lists the methods this app calls. Adding a NEW outbound method
/// fails this test on purpose: the call has to be vetted against the live
/// contract and the fixture regenerated, rather than discovered by the user.
const _fixturePath = 'test/data/gateway_contract_params.json';

/// Keys the app may send ONLY on the legacy (pre-canonical sidecar) path, where
/// it branches on the shape the gateway actually published. Every entry here is
/// a deliberate compatibility branch, not drift.
const _legacyOnlyAllowed = <String, Set<String>>{
  'approval.respond': {'request_id'},
  'clarify.respond': {'request_id', 'question_id'},
};

/// Methods the gateway answers OUTSIDE the param-contract registry, so they
/// have no declared key set to check against (verified in the gateway source).
const _answeredOutsideTheRegistry = <String>{
  'gateway.ping', // the WS read loop answers it: tui_gateway/ws.py:716
};

class _CallSite {
  _CallSite(this.method, this.keys, this.file);
  final String method;
  final Set<String> keys;
  final String file;
}

/// Top-level map keys of every `request('method', { ... })` in `lib/`.
List<_CallSite> scanCallSites(String root) {
  final out = <_CallSite>[];
  final callRe = RegExp(r"\brequest\(\s*\n?\s*'([a-z0-9_.]+)'\s*,");
  final keyRe = RegExp(r"^([a-z_0-9.]+)\s*:");
  final colonAfter = RegExp(r'^\s*:');
  for (final entry in Directory(root).listSync(recursive: true)) {
    if (entry is! File || !entry.path.endsWith('.dart')) continue;
    final src = entry.readAsStringSync();
    for (final m in callRe.allMatches(src)) {
      final brace = src.indexOf('{', m.end - 1);
      if (brace < 0) continue;
      var depth = 0, end = brace;
      for (var i = brace; i < src.length; i++) {
        if (src[i] == '{') {
          depth++;
        } else if (src[i] == '}') {
          depth--;
          if (depth == 0) {
            end = i;
            break;
          }
        }
      }
      final body = src.substring(brace + 1, end);
      final keys = <String>{};
      var d = 0;
      for (var k = 0; k < body.length; k++) {
        final c = body[k];
        if (c == '{' || c == '[' || c == '(') {
          d++;
        } else if (c == '}' || c == ']' || c == ')') {
          d--;
        } else if (d == 0 && (c == "'" || c == '"')) {
          final close = body.indexOf(c, k + 1);
          if (close < 0) break;
          final name = body.substring(k + 1, close);
          final rest = body.substring(close + 1);
          if (colonAfter.hasMatch(rest)) {
            keys.add(name);
          }
          k = close;
        } else if (d == 0) {
          final mm = keyRe.matchAsPrefix(body, k);
          if (mm != null && (k == 0 || ' ,\n'.contains(body[k - 1]))) {
            final name = mm.group(1)!;
            if (name != 'case' && name != 'default' && name != 'return') {
              keys.add(name);
            }
            k += mm.end - mm.start - 1;
          }
        }
      }
      out.add(_CallSite(m.group(1)!, keys, entry.path));
    }
  }
  return out;
}

void main() {
  group('outbound params match the gateway contract', () {
    final file = File(_fixturePath);
    test('the contract fixture is present', () {
      expect(file.existsSync(), isTrue,
          reason: '$_fixturePath is generated from the gateway; regenerate it '
              'rather than deleting the guard');
    });

    test('every request() call site sends only keys the gateway accepts', () {
      final data = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      final methods = data['methods'] as Map<String, dynamic>;
      final sites = scanCallSites('lib');
      expect(sites, isNotEmpty,
          reason: 'the scanner found no call sites, so the guard is broken');

      for (final site in sites) {
        final declared = methods[site.method];
        if (declared == null) {
          fail('${site.file} calls ${site.method}, which the contract fixture '
              'does not declare. Vet it against the live gateway and '
              'regenerate the fixture.');
        }
        final entry = declared as Map<String, dynamic>;
        if (entry['canonical'] == null && entry['legacy'] == null) {
          expect(_answeredOutsideTheRegistry.contains(site.method), isTrue,
              reason: '${site.method} is not in the gateway contract registry '
                  'and is not a known registry-external verb — check the '
                  'gateway before relying on it');
          continue;
        }
        final canonical = (entry['canonical'] as List?)?.cast<String>() ?? [];
        final legacy = (entry['legacy'] as List?)?.cast<String>() ?? [];
        // A canonical method is enforced as a closed set by the gateway, so the
        // canonical key set is the bar; legacy-only keys are allowed only where
        // this app has a deliberate compatibility branch.
        final allowed = <String>{
          ...(canonical.isNotEmpty ? canonical : legacy),
          ..._legacyOnlyAllowed[site.method] ?? const <String>{},
        };
        final offending = site.keys.difference(allowed);
        expect(offending, isEmpty,
            reason: '${site.method}: ${offending.join(', ')} is not in the '
                'gateway contract for that method '
                '(canonical=${canonical.join(', ')}) — the gateway answers '
                '4001 invalid_params and the feature dies');
      }
    });
  });
}
