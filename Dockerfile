# Custom Evertrust Horizon image that adds a `ciphertrust://` Tink vault master-key scheme.
#
# The build stage compiles the hook jar against the exact TinkKeyset shipped in the target
# Horizon image, then patches TinkKeyset.$init$ so a `ciphertrust://` master key routes to
# ch.tillo.tink:tink-ciphertrust. Every other master-key scheme (aws-kms/gcp-kms/pkcs11/
# plaintext) is left byte-for-byte unchanged. Patching happens in the build stage because the
# Horizon runtime image ships no JDK tools (`jar`/`javap` are unavailable there); the final
# stage is COPY-only.

ARG HORIZON_IMAGE=registry.evertrust.io/horizon
# The ONE place the Horizon version lives: CI reads it from here for the image tags, and
# Renovate moves it (fleet's renovate job carries the registry.evertrust.io login).
ARG HORIZON_VERSION=2.12.2

# ---- stage 1: the target Horizon image ----
FROM ${HORIZON_IMAGE}:${HORIZON_VERSION} AS horizon

# ---- stage 2: build the hook jar, patch TinkKeyset, verify ----
FROM maven:3.10-eclipse-temurin-21 AS build
ARG HORIZON_VERSION
WORKDIR /build
# The glob matches both the app jar and its -assets sibling; select the one that actually
# contains models.tink.TinkKeyset (content-checked, not name-guessed).
COPY --from=horizon /horizon/lib/fr.evertrust.horizon-*.jar /build/horizon-jars/
RUN set -eux; \
    HJAR=""; \
    for j in /build/horizon-jars/*.jar; do \
        if jar tf "$j" | grep -qx 'models/tink/TinkKeyset.class'; then HJAR="$j"; fi; \
    done; \
    test -n "$HJAR"; \
    cp "$HJAR" /build/horizon.jar
COPY ci_settings.xml pom.xml ./
COPY src ./src
# The optional CI_JOB_TOKEN buildkit secret lets Maven also consult the extension's GitLab package
# registry (for unreleased versions); without it the dependency resolves from Maven Central.
RUN --mount=type=secret,id=ci_job_token,env=CI_JOB_TOKEN \
    mvn -B --no-transfer-progress -s ci_settings.xml -Dhorizon.jar=/build/horizon.jar \
        -Dhorizon.version="${HORIZON_VERSION}" package
# The provided jars are compiled against, never shipped: Horizon's own copy is what runs. Fail
# the build unless pom.xml names exactly the versions this image ships in /horizon/lib, so a
# HORIZON_VERSION bump that moves one of them cannot build until the pom follows.
COPY --from=horizon /horizon/lib/ /build/horizon-lib/
COPY check-provided-jars.sh ./
RUN --mount=type=secret,id=ci_job_token,env=CI_JOB_TOKEN \
    mvn -B -q --no-transfer-progress -s ci_settings.xml -Dhorizon.jar=/build/horizon.jar \
        -Dhorizon.version="${HORIZON_VERSION}" dependency:list -DincludeScope=provided \
        -DexcludeTransitive=true -DoutputFile=/build/provided.txt \
 && sh check-provided-jars.sh /build/provided.txt /build/horizon-lib
# Patch $init$, then fail the build unless the patched class actually carries the hook call.
RUN set -eux; \
    mkdir -p /build/patch/orig; \
    (cd /build/patch/orig && jar xf /build/horizon.jar models/tink/TinkKeyset.class); \
    HOOK_JAR="$(ls /build/target/horizon-ciphertrust-hook-*.jar)"; \
    JAVASSIST_JAR="$(ls /build/target/deps/javassist-*.jar)"; \
    java -cp "/build/horizon.jar:$HOOK_JAR:$JAVASSIST_JAR" \
        ch.tillo.tink.ciphertrust.horizon.PatchTinkKeyset \
        /build/patch/orig/models/tink/TinkKeyset.class /build/patched; \
    test -f /build/patched/models/tink/TinkKeyset.class; \
    javap -p -c -classpath /build/patched models.tink.TinkKeyset \
        | grep -q 'HorizonCipherTrustHook.tryInstall' \
        || { echo 'ERROR: TinkKeyset patch did not apply'; exit 1; }

# IAST tracer (infra-7rog.41): dd-java-agent (Apache-2.0), installed in every image, loaded
# ONLY by docker-entrypoint.d/iast.sh when DD_IAST_ENABLED=true (the QA cluster). Pinned by
# version AND SHA-256 -- the same pin as mdapi/keycloak's.
# renovate: datasource=maven depName=com.datadoghq:dd-java-agent
ARG DD_JAVA_AGENT_VERSION=1.70.0
ARG DD_JAVA_AGENT_SHA256=b9d5b62b74fc9cbbd9234fb9a1d1d6d7dade209349794d267d74d865a0774bb3
RUN mkdir -p /build/iast && \
    curl -fsSL --retry 3 --retry-delay 5 -o /build/iast/dd-java-agent.jar \
      "https://repo1.maven.org/maven2/com/datadoghq/dd-java-agent/${DD_JAVA_AGENT_VERSION}/dd-java-agent-${DD_JAVA_AGENT_VERSION}.jar" && \
    printf '%s  %s\n' "${DD_JAVA_AGENT_SHA256}" /build/iast/dd-java-agent.jar | sha256sum -c -

# ---- stage 3: the patched Horizon image (COPY-only) ----
FROM ${HORIZON_IMAGE}:${HORIZON_VERSION}

# 1. Extension + hook on the wildcard classpath (lib/*). Horizon already ships the other
#    runtime deps (tink 1.21.0, gson 2.13.2).
COPY --from=build /build/target/deps/tink-ciphertrust-*.jar /horizon/lib/
COPY --from=build /build/target/horizon-ciphertrust-hook-*.jar /horizon/lib/

# 2. The patched class goes in etc/, which precedes lib/* on the classpath
#    (java ... -cp etc/:lib/*), so it deterministically shadows the vendor one.
COPY --from=build /build/patched/models/tink/TinkKeyset.class /horizon/etc/models/tink/TinkKeyset.class

# 3. The IAST switch. Horizon's entrypoint.sh sources /docker-entrypoint.d/*.sh just before
#    `exec java`, so ENTRYPOINT/CMD stay the vendor's. Root-owned and read-only for uid 1001:
#    the tracer is code, not state.
COPY --from=build /build/iast/dd-java-agent.jar /opt/iast/dd-java-agent.jar
COPY docker-entrypoint.d/iast.sh /docker-entrypoint.d/iast.sh
