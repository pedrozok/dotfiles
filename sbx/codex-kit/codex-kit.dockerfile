# syntax=docker/dockerfile:1
FROM busybox:stable@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 AS build
COPY files/home/ /out/home/agent/
# The spec forbids a mixin from shipping /home owned by anyone but root or
# /home/agent owned by anyone but uid 1000.
RUN mkdir -p /out/usr/local/share/codex-kit \
 && mv /out/home/agent/.codex/config.toml /out/usr/local/share/codex-kit/config.toml \
 && chown -R 0:0 /out \
 && chown -R 1000:1000 /out/home/agent

FROM scratch
COPY --from=build /out/ /
