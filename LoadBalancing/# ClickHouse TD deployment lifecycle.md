# ClickHouse TD deployment lifecycle

How a change to `charts/datalake-clickhouse-td` gets from a commit to a running ClickHouse schema and CubeJS cubes on a cluster such as us-dev-2. Written from the repo, the deployment-configurations (DC) repo, and live us-dev-2 state as of 2026-11-16.

## 1. End-to-end flow

```mermaid
flowchart LR
    A["Commit on feature/*, release/*,<br/>hotfix/* or main"] --> B["GitHub Actions<br/>.github/workflows/ci.yml"]
    B --> C["Chart version<br/>0.0.&lt;run&gt;-g&lt;sha&gt;-&lt;branch&gt;"]
    C --> D["Chart pushed to<br/>ghcr.io/infoblox-cto/charts"]
    D --> E["DC repo PR<br/>envs/.../datalake-clickhouse-td-version.txt<br/>+ -values.yaml"]
    E --> F["KubeVela workflow<br/>(.workflow-kubevela)"]
    F --> G["Flux HelmRelease<br/>vela-system/datalake-clickhouse-td"]
    G --> H["helm upgrade into<br/>namespace datalake-td"]
    H --> I["ClickHouse (CHI/CHK),<br/>ConfigMaps, Jobs"]
    H --> J["Cube + DataSource CRs"]
    J --> K["CubeJS operator<br/>atlas-cubejs* namespaces"]
```

| Step | Where | Notes |
|---|---|---|
| Build | `.github/workflows/ci.yml` | Runs on push to `main`, `release/**`, `hotfix/**`, `feature/**`. Old dash-style branches (`dev-*`, `release-*`) don't trigger it. |
| Version | `ci.yml` `version` job | `0.0.${run_number}-g${SHA}${SUFFIX}`; the suffix is the branch name with `/` turned into `-`, e.g. `0.0.1816-g65697627-feature-add-ZDD-fields`. |
| Publish | `ci.yml` `package` job | Pushes to `ghcr.io/infoblox-cto/charts`. The platform chart is published separately, only from `main`. |
| Pin version | DC repo `envs/box-dev/us-dev-2/datalake-clickhouse-td-version.txt` | One line: the chart version to deploy. |
| Env values | DC repo `envs/box-dev/us-dev-2/datalake-clickhouse-td-values.yaml` | Overrides chart defaults for that cluster. These persist across chart versions (see the sharding incident in the debugging doc). |
| Apply | KubeVela workflow → Flux `HelmRelease` | The HelmRelease lives in `vela-system`, pulls from `HelmRepository/biab-helm-charts` (`oci://harbor.services.sdp.infoblox.com/charts`), reconciles every 5m, upgrade timeout 180m, unlimited upgrade retries with rollback remediation. |

The cluster pulls from Harbor while CI pushes to GHCR. I haven't verified how the chart gets from one to the other (presumably a mirror). If a new version never shows up on the cluster, check that link.

Jenkins (`Jenkinsfile`) also exists but only runs on manual "Build Now".

## 2. Chart structure

| Chart | Role |
|---|---|
| `charts/datalake-clickhouse-platform` | Shared templates: ClickHouse installation, the schema-migrations Job, DataSource CRs, monitoring, and so on. Consumed as a subchart, so its values sit under `platform:` in the TD chart. |
| `charts/datalake-clickhouse-td` | Threat Defense implementation: SQL migrations (`files/sql`), cube files (`files/cubes`), proto schemas, sharding key, Cube CRs. |

Per-environment tiers (`_lifecycle.<tier>`) are deep-merged over the base values with `mergeOverwrite`, so lifecycle values win. Overriding a field the lifecycle block also sets has no effect; override a sibling field instead.

## 3. What a release creates

Namespace `datalake-td` (Helm release metadata is stored in `vela-system`):

| Kind | Name(s) | Purpose |
|---|---|---|
| `ClickHouseInstallation` (`chi`) | `datalake-td` | ClickHouse servers (us-dev-2: 2 shards × 2 replicas), reconciled by the Altinity operator. |
| `ClickHouseKeeperInstallation` (`chk`) | `datalake-td-keeper` | Keeper ensemble (3 nodes) for replication and `ON CLUSTER` DDL. |
| ConfigMap | `datalake-td-schema-migrations` | Every `files/sql/*.sql`, rendered with Helm values. |
| ConfigMap | `datalake-td-schema-amend-once` | Every `files/sql/amend-once/*.sql`. |
| ConfigMap | `-proto-schemas`, `-sharding-key`, `-bandwidths`, `-keeper-base-config` | Data files mounted into ClickHouse. |
| Job (Helm hook) | `datalake-td-schema-migrations` | Applies the SQL. See section 4. |
| `Cube` (cube.infoblox.com) | `datalake-clickhouse-td-<cubeClass>-cube` | Cube source files for one CubeJS class. |
| `DataSource` (cube.infoblox.com) | `datalake-td-<cubeClass>-datasource` | ClickHouse connection for that class. |
| `GrafanaDashboard` / `GrafanaDataSource` (`integreatly.org/v1alpha1`) | several | Operations dashboards. |
| `Space` | `datalake-td-secrets` and others | Secrets synced from the secret store. |
| `BucketClaim` | `datalake-td-bucketclaim` | S3 bucket for backups. |
| CronJob | `datalake-td-backup-native` and others | Backups, restore and test jobs. |
| Deployment | `datalake-td-mcp` | MCP server for querying the dataset. |
| ServiceAccount, Role, RoleBinding | `datalake-td`, `datalake-td-chi-reader` | Pod identity (IRSA role ARN injected by the KubeVela workflow) and permission for the migration Job to read CHI status. |

## 4. Upgrade sequence and schema migrations

```mermaid
sequenceDiagram
    participant Flux as Flux helm-controller
    participant Helm
    participant K8s as datalake-td namespace
    participant Op as Altinity operator
    participant Job as schema-migrations Job
    participant CH as ClickHouse

    Flux->>Helm: upgrade to version in HelmRelease spec
    Helm->>K8s: apply manifests (ConfigMaps, CHI, CRs, ...)
    K8s->>Op: CHI changed
    Op->>CH: reconcile pods/config
    Helm->>Job: post-upgrade hook (weight 5, timeout 15m)
    Job->>K8s: init: chi-status-checker waits for CHI = Completed
    Job->>CH: init: migrations-readiness-checker runs SELECT 1 on every shard/replica
    Job->>CH: CREATE DATABASE IF NOT EXISTS reports ON CLUSTER
    Job->>CH: Phase 1: amend-once files (skip if check passes)
    Job->>CH: Phase 2: every /migrations/*.sql, in filename order
    alt every file succeeds
        Job-->>Helm: Complete (hook deleted)
        Helm-->>Flux: release "deployed"
    else any file fails
        Job-->>Helm: pod Error, retried up to backoffLimit 6
        Helm-->>Flux: BackoffLimitExceeded, release "failed"
        Flux->>Helm: remediation: roll back to last good revision
        Flux->>Helm: retry on next reconcile (latest HelmRelease generation)
    end
```

### How the SQL gets into the Job

1. `charts/datalake-clickhouse-td/templates/schemas.yaml` globs `files/sql/*.sql`, renders each file with `tpl` against the merged values, and writes it as a key in the `datalake-td-schema-migrations` ConfigMap. `files/sql/amend-once/*.sql` goes into `datalake-td-schema-amend-once` the same way.
2. `charts/datalake-clickhouse-platform/templates/schema-migrations-job.yaml` mounts those ConfigMaps at `/migrations` and `/amend-once`.
3. The `migrations-runner` container connects to `chi-datalake-td-cluster-0-0` and runs each file with `clickhouse-client -m`. DDL with `ON CLUSTER '{cluster}'` spreads to the other shards and replicas through Keeper.

Because the files are Helm templates, a DC values change alters the SQL that runs without any code change.

### The two phases

| Phase | Files | Tracking | Use for |
|---|---|---|---|
| amend-once | `files/sql/amend-once/*.sql` | Each file may carry `-- amend:check <query>` and `-- amend:skip_if_gte <n>` (default 1). If the check query returns ≥ n, the file is skipped ("Already applied, skipping"). | One-off changes to existing objects: reindexes, drops, table swaps. |
| core | `files/sql/*.sql` | None: every file runs on every deploy. | Creating objects: `CREATE ... IF NOT EXISTS`, `CREATE OR REPLACE VIEW`. |

Rules that follow from this:

- **Core files must be safe to re-run.** They run on every deploy.
- **`IF NOT EXISTS` won't change an existing object.** Editing a `CREATE TABLE` file has no effect on a table that already exists; changes to existing tables need an amend-once file.
- **Views update in place.** `CREATE OR REPLACE VIEW` files (for example `0220_td_zdd_reclassified_view.sql`) apply on every deploy.
- **The first failing file stops the whole Job**, and with it the release, whoever's change it was.
- **Syntax errors fail even with `IF NOT EXISTS`.** The statement is parsed before the existence check, so a bad template value breaks a file even when the object already exists.
- **ConfigMaps are capped at about 1 MiB.** us-dev-2 has 119 migration files today.

## 5. Cube lifecycle

```mermaid
flowchart TB
    subgraph repo["datalake-clickhouse-td chart"]
        F["files/cubes/*.js<br/>files/cubes/*/*.js"]
        V["values.yaml<br/>cube.classes[]: cubeClass, cubeGroup, cubes[]"]
    end
    F --> T1["templates/cubes-cr.yaml"]
    V --> T1
    V --> T2["platform: cubejs-datasource.yaml"]
    T1 --> CR["Cube CR per class<br/>data: { CubeName.js: source }<br/>labels: cube-class, cube-group"]
    T2 --> DS["DataSource CR per class<br/>(ClickHouse host + secret)"]
    CR --> OP
    DS --> OP
    subgraph OP["CubeJS operator (external, per class namespace e.g. atlas-cubejs)"]
        SC["schema-controller"] --> SV["schema-validator<br/>sets status.validationState"]
        SC --> CJ["cubejs API<br/>+ proxy"]
        CJ --> CS["cubestore router / workers<br/>(pre-aggregations)"]
    end
    CJ -->|SQL| CH[("ClickHouse<br/>td_*_dist, views")]
    IQ["IQ Agent / UI / dashboards"] -->|query_cube| CJ
```

- **Classes.** Each entry in `cube.classes` in `values.yaml` becomes one Cube CR and one DataSource CR. The current classes are `atlas-cubejs`, which holds `ZDDReclassifiedV1`, plus `atlas-cubejs-security` and `atlas-cubejs-async`. DC values can enable or disable classes per environment. On us-dev-2, `kubectl get cube -n datalake-td` currently lists `atlas-cubejs`, `atlas-cubejs-async` and `atlas-cubejs-tmr`.
- **Templating.** The CR's `data` field holds the full source of every cube listed for the class, run through `tpl`, so cube files can use Helm values.
- **Operator.** The operator is owned outside this repo. In each `atlas-cubejs*` namespace, the `atlas-cubejs` Deployment runs:
  - `proxy` and `cubejs`: the API;
  - `schema-controller`: picks up the CRs;
  - `schema-validator`;
  - dbproxy sidecars;
  - a health monitor.

  Each namespace also has cubestore router and worker StatefulSets.
- **Health.** A good Cube CR shows `status.validationState: Valid` and `validationMessage: Schema validation passed`. `observedGeneration` stays `0` on these CRs, so don't read that as a failure. Flux's own `Ready` condition is the one that matters.
- **Tenancy.** Cube SQL uses `${SECURITY_CONTEXT.account_storage_id}`. A request with a missing or expired token renders as `storage_id = 0` and returns empty results rather than an error.

## 6. Local development (k3d)

```mermaid
flowchart LR
    M["make local-chi-1-1-e2e<br/>(or -rerun)"] --> K3D["k3d cluster datalake-dev<br/>workspace .kube/config"]
    K3D --> OPS["ClickHouse operator,<br/>Grafana operator"]
    K3D --> HELM["helm install with<br/>local/local-values-*.yaml"]
    HELM --> CHL["CHI/CHK + migration Job"]
    MC["make local-cube-up"] --> CMC["ConfigMap cubejs-cube-schemas<br/>(all files/cubes/*)"]
    CMC --> CJL["plain CubeJS Deployment<br/>datalake-td-cubejs (no operator)"]
    CJL --> CHL
```

Differences from a real cluster:

- **No CubeJS operator locally.** Cube CRs are off (`cube.schemas.enabled: false`). `make local-cube-up` mounts the raw cube files into a single CubeJS pod. Run it again (or `kubectl rollout restart deployment/datalake-td-cubejs`) after editing a cube.
- **Faster SQL iteration.** Apply a changed SQL file straight to the local ClickHouse instead of redeploying:
  `kubectl exec -i -n datalake-td chi-datalake-td-cluster-0-0-0 -c clickhouse -- clickhouse-client --password default -d reports -m < file.sql`
- **Local data doesn't last.** It has been wiped several times; reseed before testing.
- **Context.** Always confirm `kubectl config current-context` is `k3d-datalake-dev`, with `KUBECONFIG=<repo>/.kube/config`.

## 7. Command cheat sheet

```bash
# Which cluster am I on?
kubectl config current-context

# Release history and current state
helm history datalake-clickhouse-td -n vela-system --max 5
kubectl get helmrelease datalake-clickhouse-td -n vela-system \
  -o jsonpath='desired={.spec.chart.spec.version}{"\n"}lastAttempted={.status.lastAttemptedRevision}{"\n"}gen={.metadata.generation} lastAttemptedGen={.status.lastAttemptedGeneration}{"\n"}'
kubectl get helmrelease datalake-clickhouse-td -n vela-system \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'

# Migration job and its logs
kubectl get job datalake-td-schema-migrations -n datalake-td -o jsonpath='failed={.status.failed}/{.spec.backoffLimit}{"\n"}'
POD=$(kubectl get pods -n datalake-td --sort-by=.metadata.creationTimestamp -o name | grep schema-migrations | tail -1)
kubectl logs -n datalake-td "$POD" -c migrations-runner --tail=30

# Which build's SQL is mounted, and what one file rendered to
kubectl get cm datalake-td-schema-migrations -n datalake-td -o jsonpath='{.metadata.labels.app\.kubernetes\.io/version}{"\n"}'
kubectl get cm datalake-td-schema-migrations -n datalake-td -o jsonpath='{.data.0001_sharding_key_dict\.sql}'

# Cube CRs and validation
kubectl get cube -n datalake-td
kubectl get cube datalake-clickhouse-td-atlas-cubejs-cube -n datalake-td -o jsonpath='{.status}{"\n"}'

# Force a retry (changes shared state; only after the current attempt has finished)
flux reconcile helmrelease datalake-clickhouse-td -n vela-system --force
```
