#!/bin/sh
# The converter behind "Go live" (container owncast-ingest): takes the recording that a
# browser sends (WebM or MP4, joined into one upload by owncast-bff-api) and feeds it to the
# streaming server, which only speaks RTMP. It holds the stream key, so nothing else has to.
# The Kubernetes manifests and tests/stack/compose.local.yaml both run this file.
#
# ffmpeg takes ONE upload and ends with it; the loop then listens for the next. Nothing may
# open port 9000 just to look (a health check would use up the turn).
#
# What arrives is a member's upload: only the two formats browsers record are read, and over
# this connection only. Otherwise a playlist posing as a recording could name other files or
# addresses, and ffmpeg would put them on air.
set -u
if [ -z "${OWNCAST_STREAM_KEY:-}" ]; then
  echo "owncast-ingest: OWNCAST_STREAM_KEY is empty. Local stack: tests/stack/gen-media-keys-env.sh makes one; a cluster: scripts/gen-cluster-secrets.sh." >&2
  exit 1
fi
trap 'kill "${child:-}" 2>/dev/null; exit 0' TERM INT
while :; do
  ffmpeg -hide_banner -loglevel error -nostdin -fflags +genpts \
    -protocol_whitelist http,tcp -format_whitelist matroska,webm,mov,mp4 -listen 1 -i "http://${OWNCAST_INGEST_LISTEN:-0.0.0.0}:9000/live" \
    -map 0:v:0 -map 0:a:0? \
    -c:v libx264 -preset veryfast -tune zerolatency -pix_fmt yuv420p -r 30 -g 60 \
    -b:v 2500k -maxrate 2500k -bufsize 5000k -c:a aac -b:a 128k -ar 48000 \
    -f flv "rtmp://${OWNCAST_RTMP_HOST:-owncast}:1935/live/${OWNCAST_STREAM_KEY}" 2>&1 \
    | sed "s/${OWNCAST_STREAM_KEY}/<stream key>/g" &
  child=$!
  wait "${child}"
  sleep 0.5
done
