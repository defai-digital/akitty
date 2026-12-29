# Disposable Linux test fixture. Build from the tracked paths in CONTRIBUTING.md.
FROM rust:1.101.0-bookworm@sha256:2c873f08f668851095c2df73442a1a3097ba696d5a3ad46b05b52b69cf6b2e19 AS clients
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
