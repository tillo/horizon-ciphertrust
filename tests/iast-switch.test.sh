#!/bin/sh
# Tests for docker-entrypoint.d/iast.sh, the IAST switch (infra-7rog.41): Horizon's own
# entrypoint SOURCES /docker-entrypoint.d/*.sh just before `exec java`, so this file decides
# whether dd-java-agent loads. It must load ONLY when DD_IAST_ENABLED is exactly "true" (the
# QA cluster); anything else leaves JAVA_TOOL_OPTIONS as given, or unset.
# usage: sh tests/iast-switch.test.sh   (exit 0 = all pass)
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
agent="-javaagent:/opt/iast/dd-java-agent.jar"
fails=0

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# JAVA_TOOL_OPTIONS as `exec java` would see it, after sourcing the switch the way
# entrypoint.sh does (`source "$f"` in the same shell). "<unset>" when absent.
cat > "$tmp/probe.sh" <<'PROBE'
[ "$1" = - ] || export DD_IAST_ENABLED="$1"
[ "$2" = - ] || export JAVA_TOOL_OPTIONS="$2"
. "$3"
# a CHILD process, like `exec java`: only an EXPORTED value reaches it
sh -c 'printf %s "${JAVA_TOOL_OPTIONS-<unset>}"'
PROBE
seen() { # <DD_IAST_ENABLED or -> <JAVA_TOOL_OPTIONS or ->
  env -u DD_IAST_ENABLED -u JAVA_TOOL_OPTIONS sh "$tmp/probe.sh" "$1" "$2" "$here/docker-entrypoint.d/iast.sh"
}
expect() { # <name> <want> <got>
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want [$2] got [$3]"; fails=$((fails+1)); fi
}

expect "off by default: unset stays unset" "<unset>" "$(seen - -)"
expect "off by default: given options untouched" "-Xmx1g" "$(seen - -Xmx1g)"
for v in false TRUE 1 yes ""; do
  expect "only the exact word true switches on (DD_IAST_ENABLED=$v)" "-Xmx1g" "$(seen "$v" -Xmx1g)"
done
expect "on: the agent alone when nothing was set" "$agent" "$(seen true -)"
expect "on: the agent appended to given options" "-Xmx1g $agent" "$(seen true -Xmx1g)"

# Sourced, not executed: it must never exit or exec, or the entrypoint dies before java.
cat > "$tmp/source.sh" <<'SRC'
. "$1"
echo still-here
SRC
out=$(sh "$tmp/source.sh" "$here/docker-entrypoint.d/iast.sh")
expect "sourcing returns to the entrypoint" "still-here" "$out"

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
