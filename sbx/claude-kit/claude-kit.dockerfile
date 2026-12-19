# syntax=docker/dockerfile:1
FROM busybox:stable@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 AS build
COPY files/home/ /out/home/agent/
# skills/ doubles as the host's ~/.claude/skills: claude.ai syncs and trashes
# skills there and `rex skill setup` installs a stub for a CLI the sandbox lacks.
RUN rm -rf /out/home/agent/.claude/skills/synced \
  /out/home/agent/.claude/skills/.trash \
  /out/home/agent/.claude/skills/rex
# The spec forbids a mixin from shipping /home owned by anyone but root or
# /home/agent owned by anyone but uid 1000.
RUN mkdir -p /out/usr/local/share/claude-kit \
 && mv /out/home/agent/.claude/settings.json /out/usr/local/share/claude-kit/settings.json \
 && chown -R 0:0 /out \
 && chown -R 1000:1000 /out/home/agent

FROM scratch
COPY --from=build /out/ /
