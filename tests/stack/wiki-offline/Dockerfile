# The offline wiki reader of a Docker mesh (hugmesh-generator#1607): kiwix-serve, the same
# pinned image as the cluster's specs/cluster/manifests/wiki-kiwix (tests/stack/
# test-wiki-offline-stack.sh checks the pin), plus nginx to pick each request's brand by Host.
# See serve.sh.
FROM ghcr.io/kiwix/kiwix-serve:3.8.2@sha256:e478554a9920412eeb5ce1d73f24e4b28445ebed233187cdd03c623c32be46a5
RUN apk add --no-cache nginx
COPY serve.sh /usr/local/bin/wiki-offline-serve
RUN chmod 0755 /usr/local/bin/wiki-offline-serve
USER 10001:10001
ENTRYPOINT ["/bin/sh", "/usr/local/bin/wiki-offline-serve"]
