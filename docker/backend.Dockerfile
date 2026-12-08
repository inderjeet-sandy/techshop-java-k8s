# ─── Stage 1: Maven build ─────────────────────────────────────────────
# Compiles Java source into a fat JAR.
# The New Relic agent is NO LONGER downloaded or baked here — it is
# injected at pod startup by an init container (see k8s/manifests.yaml).
# To upgrade the agent: change the init container image tag in the manifest
# and do `kubectl apply` — no app image rebuild needed.
FROM maven:3.9-eclipse-temurin-17 AS maven-build

WORKDIR /build

# Copy pom.xml first — Docker caches this layer separately.
# If only source code changes (not pom.xml), Maven won't re-download
# all dependencies on the next build. Saves 3-5 minutes.
COPY backend/pom.xml .
RUN mvn dependency:go-offline -q

# Now copy source and build
COPY backend/src ./src
RUN mvn package -DskipTests -q

# ─── Stage 2: Runtime image ───────────────────────────────────────────
# App-only image — no NR agent inside.
# The agent JAR is mounted at /newrelic-agent/newrelic.jar by an init
# container at pod startup. JAVA_TOOL_OPTIONS in the manifest wires it in.
FROM eclipse-temurin:17-jre-jammy

WORKDIR /app

# Create non-root user — security best practice for containers
RUN groupadd -r techshop && useradd -r -g techshop techshop

# Copy app JAR and extensions
# newrelic.yml is intentionally absent — all NR config comes from env vars
# in the K8s ConfigMap (NEW_RELIC_*). No config file needed.
COPY --from=maven-build /build/target/techshop-backend-1.0.0.jar app.jar
COPY backend/extensions/                                           extensions/

# Create log and agent mount directories
RUN mkdir -p /app/logs /newrelic-agent && chown -R techshop:techshop /app /newrelic-agent

USER techshop

EXPOSE 8080

# No -javaagent here — the agent is injected via JAVA_TOOL_OPTIONS in the
# K8s manifest, pointing at /newrelic-agent/newrelic.jar which the init
# container populates. This image works with OR without the NR agent.
ENTRYPOINT ["java", "-XX:+UseG1GC", "-XX:MaxRAMPercentage=75.0", "-jar", "/app/app.jar"]
