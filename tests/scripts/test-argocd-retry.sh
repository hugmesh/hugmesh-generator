#!/usr/bin/env bash
# Argo CD stops for good after 5 failed syncs of one revision. On a slow first boot that left
# Cassandra, and with it every gateway, uninstalled. An automated app must keep trying.
set -u
cd "$(dirname "$0")/../.." || exit 1
python3 - <<'PY'
import glob, sys, yaml
class L(yaml.SafeLoader): pass
bad, n = [], 0
for p in sorted(glob.glob('specs/cluster/apps/**/*.yaml', recursive=True) + ['specs/cluster/app-of-apps.yaml']):
    for d in yaml.load_all(open(p), L):
        if not isinstance(d, dict) or d.get('kind') not in ('Application', 'ApplicationSet'): continue
        s = d['spec']['template']['spec'] if d['kind'] == 'ApplicationSet' else d['spec']
        s = s.get('syncPolicy') or {}
        if 'automated' not in s: continue
        n += 1; r = s.get('retry') or {}
        if not (r.get('limit', 0) < 0 and r.get('refresh') is True and (r.get('backoff') or {}).get('maxDuration')): bad.append(p)
for p in bad: print('  FAIL', p, 'gives up after a few failed syncs: it needs retry {limit: -1, refresh: true, backoff}')
if n < 90: bad.append('count'); print('  FAIL only', n, 'automated apps found')
print(f'== argocd-retry: {n} automated apps, {len(bad)} problems =='); sys.exit(bool(bad))
PY
