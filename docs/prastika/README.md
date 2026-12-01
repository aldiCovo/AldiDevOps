# Prastika: 10 Go microservices on my own Kubernetes

How the online shop at [prastika.aldiab.ai.id](https://prastika.aldiab.ai.id) fits together, ships and stays watched. Also published on [LinkedIn](https://www.linkedin.com/pulse/i-built-online-shop-10-go-microservices-my-own-here-how-lukito-diono-smnuc/).

![Prastika architecture](prastika-architecture-dark.png)

Prastika is an online clothing shop I am building on the side. Customers browse, search, fill a cart, use vouchers, pay, and watch their order move from paid to packed to shipped in real time. Admins manage products, sales, orders and chat from their own pages.

I could have built it as one app. I split it into small Go services on purpose, because I wanted to run the hard parts of a real platform end to end: services that cannot read each other's database, events that must not be lost, deploys through Git, and monitoring that tells me something broke before a customer does. Everything runs on a single Kubernetes node I built myself from an old laptop.

## The architecture at a glance

Visitors reach the shop through a Cloudflare Tunnel and Traefik. The storefront and admin pages call ten Go services, each with its own PostgreSQL database; the services talk to each other only through RabbitMQ events, while NATS pushes live order updates to realtime-service. ArgoCD deploys everything from Git, and the monitoring stack watches all of it.

| Layer | Parts |
|---|---|
| Edge | Cloudflare Tunnel, Traefik ingress |
| Frontends | web (storefront), web-admin + admin-service, realtime-service (WebSockets) |
| Go services | catalog, search, user, cart, order, payment, notification, chat |
| Data and messaging | PostgreSQL (a database per service), RabbitMQ, NATS, Elasticsearch |
| GitOps and monitoring | ArgoCD, Prometheus, Loki, Alloy, Grafana, Alertmanager |

Manifests: [`apps/ecommerce/`](../../apps/ecommerce/) in this repo. Code: [`aldiCovo/AldiApps`](https://github.com/aldiCovo/AldiApps), under `ecommerce/`.

## How an order flows: a saga, not a shared database

The hardest rule I set: **no service reads another service's database.** Catalog owns stock, order owns orders, payment owns payments. So placing an order is a conversation of events, a pattern called a saga:

```mermaid
sequenceDiagram
    participant O as order-service
    participant R as RabbitMQ
    participant C as catalog-service
    participant P as payment-service
    O->>R: order.created
    R->>C: order.created
    C->>R: stock.reserved / stock.rejected
    R->>O: stock.reserved
    Note over O: awaiting_payment (15 min hold)
    O->>R: payment.requested
    R->>P: payment.requested
    P->>R: payment.succeeded / payment.failed
    R->>O: payment.succeeded
    Note over O: paid (or cancelled, and catalog returns the stock)
```

1. order-service saves a pending order and emits `order.created`.
2. catalog-service reserves every item or none, and emits `stock.reserved` or `stock.rejected`.
3. order-service moves the order to awaiting payment (stock held for 15 minutes) or rejected.
4. The customer pays; order-service emits `payment.requested`.
5. payment-service records the result and emits `payment.succeeded` or `payment.failed`.
6. On success the order is paid. On failure it is cancelled and catalog-service puts the stock back. A loop also cancels orders whose 15 minutes ran out.

**Why events never get lost: the transactional outbox.** Each service writes its data change and its outgoing event in the same database transaction. A separate publisher sends the outbox to RabbitMQ and deletes an event only after RabbitMQ confirms it. If RabbitMQ is down, the API keeps working and events wait. Consumers ignore any event that does not match the order's current state, so a duplicate changes nothing.

**Two messaging systems, two jobs.** RabbitMQ carries the events that must not be lost. NATS carries tiny "this order changed" signals to realtime-service, which pushes them to the customer's browser over WebSockets. If a NATS signal is lost, the browser simply re-reads the order. Search works the same way: search-service listens to catalog events and keeps Elasticsearch in sync, using each event's id as the document version so old or repeated events are ignored.

## Deploying with ArgoCD: Git is the only way in

I never run `kubectl apply` for an app. Two repos split the work: **AldiApps** holds the code, **AldiDevOps** holds the Kubernetes manifests, one folder per service.

```mermaid
flowchart LR
    A[Push to AldiApps main] --> B[build.sh builds image<br/>tag = last commit of the folder]
    B --> C[Push to GHCR]
    C --> D[Write tag to kustomization.yaml<br/>commit to AldiDevOps]
    D --> E[ArgoCD syncs the change]
    E --> F[New Pods on AldiServer]
```

1. I push code to `main` in AldiApps.
2. `./build.sh ecommerce/order-service` builds the image, tags it with the commit that last changed that folder, and pushes it to GHCR.
3. The same script writes that tag into the service's `kustomization.yaml` in AldiDevOps and commits it.
4. ArgoCD sees the commit and syncs only what changed. Rolling back is a `git revert`.

The whole shop is one ArgoCD Application, `ecommerce`, that deploys everything its kustomization lists. Adding a service means adding a folder, not a new Application. Two settings protect the stateful parts: tools such as PostgreSQL and RabbitMQ sync before the services, and ArgoCD never deletes a tool's volume or namespace, even if it disappears from Git.

**Secrets stay out of Git.** The repo is public, so every password, token and database user is created by hand with `kubectl create secret`, and the README documents each command. A Pod that needs a missing Secret simply waits, while the old Pod keeps serving.

## Observability: hearing about problems before customers do

Every Go service exposes the same metrics on a separate port (9091) that only Prometheus reads: request counts by route and status code, latency, and Go memory. The same middleware writes one JSON log line per request, and a 5xx is logged as an error.

| Tool | What it watches |
|---|---|
| Prometheus | Scrapes every metric each 30 seconds; keeps 30 days |
| node-exporter, kube-state-metrics, cAdvisor | The server, the cluster's Pods and each container's CPU and memory |
| RabbitMQ, NATS and PostgreSQL exporters | Queue backlogs, connections, database size |
| blackbox-exporter | Pings the router and the internet every 5 seconds to measure packet loss |
| Alloy + Loki | Ships every container's logs, labelled by namespace, pod and level; keeps 7 days |
| Grafana | Four dashboards kept as JSON in Git: Server, Kubernetes, Toko (the shop) and Log |
| Alertmanager | Sends alerts to Telegram, grouped, and repeats while they last |

25 alert rules cover the things that actually hurt: a service answering more than 5% errors, p95 latency over 2 seconds, a Pod crash-looping, a RabbitMQ queue with no consumer, the disk filling up, DNS lookups failing, and a spike of error logs. The full list is in [`apps/ecommerce/README.md`](../../apps/ecommerce/README.md#alerts).

**The lesson that changed my setup.** On 9 November 2026 the server lost its network for 16 hours, and Telegram stayed silent, because the alerting lived on the server that was down. Now two outside services watch the watcher: a Watchdog alert pings Healthchecks.io every few minutes, and UptimeRobot checks the public URLs through Cloudflare.

## Three lessons from building it

1. Microservices move the hard part from code to communication. The outbox and idempotent consumers took more thought than any single feature.
2. Pick the right pipe for each message. RabbitMQ for what must arrive, NATS for what is fine to drop, and design the browser to recover either way.
3. Monitoring needs its own monitoring. An alerting stack on the same box goes silent exactly when you need it.

It still runs on one node, and PostgreSQL has no backup yet; that is next on my list.

---

Aldi Lukito Diono · DevOps Engineer · [LinkedIn](https://www.linkedin.com/in/aldi-lukito-diono-b5325818b/) · [CV](https://aldilukito.aldiab.ai.id)
