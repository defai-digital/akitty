# Disposable Linux test fixture. Build from the tracked paths in CONTRIBUTING.md.
FROM rust:1.100.1-bookworm@sha256:e8e9a26557403bec5a37ba8b0c3f57ec0992f984ade7dee820071ab418a86b85 AS clients
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openssh-server \
    && rm -f /etc/ssh/ssh_host_* && rm -rf /var/lib/apt/lists/* \
    && useradd -m -s /bin/sh -p '*' akittycheck && mkdir -p /run/sshd
WORKDIR /fixture

FROM clients
COPY Cargo.toml Cargo.lock rust-toolchain.toml ./
COPY crates ./crates
RUN cargo build --locked --release -p akitty-core --bin akitty-workspace \
    && install -m 755 target/release/akitty-workspace /usr/local/bin/akitty-workspace
COPY scripts/workspace-soak.py scripts/workspace-ssh-loopback.py ./
ENTRYPOINT ["python3", "/fixture/workspace-ssh-loopback.py"]
