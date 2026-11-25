# IAST switch (infra-7rog.41). Horizon's entrypoint.sh SOURCES every
# /docker-entrypoint.d/*.sh right before `exec java`, so this is the vendor's own hook:
# no ENTRYPOINT/CMD change, and keytool (SYSTEM_CA_TRUST) has already run without it.
# dd-java-agent is INSTALLED in every image (/opt/iast) but loads only when
# DD_IAST_ENABLED is exactly "true", which only the QA cluster sets. Anything else --
# unset, false, TRUE -- leaves JAVA_TOOL_OPTIONS as given, or unset.
# Sourced, not executed: never exit or exec here.
if [ "${DD_IAST_ENABLED-}" = true ]; then
  JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:+$JAVA_TOOL_OPTIONS }-javaagent:/opt/iast/dd-java-agent.jar"
  export JAVA_TOOL_OPTIONS
fi
