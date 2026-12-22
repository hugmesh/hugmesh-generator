"""kind-dns-fix: answer the host's search domain 'lan' with NXDOMAIN inside CoreDNS.

kind nodes inherit the host's resolv.conf (search lan). Every in-cluster lookup then also tries
<name>.lan upstream, and a host resolver that times out instead of answering NXDOMAIN makes libc
lookups fail: nginx pods (look door) died on "host not found in resolver kube-dns..." and apk/helm
fetches failed with "temporary error". Idempotent; run by bootstrap-kind.sh."""
import json, subprocess, sys
ctx = sys.argv[1] if len(sys.argv) > 1 else ""
K = ["kubectl"] + (["--context", ctx] if ctx else []) + ["-n", "kube-system"]
cf = json.loads(subprocess.check_output(K + ["get", "cm", "coredns", "-o", "json"]))["data"]["Corefile"]
if "template ANY ANY lan" in cf:
    print("kind-dns-fix: already applied"); sys.exit(0)
if "    forward . /etc/resolv.conf" not in cf:
    print("kind-dns-fix: Corefile has no 'forward . /etc/resolv.conf' line; left alone"); sys.exit(0)
cf = cf.replace("    forward . /etc/resolv.conf",
                "    template ANY ANY lan {\n        rcode NXDOMAIN\n    }\n    forward . /etc/resolv.conf", 1)
subprocess.check_call(K + ["patch", "cm", "coredns", "--type", "merge", "-p", json.dumps({"data": {"Corefile": cf}})],
                      stdout=subprocess.DEVNULL)
subprocess.check_call(K + ["rollout", "restart", "deploy/coredns"], stdout=subprocess.DEVNULL)
print("kind-dns-fix: applied")
