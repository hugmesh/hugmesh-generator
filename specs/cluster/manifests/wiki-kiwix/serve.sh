#!/bin/sh
# serve.sh — the offline wiki reader (hugmesh-generator#1607): one kiwix-serve per brand, each
# given ONLY that brand's snapshot, behind one nginx that picks the brand by Host. The same file
# runs a Docker mesh's reader (tests/stack/wiki-offline/, one container, WIKI_OFFLINE_ROLE=all) and
# a cluster's (specs/cluster/manifests/wiki-kiwix/, a byte-equal copy: the kiwix-serve container
# runs it as WIKI_OFFLINE_ROLE=kiwix and the nginx container beside it as WIKI_OFFLINE_ROLE=door;
# they share the pod's loopback).
#
# WHICH BRAND. The same host map the gateways use for sign-in, APP_TENANCY_HOSTS
# ("host=brand,host=brand"): a listed host reads that brand's snapshot, every other host reads
# the "default" brand's (a single-sign-in mesh's only brand). The fe-gateway checks the wiki role
# and that the token belongs to the Host's brand before it forwards here (PreserveHostHeader).
# A brand is served from <snapshots>/<brand>/current.zim, the link the snapshot job swaps.
#
# DOWNLOAD. /wiki/offline/download hands a member the Host's brand's current.zim as a file, for
# a reader app on their own device (#1607 item 5). It sits behind the same fe-gateway route and
# wiki-role check as the reader, so it is audience-checked the same way. Before the brand's first
# snapshot it answers 503 like the reader.
#
# HEALTH. A second port, 8081, answers /ready/<brand>: 2xx or 3xx when it is serving, not_built
# (404, no snapshot yet), down (503, a snapshot is there but its kiwix-serve does not answer) or
# unknown_brand (404). Only wiki-bff may reach it (its NetworkPolicy), for the admin console's
# Offline wiki page. It serves no page.
#
# A NEW SNAPSHOT. kiwix-serve opens its file once. Every 30 s this looks at each brand's link;
# a brand whose link appeared or changed has its kiwix-serve started again on the new file.
# Before a brand's first snapshot, nginx answers 503 for it.
set -eu

SNAPSHOTS="${WIKI_OFFLINE_SNAPSHOTS:-/snapshots}"
RUN="${WIKI_OFFLINE_RUN:-/tmp/wiki-offline}"
mkdir -p "${RUN}/nginx"

brands="default"
map=""
OLD_IFS="${IFS}"; IFS=','
for pair in ${APP_TENANCY_HOSTS:-}; do
  case "${pair}" in *=*) ;; *) continue ;; esac
  host="$(printf '%s' "${pair%%=*}" | sed 's/^ *//; s/ *$//' | tr 'A-Z' 'a-z')"
  brand="$(printf '%s' "${pair#*=}" | sed 's/^ *//; s/ *$//')"
  printf '%s' "${host}" | grep -Eq '^[a-z0-9.-]+$' || continue
  printf '%s' "${brand}" | grep -Eq '^[a-z0-9][a-z0-9.-]{0,62}$' || continue
  map="${map}        ${host} b_${brand};
"
  case " ${brands} " in *" ${brand} "*) ;; *) brands="${brands} ${brand}" ;; esac
done
IFS="${OLD_IFS}"

port_of() { # the loopback port of brand number $1 (0-based)
  echo $((9100 + $1))
}

upstreams=""
n=0
for b in ${brands}; do
  upstreams="${upstreams}        b_${b} 127.0.0.1:$(port_of ${n});
"
  n=$((n + 1))
done

cat > "${RUN}/nginx/nginx.conf" <<CONF
worker_processes 1;
pid ${RUN}/nginx/nginx.pid;
error_log /dev/stderr warn;
events { worker_connections 256; }
http {
    access_log off;
    client_body_temp_path ${RUN}/nginx/body;
    proxy_temp_path ${RUN}/nginx/proxy;
    fastcgi_temp_path ${RUN}/nginx/fastcgi;
    uwsgi_temp_path ${RUN}/nginx/uwsgi;
    scgi_temp_path ${RUN}/nginx/scgi;
    # Every value carries a b_ prefix, so no brand can collide with a map keyword ("default").
    map \$host \$wiki_brand {
        default b_default;
${map}    }
    map \$wiki_brand \$wiki_upstream {
        default "";
${upstreams}    }
    # The brand's own name (its b_ prefix off), for its snapshot folder.
    map \$wiki_brand \$wiki_brand_name {
        default "";
        "~^b_(?<name>[a-z0-9][a-z0-9.-]*)\$" \$name;
    }
    # The health port's brand, from its address.
    map "b_\$ready_brand" \$ready_upstream {
        default "";
${upstreams}    }
    sendfile on;
    server {
        listen 8080;
        location = /healthz { return 200 "ok\n"; }
        location /wiki/offline/ {
            if (\$wiki_upstream = "") { return 404; }
            proxy_pass http://\$wiki_upstream;
            proxy_set_header Host \$host;
            proxy_intercept_errors on;
            error_page 502 503 504 =503 /wiki-offline-not-ready;
        }
        location = /wiki/offline/download {
            if (\$wiki_brand_name = "") { return 404; }
            if (!-f ${SNAPSHOTS}/\$wiki_brand_name/current.zim) { return 503 "This domain's offline wiki is not built yet.\n"; }
            alias ${SNAPSHOTS}/\$wiki_brand_name/current.zim;
            default_type application/octet-stream;
            add_header Content-Disposition 'attachment; filename="wiki-\$wiki_brand_name.zim"';
            add_header Cache-Control "private, no-store" always;
            add_header X-Content-Type-Options nosniff always;
        }
        location = /wiki-offline-not-ready {
            internal;
            default_type text/plain;
            return 503 "This domain's offline wiki is not built yet.\n";
        }
        location / { return 404; }
    }
    server {
        listen 8081;
        default_type text/plain;
        location = /healthz { return 200 "ok\n"; }
        location ~ "^/ready/(?<ready_brand>[a-z0-9][a-z0-9.-]{0,62})\$" {
            if (\$ready_upstream = "") { return 404 "unknown_brand\n"; }
            if (!-f ${SNAPSHOTS}/\$ready_brand/current.zim) { return 404 "not_built\n"; }
            proxy_pass http://\$ready_upstream/wiki/offline/;
            proxy_connect_timeout 2s;
            proxy_read_timeout 5s;
            proxy_intercept_errors on;
            error_page 400 401 403 404 500 502 503 504 =503 /wiki-offline-down;
        }
        location = /wiki-offline-down {
            internal;
            return 503 "down\n";
        }
        location / { return 404; }
    }
}
CONF

# The test (tests/stack/test-wiki-offline-stack.sh) stops here and reads the file.
[ "${WIKI_OFFLINE_CONFIG_ONLY:-0}" = 1 ] && exit 0

ROLE="${WIKI_OFFLINE_ROLE:-all}"
case "${ROLE}" in
  door) exec nginx -e stderr -p "${RUN}/nginx" -c "${RUN}/nginx/nginx.conf" -g "daemon off;" ;;
  all)  nginx -e stderr -p "${RUN}/nginx" -c "${RUN}/nginx/nginx.conf" -g "daemon off;" &
        NGINX=$! ;;
  kiwix) NGINX="" ;;
  *) echo "[wiki-offline] unknown WIKI_OFFLINE_ROLE ${ROLE}" >&2; exit 2 ;;
esac
alive() { [ -z "${NGINX}" ] || kill -0 "${NGINX}" 2>/dev/null; }

start_brand() { # brand port
  kiwix-serve --address=127.0.0.1 --port="$2" --urlRootLocation=/wiki/offline "${SNAPSHOTS}/$1/current.zim" &
  echo $! > "${RUN}/$1.pid"
  readlink "${SNAPSHOTS}/$1/current.zim" > "${RUN}/$1.served"
  echo "[wiki-offline] serving $1 from $(cat "${RUN}/$1.served")"
}

stop_brand() { # brand
  if [ -s "${RUN}/$1.pid" ]; then kill "$(cat "${RUN}/$1.pid")" 2>/dev/null || true; fi
  rm -f "${RUN}/$1.pid" "${RUN}/$1.served"
}

while alive; do
  n=0
  for b in ${brands}; do
    port="$(port_of ${n})"; n=$((n + 1))
    link="${SNAPSHOTS}/${b}/current.zim"
    if [ ! -e "${link}" ]; then
      stop_brand "${b}"; continue
    fi
    if [ ! -s "${RUN}/${b}.served" ] || [ "$(readlink "${link}")" != "$(cat "${RUN}/${b}.served")" ] \
       || ! kill -0 "$(cat "${RUN}/${b}.pid" 2>/dev/null || echo 0)" 2>/dev/null; then
      stop_brand "${b}"
      start_brand "${b}" "${port}"
    fi
  done
  sleep "${WIKI_OFFLINE_POLL_SECONDS:-30}"
done
echo "[wiki-offline] nginx stopped" >&2
exit 1
