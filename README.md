# ☕ TechShop Java — New Relic Full-Stack Demo App

A 3-tier Java demo application deployed on Kubernetes, built to demonstrate every major New Relic Java instrumentation concept end-to-end. Companion to [techshop-k8s-nodeapp](https://github.com/inderjeet-sandy/techshop-k8s-nodeapp) — same app, different stack.

**Live on:** EKS (us-west-2) | Spring Boot 3.2 | Java 17 | H2 + Flyway | Micrometer OTLP

> **Apple Silicon note:** All Docker builds must use `--platform linux/amd64` — EKS nodes are x86_64, not ARM64.

---

## Architecture

```
Browser (New Relic Browser Agent)
    │
    ▼
AWS NodePort / LoadBalancer
    │
    ▼
┌─────────────────────────────────┐
│  Frontend Pods (Nginx)          │
│  - Serves HTML/JS/CSS           │
│  - Proxies /api/* to backend    │
│  - Passes W3C traceparent header│
└────────────┬────────────────────┘
             │ ClusterIP (techshop-java-backend-svc:8080)
             ▼
┌─────────────────────────────────────────────────────────┐
│  Backend Pods (Spring Boot 3.2 + Java 17)               │
│                                                         │
│  JVM startup:  JAVA_TOOL_OPTIONS=-javaagent:/newrelic-agent/newrelic.jar │
│                 └─ agent JAR copied by init container at pod start       │
│                 └─ premain() runs before main()                          │
│                 └─ class transformers registered                         │
│                 └─ NR agent connects to collector                        │
│                                                         │
│  Instrumentation layers:                                │
│  ├── @Trace annotations      → APM transaction segments │
│  ├── Token API               → async thread linking     │
│  ├── Custom Events           → NRDB (OrderPlacedEvent)  │
│  ├── Micrometer OTLP         → NR Metric API            │
│  ├── Logs in Context         → trace.id on every line   │
│  └── XML instrumentation     → Flyway / Hibernate       │
│                                                         │
│  H2 in-memory DB (Flyway migrated on startup)           │
│  12 products, 5 categories seeded                       │
└─────────────────────────────────────────────────────────┘
             │
             ▼
    New Relic (APM + Browser + Logs + Metrics + NRDB)
```

### Kubernetes Resources

```
namespace: techshop-java
├── Deployments
│   ├── techshop-java-backend   (2 replicas, Spring Boot)
│   │   └── initContainers: nr-agent-init  (copies newrelic.jar → emptyDir volume)
│   └── techshop-java-frontend  (2 replicas, Nginx)
├── Services
│   ├── techshop-java-backend-svc  (ClusterIP — internal)
│   └── techshop-java-frontend-svc (NodePort / LoadBalancer — public)
├── ConfigMaps
│   ├── techshop-java-config    (app config + chaos flags + ALL NEW_RELIC_* env vars)
│   ├── nr-extensions-config    (XML instrumentation, hot-reloadable)
│   ├── nginx-config            (proxy + DT header passthrough)
│   └── nr-browser-agent        (Browser snippet JS — NOT in git, manage in cluster)
├── Secret
│   └── newrelic-secret         (license key — never in Git)
├── Volumes (per backend pod)
│   ├── nr-agent    (emptyDir — init container writes JAR here, app reads it)
│   ├── logs        (emptyDir — NR agent log output)
│   └── nr-extensions (ConfigMap mount — XML instrumentation files)
└── HorizontalPodAutoscaler
    └── techshop-java-backend-hpa (min 2, max 6 pods)
```

---

## New Relic Instrumentation — What Each Piece Does

### 1. Init Container Agent Injection

The NR agent JAR is **not baked into the app image**. Instead, a Kubernetes init container copies it to a shared `emptyDir` volume at pod startup:

```yaml
# k8s/manifests.yaml — backend Deployment spec
initContainers:
  - name: nr-agent-init
    image: newrelic/newrelic-java-init:latest   # ← change tag here to upgrade (e.g. 9.5.0)
    command: ["cp", "/newrelic-agent.jar", "/newrelic-agent/newrelic.jar"]
    volumeMounts:
      - name: nr-agent
        mountPath: /newrelic-agent

containers:
  - name: backend
    env:
      - name: JAVA_TOOL_OPTIONS
        value: >-
          -javaagent:/newrelic-agent/newrelic.jar
          -Dnewrelic.config.labels.pod_name=$(MY_POD_NAME)
          -Dnewrelic.config.labels.node_name=$(MY_NODE_NAME)
    volumeMounts:
      - name: nr-agent
        mountPath: /newrelic-agent

volumes:
  - name: nr-agent
    emptyDir: {}
```

**How it works:** Kubernetes guarantees all init containers complete before the app container starts. The init container copies `newrelic.jar` into the shared `emptyDir` volume. When the JVM starts, `JAVA_TOOL_OPTIONS` is automatically picked up and the agent loads from `/newrelic-agent/newrelic.jar`.

**Why this matters:**

| Task | Old (baked in image) | New (init container) |
|------|---------------------|----------------------|
| Upgrade agent version | Edit Dockerfile, rebuild, push, redeploy | Edit init container image tag, `kubectl apply` |
| Test auto-attach operator | Impossible — agent always present | Remove `initContainers` block + `-javaagent`, `kubectl apply` |
| Agent config change | Rebuild image | Edit ConfigMap, `kubectl apply` |

Pod logs still confirm agent load:
```
New Relic Agent: com.newrelic.agent.AgentImpl
New Relic Agent v8.x.x has started
```

### 2. `@Trace` Annotations — Transaction Segments
```java
@Trace
public List<Product> getAllProducts() { ... }

@Trace
private List<Product> getAllProductsNPlusOne() { ... }  // N+1 chaos mode
```
Every `@Trace` method appears as a named segment in the APM trace waterfall. Find them at:
`APM → TechShop-Java-Backend → Transactions → [click any trace] → Trace details`

### 3. Token API — Async Thread Linking
The most powerful pattern. Without it, async processing disappears from NR traces entirely.

```java
// HTTP thread: capture token before handing off
Token asyncToken = NewRelic.getAgent().getTransaction().getToken();
processOrderAsync(order.getId(), asyncToken);

// Worker thread (order-proc-N):
@Async("orderProcessingExecutor")
@Trace(dispatcher = true)
public CompletableFuture<Void> processOrderAsync(Long orderId, Token asyncToken) {
    asyncToken.link();    // bridges this thread to the parent HTTP transaction
    try {
        validateInventory(orderId);   // @Trace sub-segments
        processPayment(orderId);
    } finally {
        asyncToken.expire();          // transaction can now close and report
    }
}
```
Find the linked traces at:
`APM → Distributed Tracing → filter by POST /api/orders/checkout → see HTTP + worker thread linked`

### 4. Custom Events → NRDB
High-cardinality, per-transaction detail goes here — not into Micrometer metrics.
```java
NewRelic.getAgent().getInsights().recordCustomEvent("OrderPlacedEvent", Map.of(
    "orderNumber",   order.getOrderNumber(),
    "customerEmail", customerEmail,           // high cardinality — fine as event
    "orderTotal",    total.doubleValue()
));
```
Query with NRQL:
```sql
SELECT * FROM OrderPlacedEvent SINCE 1 hour ago
SELECT sum(orderTotal) FROM OrderPlacedEvent SINCE 1 day ago
```

### 5. Micrometer OTLP — The DigiCert Lesson

> **Context:** During a real-world engagement, DigiCert removed `micrometer-registry-otlp`
> and replaced it with `micrometer-registry-new-relic`. NR engineer jack-berg (Jan 2024):
> *"We will advise users against using it — fitting a square peg in a round hole."*
> Their `MetricService.java` also tagged counters with `tld` (every domain validated) — an
> unbounded dimension that combined with other tags to produce millions of time series,
> pushing them to 1.2M Agent Spans DPM vs the 800K limit.

**What we do instead:**

`pom.xml` — the correct dependency:
```xml
<!-- CORRECT: sends to otlp.nr-data.net directly -->
<dependency>
    <groupId>io.micrometer</groupId>
    <artifactId>micrometer-registry-otlp</artifactId>
</dependency>

<!-- DO NOT add micrometer-registry-new-relic — deprecated Insights API -->
```

`application.properties` — two lines, no proprietary config:
```properties
management.otlp.metrics.export.url=https://otlp.nr-data.net:4318/v1/metrics
management.otlp.metrics.export.headers.api-key=${NEW_RELIC_LICENSE_KEY}
```

`MetricsConfig.java` — cardinality guardrails:
```java
// WRONG (DigiCert pattern): unbounded "tld" tag
counter("mpic.dns.status", "tld", tld, "agent_id", agent)  // millions of series

// RIGHT (what we do): bounded "category" tag
Counter.builder("techshop.cart.add")
    .tag("category", category)   // 5 values max — always bounded
    .register(registry);

// HIGH-CARDINALITY DETAIL → Custom Events, not Micrometer
NewRelic.getAgent().getInsights().recordCustomEvent("CartAddEvent",
    Map.of("productSku", sku));  // unbounded — fine as event, not metric tag
```

### 6. Cardinality Demo Endpoint
Live recreation of the DigiCert mistake — toggleable at runtime via UI or API:
```bash
# Enable the cardinality bomb (no pod restart — takes effect immediately)
curl -s -X POST http://YOUR_HOST/api/chaos \
  -H "Content-Type: application/json" \
  -d '{"flag":"cardinality-bomb","enabled":true}'

# Fire a burst of events
curl -X POST "http://YOUR_HOST/api/cardinality-demo/burst?count=200"
```
Watch in NR:
```sql
SELECT uniqueCount(dimensions) FROM Metric
WHERE metricName LIKE 'techshop.product.views.%'
FACET metricName SINCE 30 minutes ago TIMESERIES 1 minute
```
Wrong mode climbs to 144+ series. Right mode stays flat at 15.

### 7. 12-Factor Agent Config — `NEW_RELIC_*` Env Vars

`newrelic.yml` has been **removed entirely** from the repo. All agent configuration comes from environment variables in the K8s ConfigMap, loaded via `envFrom: configMapRef`. This is the production standard — config lives in the platform, not in the image.

```yaml
# k8s/manifests.yaml — techshop-java-config ConfigMap
data:
  NEW_RELIC_APP_NAME: "TechShop-Java-Backend"
  NEW_RELIC_LOG_LEVEL: "info"
  NEW_RELIC_LOG_FILE_NAME: "newrelic_agent.log"
  NEW_RELIC_LOG_FILE_PATH: "/app/logs"
  NEW_RELIC_DISTRIBUTED_TRACING_ENABLED: "true"
  NEW_RELIC_TRANSACTION_TRACER_ENABLED: "true"
  NEW_RELIC_TRANSACTION_TRACER_THRESHOLD: "200"
  NEW_RELIC_TRANSACTION_TRACER_RECORD_SQL: "obfuscated"
  NEW_RELIC_JFR_ENABLED: "true"
  NEW_RELIC_APPLICATION_LOGGING_ENABLED: "true"
  NEW_RELIC_APPLICATION_LOGGING_FORWARDING_ENABLED: "true"
  NEW_RELIC_EXTENSIONS_RELOAD_MODIFIED: "true"
  # ... (see full list in manifests.yaml)
```

The license key stays in a K8s Secret and is injected separately:
```yaml
env:
  - name: NEW_RELIC_LICENSE_KEY
    valueFrom:
      secretKeyRef:
        name: newrelic-secret
        key: license-key
```

To change any NR setting: edit the ConfigMap value, then `kubectl apply -f k8s/manifests.yaml && kubectl rollout restart deployment/techshop-java-backend -n techshop-java`. No image rebuild needed.

### 8. Pod Metadata on Every Transaction
```yaml
# In K8s deployment spec — JAVA_TOOL_OPTIONS wires in both agent and pod labels
- name: JAVA_TOOL_OPTIONS
  value: >-
    -javaagent:/newrelic-agent/newrelic.jar
    -Dnewrelic.config.labels.pod_name=$(MY_POD_NAME)
    -Dnewrelic.config.labels.node_name=$(MY_NODE_NAME)
```
Query by pod in NR:
```sql
SELECT * FROM Transaction WHERE pod_name = 'techshop-java-backend-xyz' SINCE 1 hour ago
```

### 9. XML Instrumentation (Hot-Reloadable)
Mounted from a K8s ConfigMap into `/app/extensions`. Instruments third-party code (Flyway, Hibernate) without touching source. Reloads without pod restart because `NEW_RELIC_EXTENSIONS_RELOAD_MODIFIED=true` in the ConfigMap.

---

## Project Structure

```
techshop-java/
├── backend/
│   ├── pom.xml                                          # Spring Boot 3.2, NR API 8.10.0, Micrometer OTLP
│   ├── extensions/
│   │   └── techshop-instrumentation.xml                # XML instrumentation (Flyway, Hibernate)
│   └── src/main/
│       ├── java/com/techshop/
│       │   ├── TechShopApplication.java                # @EnableAsync, AppStartupEvent
│       │   ├── config/
│       │   │   ├── AppConfig.java                      # CORS, async executor, NR request filter
│       │   │   ├── ChaosConfig.java                    # Runtime-mutable chaos flags (volatile fields)
│       │   │   └── MetricsConfig.java                  # Micrometer OTLP + cardinality guardrails
│       │   ├── controller/
│       │   │   ├── ProductController.java              # GET /api/products
│       │   │   ├── CartController.java                 # POST /api/cart/add
│       │   │   ├── OrderController.java                # POST /api/orders/checkout
│       │   │   ├── HealthController.java               # GET /api/health
│       │   │   └── CardinalityDemoController.java      # DigiCert demo endpoints
│       │   ├── service/
│       │   │   ├── ProductService.java                 # @Trace, N+1 chaos mode
│       │   │   ├── OrderService.java                   # Token API async tracing
│       │   │   └── CardinalityDemoService.java         # Live cardinality bomb demo
│       │   ├── model/                                  # Product, Order, OrderItem (JPA)
│       │   └── repository/                             # Spring Data repositories
│       └── resources/
│           ├── application.properties                  # OTLP endpoint, feature flags
│           ├── logback-newrelic.xml                    # Logs in Context encoder
│           └── db/migration/V1__initial_schema.sql     # Schema + 12 products seed
├── frontend/
│   ├── index.html                                      # NR Browser snippet placeholder + SPA
│   ├── app.js                                          # addPageAction, noticeError, setCurrentRouteName
│   └── styles.css
├── docker/
│   ├── backend.Dockerfile                              # Multi-stage Maven build + JRE runtime
│   ├── frontend.Dockerfile                             # Nginx
│   └── nginx.conf                                      # Proxy + W3C traceparent passthrough
├── k8s/
│   └── manifests.yaml                                  # All K8s resources
└── loadgen/
    └── load-generator.js                               # Node.js weighted scenario generator
```

---

## Prerequisites

| Tool | Version | Install |
|------|---------|---------|
| kubectl | any | already configured for EKS |
| docker | 24+ | Docker Desktop |
| aws CLI | 2.x | `brew install awscli` |
| maven | 3.6+ | `brew install maven` |
| Java JDK | 17 | `brew install openjdk@17` |
| Node.js | 18+ | for load generator only |

> **Apple Silicon (M1/M2/M3):** Always build with `--platform linux/amd64` for EKS nodes (which are x86_64).

---

## Deployment — Step by Step

### 1. Set variables
```bash
export AWS_ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
export AWS_REGION=us-west-2
```

### 2. Create ECR repositories
```bash
aws ecr create-repository --repository-name techshop-java-backend --region $AWS_REGION
aws ecr create-repository --repository-name techshop-java-frontend --region $AWS_REGION
```

### 3. Authenticate Docker to ECR
```bash
aws ecr get-login-password --region $AWS_REGION | \
  docker login --username AWS --password-stdin \
  ${AWS_ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com
```

### 4. Build images (AMD64 for EKS)
```bash
docker build --platform linux/amd64 \
  -f docker/backend.Dockerfile \
  -t ${AWS_ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com/techshop-java-backend:latest .

docker build --platform linux/amd64 \
  -f docker/frontend.Dockerfile \
  -t ${AWS_ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com/techshop-java-frontend:latest .
```

> First backend build takes 5-8 minutes (Maven downloads dependencies).
> Subsequent builds use Docker layer cache and complete in ~60 seconds.
> The NR agent JAR is **not** downloaded at build time — it's pulled by the init container at pod startup.

### 5. Push to ECR
```bash
docker push ${AWS_ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com/techshop-java-backend:latest
docker push ${AWS_ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com/techshop-java-frontend:latest
```

### 6. Create namespace and secret
```bash
kubectl create namespace techshop-java

kubectl create secret generic newrelic-secret \
  --from-literal=license-key=YOUR_NR_LICENSE_KEY \
  --namespace=techshop-java \
  --dry-run=client -o yaml | kubectl apply -f -
```

> The `--dry-run=client -o yaml | kubectl apply -f -` pattern generates the secret in memory
> and pipes it directly to apply. The key is never written to disk and is safe to re-run
> (unlike `kubectl create` which errors if the secret already exists).

### 7. Deploy
```bash
kubectl apply -f k8s/manifests.yaml
```

### 8. Watch pods start
```bash
kubectl get pods -n techshop-java -w
```
Backend pods take 60-90 seconds — JVM + Spring Boot + NR agent all initialise before the readiness probe passes.

### 9. Get the URL
```bash
# If LoadBalancer Controller is installed:
kubectl get svc techshop-java-frontend-svc -n techshop-java

# If not (NodePort fallback):
kubectl patch svc techshop-java-frontend-svc -n techshop-java \
  -p '{"spec": {"type": "NodePort"}}'
kubectl get svc techshop-java-frontend-svc -n techshop-java
# Access at http://NODE_EXTERNAL_IP:NODE_PORT
```

---

## Chaos Engineering

Chaos flags are toggled **at runtime with no pod restart** via the UI buttons or the `/api/chaos` endpoint. The flags live in a shared `ChaosConfig` Spring bean with `volatile` fields — the UI calls `POST /api/chaos` which mutates the bean in memory, and all services read from it on every request.

### Via the UI

Click the chaos buttons in the frontend (Slow Checkout, N+1 Queries, Payment Errors, Cardinality Bomb). Each button sends `POST /api/chaos` to the backend and the flag flips immediately.

### Via curl
```bash
BASE=http://YOUR_HOST

# Slow checkout — watch transaction times spike in APM
curl -s -X POST $BASE/api/chaos \
  -H "Content-Type: application/json" \
  -d '{"flag":"slow-checkout","enabled":true}'

# N+1 queries — watch DB segment count explode in traces
curl -s -X POST $BASE/api/chaos \
  -H "Content-Type: application/json" \
  -d '{"flag":"n-plus-one","enabled":true}'

# Payment errors — watch error rate climb in Error Analytics
curl -s -X POST $BASE/api/chaos \
  -H "Content-Type: application/json" \
  -d '{"flag":"payment-errors","enabled":true}'

# Cardinality bomb — recreate DigiCert's mistake live
curl -s -X POST $BASE/api/chaos \
  -H "Content-Type: application/json" \
  -d '{"flag":"cardinality-bomb","enabled":true}'

# Verify current state of all flags
curl -s $BASE/api/chaos | python3 -m json.tool
```

Turn anything off by setting `"enabled": false`. Each toggle is also recorded as a `ChaosToggleEvent` in NR for observability.

### What triggers each flag

| Flag | Triggered by | Notes |
|------|-------------|-------|
| Slow Checkout | Checkout | Every checkout takes 2-5s instead of ~100ms — 100% reproducible |
| Payment Errors | Checkout | 5% random chance per checkout — need volume to see reliably |
| N+1 Queries | Any product page load | Clicking category filters also triggers it — 12 queries instead of 1 |
| Cardinality Bomb | Instant on button click | UI fires `POST /api/cardinality-demo/burst?count=200` immediately; subsequent product views add more |

### How it works under the hood

```java
// ChaosConfig.java — shared @Component bean, volatile fields for thread safety
@Component
public class ChaosConfig {
    @Value("${techshop.feature.slow-checkout-enabled:false}")
    private volatile boolean slowCheckoutEnabled;
    // ...

    public boolean toggle(String flag, boolean enabled) {
        switch (flag) {
            case "slow-checkout": slowCheckoutEnabled = enabled; break;
            // ...
        }
        return enabled;
    }
}

// HealthController.java — POST /api/chaos mutates the shared bean
chaosConfig.toggle(flag, enabled);  // takes effect on the NEXT request to any service

// OrderService.java — reads live from the bean, not from @Value
if (chaosConfig.isSlowCheckoutEnabled()) {
    sleep(2000 + random.nextInt(3000));
}
```

> **Why not `kubectl set env`?** Environment variables are injected at pod startup — changing them requires a rolling restart (30-90 seconds downtime). The `ChaosConfig` bean approach is instant and works across all replicas independently.

---

## Load Generator

```bash
BACKEND_URL=http://YOUR_HOST:PORT RATE=5 node loadgen/load-generator.js
```

Weighted scenarios: product browsing (30%), category filter (15%), search (20%), add to cart (15%), checkout (12%), 404 errors (8%).

---

## Key NRQL Queries

```sql
-- APM: Order throughput
SELECT count(*) FROM Transaction
WHERE name LIKE '%checkout%' SINCE 1 hour ago TIMESERIES 5 minutes

-- Custom Events: Revenue
SELECT sum(orderTotal) FROM OrderPlacedEvent SINCE 1 day ago

-- Metrics: Checkout latency SLO
SELECT percentile(techshop.checkout.latency, 50, 95, 99)
FROM Metric SINCE 1 hour ago TIMESERIES 5 minutes

-- DigiCert lesson: cardinality comparison
SELECT uniqueCount(dimensions) FROM Metric
WHERE metricName LIKE 'techshop.product.views.%'
FACET metricName SINCE 30 minutes ago TIMESERIES 1 minute

-- K8s: Find which pod handled a slow transaction
SELECT * FROM Transaction
WHERE duration > 2 FACET pod_name SINCE 1 hour ago
```

---

## Useful Commands

```bash
# Pod status
kubectl get pods -n techshop-java -o wide

# Stream backend logs
kubectl logs -f deployment/techshop-java-backend -n techshop-java

# Read NR agent log from inside pod
kubectl exec -it deployment/techshop-java-backend -n techshop-java -- \
  cat /app/logs/newrelic_agent.log | tail -50

# Resource usage (requires metrics-server)
kubectl top pods -n techshop-java

# Rollback
kubectl rollout undo deployment/techshop-java-backend -n techshop-java

# Teardown
kubectl delete namespace techshop-java
```

---

## New Relic Browser Agent

The frontend is a **static React app served by Nginx** — the Java agent cannot inject the Browser snippet automatically (that only works for server-rendered apps). Instead, the snippet is mounted as a Kubernetes ConfigMap and served as a standalone JS file, with Nginx injecting a `<script>` tag into every HTML response via `sub_filter`.

### Why this approach

| Approach | Works? | Why |
|----------|--------|-----|
| APM auto-inject | ❌ | Java never serves the HTML — Nginx does |
| Bake into Docker image | ❌ | Requires rebuild every time snippet changes |
| Embed in `index.html` | ❌ | License key in git, requires rebuild |
| **ConfigMap + nginx sub_filter** | ✅ | No rebuild, key stays out of git, hot-swappable |

### Setup (one-time per cluster)

**Step 1 — Get your Browser snippet**
1. Go to `one.newrelic.com → Integrations & Agents → Browser monitoring`
2. Choose **"Place a JavaScript snippet in frontend code"**
3. Name the app `TechShop-Frontend`
4. Copy the full snippet

**Step 2 — Strip the `<script>` wrapper tags**

The snippet from New Relic is wrapped in `<script>...</script>` tags for inline HTML use. Since Nginx serves it as a standalone `.js` file, the tags must be removed — otherwise the browser throws `Uncaught SyntaxError: Unexpected token '<'`.

```bash
# Strip first line (<script ...>) and last line (</script>)
sed '1{/^<script/d}; ${/<\/script>/d}' ~/Downloads/snippet.js > /tmp/nr-agent-clean.js

# Verify — should start with ;window.NREUM, not <script>
head -1 /tmp/nr-agent-clean.js
```

**Step 3 — Create the ConfigMap**

```bash
kubectl create configmap nr-browser-agent \
  --from-file=nr-agent.js=/tmp/nr-agent-clean.js \
  -n techshop-java
```

> ⚠️ This ConfigMap is **not in `manifests.yaml`** — the snippet contains your NR license key and must never be committed to git. Manage it directly in the cluster.

**Step 4 — Apply the manifest and restart**

The `manifests.yaml` already contains:
- `nginx-config` ConfigMap with `sub_filter` to inject `<script src="/nr-agent.js"></script>` into every HTML response
- Frontend Deployment with both ConfigMaps mounted as volumes

```bash
kubectl apply -f k8s/manifests.yaml
kubectl rollout restart deployment/techshop-java-frontend -n techshop-java
```

**Step 5 — Verify**

```bash
# Check the script tag is injected
curl -s http://localhost:8080 | grep "nr-agent"
# Expected: <script type="text/javascript" src="/nr-agent.js"></script></head>

# Check the JS file is served correctly (should start with ;window.NREUM)
curl -s http://localhost:8080/nr-agent.js | head -1
```

### How it works end-to-end

```
Browser loads http://localhost:8080
    → Nginx serves index.html
    → sub_filter injects <script src="/nr-agent.js"></script> before </head>
    → Browser fetches /nr-agent.js (served from nr-browser-agent ConfigMap)
    → NR Browser agent initialises, adds traceparent header to all API calls
    → React calls /api/products → Nginx proxies to backend with traceparent header
    → Java APM agent reads traceparent → links browser session to backend transaction
    → Full distributed trace: Browser click → APM transaction visible in NR
```

### Updating the snippet

If you need to rotate the snippet (e.g. after regenerating in New Relic UI):

```bash
# Strip tags from new snippet file
sed '1{/^<script/d}; ${/<\/script>/d}' ~/Downloads/new-snippet.js > /tmp/nr-agent-clean.js

# Replace the ConfigMap
kubectl delete configmap nr-browser-agent -n techshop-java
kubectl create configmap nr-browser-agent \
  --from-file=nr-agent.js=/tmp/nr-agent-clean.js \
  -n techshop-java

# Restart to pick up new ConfigMap
kubectl rollout restart deployment/techshop-java-frontend -n techshop-java
```

### Verifying distributed tracing is working

Once Browser data appears, confirm end-to-end DT linkage:

```sql
-- Check Browser data is flowing
FROM PageView SELECT count(*) WHERE appName = 'TechShop-Frontend' SINCE 30 minutes ago

-- Check DT is linking browser → backend
FROM Transaction SELECT count(*) 
WHERE appName = 'TechShop-Backend' AND traceId IS NOT NULL 
SINCE 30 minutes ago
```

In New Relic UI: **Browser → TechShop-Frontend → Session traces** — click any trace and you should see the backend APM spans linked inline.
