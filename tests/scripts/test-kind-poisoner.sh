#!/usr/bin/env bash
# Offline pin for scripts/kind-poisoner.sh: the kind-only adaptation of the media-poisoner
# manifests, and that `make kind-up` reaches it when the media add-on is selected.
set -uo pipefail
cd "$(dirname "$0")/../.."
pass=0; fail=0
ok() { pass=$((pass+1)); }
no() { fail=$((fail+1)); echo "FAIL $1"; }
chk() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then ok; else no "${what}"; fi; }

command -v kubectl >/dev/null && python3 -c 'import yaml' 2>/dev/null || { echo "SKIP: needs kubectl + PyYAML"; exit 0; }
out="$(bash scripts/kind-poisoner.sh render 2>&1)" || { echo "FAIL render: ${out}" | head -3; exit 1; }
echo "${out}" > "${TMPDIR:-/tmp}/kp-render.$$"
py() { python3 - "${TMPDIR:-/tmp}/kp-render.$$" "$@"; }
chk "bash -n" bash -n scripts/kind-poisoner.sh
chk "no POISON_TLS_* env left (the BFF URL is plain http)" py <<'PY'
import sys,yaml
d=[x for x in yaml.safe_load_all(open(sys.argv[1])) if x and x['kind']=='Deployment'][0]
env=[e['name'] for c in d['spec']['template']['spec']['containers'] for e in c['env']]
sys.exit(0 if not [e for e in env if e.startswith('POISON_TLS_')] else 1)
PY
chk "pki mount and volume removed" py <<'PY'
import sys,yaml
d=[x for x in yaml.safe_load_all(open(sys.argv[1])) if x and x['kind']=='Deployment'][0]
s=d['spec']['template']['spec']
bad=[m for c in s['containers'] for m in c.get('volumeMounts',[]) if m['name']=='pki']+[v for v in s.get('volumes',[]) if v['name']=='pki']
sys.exit(0 if not bad else 1)
PY
chk "POISON_BACKEND=cpu forced" py <<'PY'
import sys,yaml
d=[x for x in yaml.safe_load_all(open(sys.argv[1])) if x and x['kind']=='Deployment'][0]
e={x['name']:x.get('value') for c in d['spec']['template']['spec']['containers'] for x in c['env']}
sys.exit(0 if e.get('POISON_BACKEND')=='cpu' else 1)
PY
chk "no imagePullSecrets, IfNotPresent (kind loads the image)" py <<'PY'
import sys,yaml
d=[x for x in yaml.safe_load_all(open(sys.argv[1])) if x and x['kind']=='Deployment'][0]
s=d['spec']['template']['spec']
ok='imagePullSecrets' not in s and all(c['imagePullPolicy']=='IfNotPresent' for c in s['containers']+s.get('initContainers',[]))
sys.exit(0 if ok else 1)
PY
chk "the Service and PVC are still rendered" py <<'PY'
import sys,yaml
k={x['kind'] for x in yaml.safe_load_all(open(sys.argv[1])) if x}
sys.exit(0 if {'Service','PersistentVolumeClaim','Deployment'}<=k else 1)
PY
chk "Makefile has kind-poisoner, -down, -status, -check" bash -c 'for t in kind-poisoner kind-poisoner-down kind-poisoner-status kind-poisoner-check; do grep -q "^$t:" Makefile || exit 1; done'
chk "kind-up runs the script when media or all is selected" bash -c 'grep -q "media,\*|\*,all,\*) bash scripts/kind-poisoner.sh up" Makefile'
rm -f "${TMPDIR:-/tmp}/kp-render.$$"
echo "test-kind-poisoner: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
