'use strict';
// host-map.cjs — make Node resolve the names in SNAP_HOST_RESOLVER the way Chromium does.
//
//   NODE_OPTIONS="--require $PWD/tests/e2e/tools/host-map.cjs" SNAP_HOST_RESOLVER='MAP hugmesh.net 127.0.0.1, MAP *.hugmesh.net 127.0.0.1' ...
//
// `make kind-e2e` reaches the kind lane through https://hugmesh.net:8443 (the door that has no
// Anubis in front of it; the public domain door is gated and answers a browser user agent
// with a proof-of-work page). Chromium takes `MAP host ip` rules via --host-resolver-rules,
// but the API steps run in Node, where hugmesh.net does not resolve without a root-owned
// /etc/hosts edit. This applies the SAME rules to dns.lookup, nothing else: no network call,
// no other name touched, inert when the variable is unset.
const dns = require('node:dns');
const rules = (process.env.SNAP_HOST_RESOLVER || '')
  .split(',').map((r) => r.trim()).filter(Boolean)
  .map((r) => r.match(/^MAP\s+(\S+)\s+(\S+)$/i)).filter(Boolean)
  .map(([, host, ip]) => ({
    ip,
    re: new RegExp('^' + host.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*') + '$', 'i'),
  }));
if (rules.length) {
  const real = dns.lookup;
  dns.lookup = function lookup(hostname, options, callback) {
    if (typeof options === 'function') { callback = options; options = {}; }
    const hit = rules.find((r) => r.re.test(hostname));
    if (!hit) return real.call(dns, hostname, options, callback);
    if (options && options.all) return process.nextTick(callback, null, [{ address: hit.ip, family: 4 }]);
    return process.nextTick(callback, null, hit.ip, 4);
  };

  // Playwright's APIRequestContext resolves through dns.promises.lookup, which the callback
  // form above does not cover: without this its requests went to the REAL hugmesh.net.
  const realP = dns.promises.lookup;
  dns.promises.lookup = async function lookup(hostname, options) {
    const hit = rules.find((r) => r.re.test(hostname));
    if (!hit) return realP.call(dns.promises, hostname, options);
    if (options && options.all) return [{ address: hit.ip, family: 4 }];
    return { address: hit.ip, family: 4 };
  };
}
