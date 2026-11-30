# Queue worker

The worker consumes versioned AMQP JSON events from durable quorum queues:

- `reviews.created` persists a review to MongoDB. `Idempotency-Key` is stored under a unique sparse index so redelivery cannot create duplicates.
- `catalog.refresh` remains available for queued refresh requests from older API instances. It fills the shared Redis cache only while its refresh-lock token and cache generation are still current.
- `catalog.changed` increments the catalog cache generation and invalidates the cache and refresh lock atomically.

The API and worker read the same `CATALOG_CACHE_KEY` and `CATALOG_CACHE_TTL_SECONDS` from `store-api-config`. The current key is `store:products:cheapest:v1`, and the TTL is 60 seconds. On a miss, the API acquires `<key>:refresh-lock` with Redis `NX`; only the request that acquires it queries MariaDB and fills the cache. Other requests wait up to 3 seconds for that result, then receive `503` and can retry. The lock expires after 30 seconds if its owner stops responding. A generation check prevents an in-flight refresh from restoring stale data after invalidation.

After a catalog write, call `POST /cache/clear`. The API increments the generation and deletes only the configured catalog key and its refresh lock, not the whole Redis database. Redis is a disposable cache: if it is unavailable, the API reads MariaDB directly and skips the cache write. See [the cache and database operations guide](../docs/cache-database-operations.md) for the key/TTL configuration, rebuild steps, and MariaDB monitoring.

Review processing retries through a five-second quorum retry queue up to five deliveries, then moves the message to `reviews.dlq`. RabbitMQ publisher confirms make the API return `202 Accepted` only after the broker accepts the event. The review GET endpoint becomes consistent after the worker commits it to MongoDB.

Example request:

```powershell
Invoke-RestMethod -Method Post -Uri http://localhost:8081/api/products/ST-001/reviews `
  -ContentType 'application/json' `
  -Headers @{ 'Idempotency-Key' = 'review-st001-001' } `
  -Body '{"reviewer":"Alex","rating":5,"comment":"Works well."}'
```

For the local cluster, build and import both images before Flux reconciles the dev overlays:

```powershell
docker build -t store-api:phase3 -t store-api:phase4 .\application
k3d image import store-api:phase3 store-api:phase4 --cluster distributed-lab
docker build -t store-worker:phase3 .\worker
k3d image import store-worker:phase3 --cluster distributed-lab
```

After Flux reports the `store-queue` RabbitmqCluster ready, run `scripts/setup-phase3-secrets.ps1` to copy its generated credentials into the application namespace. Flux will then start the API and worker pods.

The three RabbitMQ replicas use local persistent volumes. Their quorum queues survive a single node loss, but the lab has no cross-host storage or network fault isolation.
