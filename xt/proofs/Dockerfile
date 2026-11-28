FROM scratch AS archive-amd64
ADD --checksum=sha256:47bf4bbd78f70c2e9670598ab7124d92b6efb7330ff33e5fbb4030f6fd72e4e4 https://github.com/leanprover/lean4/releases/download/v4.34.1/lean-4.34.1-linux.tar.zst /lean.tar.zst
FROM scratch AS archive-arm64
ADD --checksum=sha256:fdb974c2cdb4627e090d5d4007b913e09d13c4868720fb5594e22808b3de9e37 https://github.com/leanprover/lean4/releases/download/v4.34.1/lean-4.34.1-linux_aarch64.tar.zst /lean.tar.zst

FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends perl-modules-5.36=5.36.0-7+deb12u4 zstd=1.5.4+dfsg2-5+deb12u1 && rm -rf /var/lib/apt/lists/*
ENV PATH="/opt/lean/bin:${PATH}"

FROM runtime AS proof-amd64
RUN --mount=from=archive-amd64,target=/archive mkdir /opt/lean \
    && tar --zstd --extract --file /archive/lean.tar.zst --strip-components=1 --directory /opt/lean

FROM runtime AS proof-arm64
RUN --mount=from=archive-arm64,target=/archive mkdir /opt/lean \
    && tar --zstd --extract --file /archive/lean.tar.zst --strip-components=1 --directory /opt/lean
