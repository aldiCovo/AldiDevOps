# AldiDevOps

DevOps workspace of **Aldi Lukito Diono** — DevOps Engineer at PT. Paramadaksa Teknologi Nusantara (NEXSOFT).

## AldiServer: the platform underneath

Everything in this repo runs on a server I built and operate myself: a laptop converted from Windows to **Oracle Linux 10**, with Kubernetes bootstrapped by hand using **kubeadm**. No managed cloud, no one-click distro. I own every layer, from the OS to the apps.

```mermaid
flowchart TB
    user([Visitors]) --> cf[Cloudflare Tunnel<br/>no open ports, no public IP]

    subgraph server["AldiServer: Oracle Linux 10 · kubeadm · containerd · Flannel"]
        cf --> traefik[Traefik ingress<br/>MetalLB LoadBalancer IP]
        argo[ArgoCD] -. syncs .-> apps
        traefik --> apps

        subgraph apps[Applications]
            shop[E-commerce<br/>10 microservices + web + admin]
            saham[Saham<br/>stock-signal service]
            studio[Studio Video]
            cv[CV site]
        end

        apps --> data[(PostgreSQL · RabbitMQ<br/>NATS · Elasticsearch)]
        mon[Prometheus · Loki · Alloy<br/>Grafana · Alertmanager] -. watches .-> apps
        mon -. watches .-> data
    end

    git[(GitHub<br/>AldiDevOps)] --> argo
    mon --> tg([Telegram alerts])
```

| Layer | What runs there |
|---|---|
| OS | Oracle Linux 10 on bare metal (a converted laptop) |
| Kubernetes | Single-node cluster built with kubeadm, containerd runtime, Flannel CNI |
| Load balancing | MetalLB, giving bare-metal `LoadBalancer` Services a real IP |
| Ingress | Traefik (Helm) |
| Public access | Cloudflare Tunnel: no open ports, no public IP |
| GitOps | ArgoCD syncs every application from this repo |
| Observability | Prometheus, Loki, Grafana Alloy, Grafana dashboards, Alertmanager → Telegram |
| Data | PostgreSQL, RabbitMQ, NATS and Elasticsearch as StatefulSets on local persistent volumes |
| Secrets | Created by hand with `kubectl create secret`, so no credential ever enters this public repo |

I run the full lifecycle myself: OS patching, `kubeadm` upgrades, DNS tuning (CoreDNS), storage, backups, and responding to alerts.

## Contents

| Folder | Description |
|---|---|
| [`apps/`](apps/) | Kubernetes manifests, one folder per application. The source code is in [`aldiCovo/AldiApps`](https://github.com/aldiCovo/AldiApps), under the same folder name. The online shop is in [`apps/ecommerce/`](apps/ecommerce/) |
| [`k8s/`](k8s/) | Kubernetes configuration for AldiServer |
| [`docs/prastika/`](docs/prastika/) | Architecture write-up of the online shop: microservices, order saga, ArgoCD and observability, with diagrams |
