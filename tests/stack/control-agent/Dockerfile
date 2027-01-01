# hugmesh-control-agent: the Docker lane's narrow control agent (hugmesh-generator#1626).
# The only container of a Docker mesh that mounts the Docker socket. It answers start, stop and
# restart for the services of its OWN compose project, over an internal network that only
# admin-bff shares, behind a bearer token it mints at start. See agent.py.
FROM python:3.13-alpine
COPY agent.py /opt/hugmesh-control-agent/agent.py
EXPOSE 8099
HEALTHCHECK --interval=15s --timeout=3s --retries=5 \
  CMD ["python3", "-c", "import urllib.request;urllib.request.urlopen('http://127.0.0.1:8099/healthz',timeout=2)"]
ENTRYPOINT ["python3", "-I", "/opt/hugmesh-control-agent/agent.py"]
