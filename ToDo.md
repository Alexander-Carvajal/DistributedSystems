# Distributed System Improvement To-do

The current stack is a useful single-host demonstration, but several parts
are not yet highly available or horizontally scalable. Work through these
improvements in order.

## 1. Move beyond single-host Compose

- [ ] Deploy across multiple nodes using Kubernetes or a managed container
  platform.
- [ ] Route external traffic through a managed load balancer or ingress.
- [ ] Use platform service discovery, health-based routing, automatic restarts,
  and replica scaling.
- [ ] Keep Docker Compose as the local development environment.
- [ ] Revisit the Keepalived VIPs and published presentation port; they do not
  provide host-level high availability in a single-host Compose deployment.

## 2. Remove single-instance data dependencies

- [x] Configure MongoDB as an authenticated three-member replica set with a
  least-privilege application user. The local demo keeps this replica set on one
  host; production should use a managed service or separate hosts.
- [x] Configure Redis primary/replica failover with three Redis Sentinels and
  update the API client to discover the current primary.
- [x] Decide that Redis is a disposable cache. Disable RDB/AOF persistence and
  bypass the cache when Redis is unavailable.
- [ ] Implement and validate the K3s backup/restore plan documented in
  `docs/phase-8-backup-restore.md`; run its MariaDB drill, then add MongoDB
  restore validation and decide whether RabbitMQ messages need recovery.
- [x] Add MariaDB monitoring and alerting. The Galera dashboard and exporter scrape alert are documented in `docs/observability-operations.md`.

## 3. Make database routing cluster-aware

- [x] Stop connecting application nodes directly to `galera1`.
- [x] Add a database-aware HAProxy endpoint with MySQL protocol health checks
  and routing across available Galera nodes.
- [x] Define reads and writes to use all healthy Galera nodes, which are
  multi-primary; do not split reads to a separate secondary pool.
- [x] Set a bounded per-API MariaDB connection pool and document the aggregate
  connection budget as API replicas scale.

## 4. Improve cache behavior

- [x] Define cache keys and TTLs for each cached query; the lab currently caches `/products/cheapest` using shared ConfigMap settings.
- [x] Invalidate the catalog cache key and refresh lock when `catalog.changed` is processed.
- [x] Add Redis `SET NX EX` refresh locking so concurrent misses queue one MariaDB refresh.
- [x] Keep cache clearing scoped to the catalog cache key and refresh lock; no Redis-wide flush is used.

## 5. Add production observability (K3s)

- [x] Instrument browser, web proxy, API, database clients, and RabbitMQ worker
  with OpenTelemetry.
- [x] Collect pod logs, metrics, and traces centrally in the LGTM stack.
- [x] Provision dashboards and alerts for latency, error rates, resource
  saturation, database health, queue health, and cache hit rate.
- [x] Replace the API's synthetic `X-Request-Trace` response header with
  distributed traces and W3C context propagation.
- [x] Document how to find and inspect traces in Grafana in
  `docs/observability-operations.md`.
- [ ] Confirm a browser-to-API-to-worker trace appears in Tempo during live
  K3s verification; the browser-generated root span remains unverified.
  A controlled request through `store-web` on 2026-11-29 produced linked spans
  for `store-web`, `store-api`, the RabbitMQ producer, the `store-worker`
  consumer, and its Redis delete operation under one trace ID. This confirms
  proxy-to-worker propagation, but does not confirm browser instrumentation.

  The telemetry path is the K3s deployment. Standalone Docker Compose remains a
  lightweight functional demo and does not start a collector or tracing backend.

## 6. Tighten security and operations

- [ ] Create a least-privilege MongoDB application user instead of using the
  MongoDB root account.
- [ ] Protect Redis if it is reachable beyond a trusted private network.
- [ ] Manage secrets outside checked-in environment files.
- [ ] Add TLS at the public ingress.
- [ ] Add API authentication and rate limiting where appropriate.
- [x] Adopt versioned database migrations for MariaDB and MongoDB.
- [x] Enable K3s metadata audit logging with bounded local rotation; external forwarding to Wazuh remains pending.
- [x] Document operational and recovery procedures in `docs/observability-operations.md`, `docs/cache-database-operations.md`, and `docs/phase-8-backup-restore.md`; the MongoDB and isolated restore drills are still pending.

## 7. Operate alerts and retained signals

- [x] Route Grafana alerts to a webhook with bearer credentials stored outside Git.
- [x] Bound local metrics, logs, and traces retention to protect the 10 GiB LGTM volume.
- [x] Align Nagios targets with Compose services and check API readiness.
- [ ] Configure and verify the actual webhook endpoint/token in the local secret store.
- [ ] Configure a notification receiver for Nagios.
- [ ] Add an LGTM PVC capacity alert and choose off-host signal storage/backup.

## Suggested implementation order

1. Replace the single MongoDB and Redis instances with managed or replicated
   equivalents.
2. Add a database-aware MariaDB endpoint.
3. Move stateless web and API replicas to a multi-node scheduler.
4. Keep distributed tracing enabled in the K3s deployment; use its Grafana/Tempo
   stack to inspect traces. The standalone Compose demo has no telemetry backend.
