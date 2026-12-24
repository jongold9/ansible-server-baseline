# Runs Ansible and the linters, and plays the other machines on the network.
FROM python:3.14.11-slim-trixie@sha256:6d1ef73b35eb9aa9e2e268517bc82e2e8ec7a74dbac397b46c70b020331084d0
RUN apt-get update \
    && apt-get install -y --no-install-recommends curl git openssh-client sshpass \
    && rm -rf /var/lib/apt/lists/*
COPY requirements.txt requirements-dev.txt requirements.yml /tmp/
RUN pip install --no-cache-dir -r /tmp/requirements-dev.txt \
    && ansible-galaxy collection install -r /tmp/requirements.yml
WORKDIR /repo
CMD ["sleep", "infinity"]
