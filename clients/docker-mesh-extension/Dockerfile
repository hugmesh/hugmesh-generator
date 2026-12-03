# HugMesh mesh-extension node: a Kubernetes worker in Docker that joins an existing mesh
# over its tailnet, with sealed KEYS, encrypted state, a verified admin login and an
# optional GPU share for edge AI. See docs/MESH-EXTENSION.md.
#
# The base is a kind node image (systemd + containerd + kubelet + kubeadm). A kubelet may
# be at most three minor versions OLDER than the mesh's control plane and never newer;
# kubeadm join's KubeletVersion preflight refuses a mismatch. Build with the base that
# matches your mesh:
#   docker build --build-arg KIND_NODE_IMAGE=kindest/node:v1.31.4 -t hugmesh/mesh-extension .
ARG KIND_NODE_IMAGE=kindest/node:v1.31.4
ARG TAILSCALE_IMAGE=tailscale/tailscale:stable
# the same Ollama the mesh's edge-ai service pins (specs/cluster/manifests/edge-ai)
ARG OLLAMA_IMAGE=ollama/ollama:0.40.0

FROM ${TAILSCALE_IMAGE} AS tailscale
FROM ${OLLAMA_IMAGE} AS ollama

FROM ${KIND_NODE_IMAGE}
# gocryptfs + fuse3: the encrypted state volume. python3: the role gate and the options.
# openssl, tar: the sealed KEYS. curl, ca-certificates: the Casdoor login.
RUN apt-get update \
 && apt-get install -y --no-install-recommends gocryptfs fuse3 python3 openssl tar curl ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY --from=tailscale /usr/local/bin/tailscale /usr/local/bin/tailscaled /usr/local/bin/
COPY --from=ollama /usr/bin/ollama /usr/local/bin/ollama
COPY --from=ollama /usr/lib/ollama /usr/lib/ollama

COPY lib/ /usr/local/lib/hugmesh-extension/lib/
COPY extension-node.sh /usr/local/lib/hugmesh-extension/extension-node.sh
# hugmesh-ollama is not enabled: the join phase starts it, only when the GPU throttle took
COPY systemd/tailscaled.service systemd/hugmesh-extension-join.service systemd/hugmesh-ollama.service /etc/systemd/system/
COPY hugmesh-extension-entrypoint /usr/local/bin/hugmesh-extension-entrypoint
RUN chmod 0755 /usr/local/lib/hugmesh-extension/extension-node.sh /usr/local/bin/hugmesh-extension-entrypoint \
 && systemctl enable tailscaled.service hugmesh-extension-join.service

# The MPS control binary comes from the host's NVIDIA driver through the container toolkit
# (--gpus): ask for the compute and utility capabilities so it is mounted.
ENV NVIDIA_DRIVER_CAPABILITIES=compute,utility

# /var/lib/hugmesh-state: the encrypted state (ciphertext only). /var/lib/containerd: images.
# /var/lib/hugmesh-ollama: model weights (public files, kept across restarts).
VOLUME ["/var/lib/hugmesh-state", "/var/lib/containerd", "/var/lib/hugmesh-ollama"]
ENTRYPOINT ["/usr/local/bin/hugmesh-extension-entrypoint"]
