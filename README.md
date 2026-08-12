# Zettabranch — Postgres branching in your own cloud

Zettabranch stands up a branchable Postgres platform inside **your** cloud account with
one command. Every pull request, preview environment, test run, and coding agent gets its
own writable, production-like Postgres branch, ready in seconds.

It is the whole stack, not a layer on top of a database service: the **MayaScale storage
engine** on local NVMe, its **Kubernetes CSI driver**, and **CloudNativePG** running
vanilla Postgres. Branching happens in the storage engine — a fork is a ZFS clone, so it
is instant whether the database is a gigabyte or a terabyte.

- **Copy-on-write branching at the storage layer.** Fork a terabyte in seconds. A branch
  shares data with its parent and stores only what it changes.
- **Versions and time travel.** Tag a version as you work, and fork from any version or any
  moment in time. A hot branch can also be reverted in place; a cold one forks the version
  instead, which gives the same content on a new branch.
- **Sleep and wake.** An idle branch releases its compute and keeps its data on NVMe, so
  the next query wakes it in seconds on the same connection string. Draining a node goes
  further and evacuates parked branches to the cold pool.
- **A cold pool that is still a pool.** Evacuated branches live on a second ZFS pool whose
  vdevs are object buckets — read and written in place, not archived and restored. It runs
  on the same storage node, so there is no gateway VM to size or pay for. Moving between
  tiers is `zfs send` / `zfs recv`, and a large idle branch costs bucket prices.
- **It is just Postgres.** Upstream Postgres via CloudNativePG — every extension, driver,
  and ORM works, and a branch is a normal `postgresql://` endpoint.
- **Control plane included.** Web console, REST API, and the `zettab` CLI, with
  project-scoped tokens for handing a project to a team.
- **In your account.** Storage, Kubernetes, Postgres, and the control plane all run in
  your own VPC, on infrastructure you own.

Zettabranch is built and supported by [Zettalane Systems](https://zettalane.com). Full
documentation lives at **[zettabranch.ai/docs](https://zettabranch.ai/docs)**.

## Who this is for

**If you would rather run your own database platform than rent one**, this is built the
way you already work. One deployment serves one organization: a platform or infrastructure
team stands it up, and the application teams, CI pipelines and coding agents inside that
organization use it. Projects carve it up, and project-scoped tokens hand a project to a
team without handing over the rest.

That is cooperative tenancy, and it is deliberate. Every organization gets its own
deployment — its own storage cluster, control plane and gateway — so organizations never
share a substrate. Inside one, teams are separated for tidiness and blast radius, not
hardened against each other. Zettabranch is not built to host mutually hostile tenants on
one install, and we would rather say so than let you discover it.

**A branch is a copy of your production data**, which is the part that decides where this
runs. Fifty branches of a customer database in a vendor's cloud is a conversation with
your security team; the same fifty in your own VPC is not. The storage, the buckets, the
Postgres and the control plane all live in the account you already own — which is what
makes this workable where residency, sovereignty or contractual rules say the data cannot
leave.

**Up in minutes, gone in minutes.** `--destroy` removes everything the deploy created:
no contract to end, nothing left running. And because a branch is stock Postgres on a
normal `postgresql://` endpoint, leaving is a `pg_dump` or a replica — a copy, not a
migration.

## Editions

The **Community Edition is the default** and carries no software licence fee — running
`deploy-zettabranch.sh` with no edition flag deploys it. `--marketplace` opts into the paid
listing and confirms with you before creating anything.

|  | Community (default) | Marketplace (`--marketplace`) |
|---|---|---|
| Software licence | **Free** | Metered per instance-hour by the cloud Marketplace |
| Storage nodes | Single node | Two-node active-active |
| High availability | — | Automatic failover between nodes |
| Branching and versions | Yes | Yes |
| Revert in place | Yes | Yes — on hot branches; cold branches fork the version instead |
| Sleep and wake | Yes | Yes |
| Object cold tier | Licensed option — [ask us](mailto:hello@zettabranch.ai) | Yes, on by default |
| Clouds | AWS, Azure, GCP | AWS, Azure, GCP |

Both editions run the same platform and the same storage engine; what differs is high
availability and the object cold tier. Cloud infrastructure — VMs, NVMe, buckets,
egress — is billed by your cloud provider in either case.

Community Edition is governed by the [Community Edition
licence](https://zettabranch.ai/eula). Use it inside your own organization as much as you
like. Reselling it, or offering it to third parties as a hosted or managed service, needs a
separate written agreement — if that is the shape you have in mind, we would like to hear
from you: [hello@zettabranch.ai](mailto:hello@zettabranch.ai).

Community images are published in each cloud's public catalog — a public AMI on AWS, a
community gallery image on Azure, a public image family on GCP — and launch directly. The
deployer selects the right one for you.

**The object cold tier is a licensed option.** It is included in the Marketplace edition
and is not enabled by the free Community licence. If an object-backed tier fits your
workload — a large estate where most branches sit idle, and idle should cost bucket prices
rather than NVMe — email [hello@zettabranch.ai](mailto:hello@zettabranch.ai) for an evaluation
licence. We would rather set it up with you and tune it around your access pattern than
hand it over cold, so evaluations come with our time on them.

## Architecture

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/architecture-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="images/architecture-light.svg">
    <img width="880" alt="Zettabranch architecture: clients connect through the control plane to Postgres branches, which sit on the MayaScale engine's hot NVMe and cold object tiers" src="images/architecture-light.svg">
  </picture>
</p>

Zettabranch composes two layers and adds a control plane on top.

- **[CloudNativePG](https://github.com/cloudnative-pg/cloudnative-pg)** runs the Postgres
  itself — high availability, failover, upgrades, connection handling, backups. Every
  branch is a stock CNPG cluster running vanilla, unmodified Postgres.
- **MayaScale**, the Zettalane storage engine, provides the branching primitive. A branch
  is a ZVOL on a ZFS pool over local NVMe, and a fork is a ZFS clone of a version
  snapshot — instant at any size, with 8K blocks matching a Postgres page so only changed
  blocks are stored. The cold tier is a **second ZFS pool whose vdevs are object
  buckets**: a live pool, queried in place, that branches move to and from with
  `zfs send` / `zfs recv`. Both pools live on the same storage VM — the cold tier adds no
  server of its own.

The two pools are twins: same ZFS, same structure, same operations. One pool's vdevs are
local NVMe, the other's are object buckets — and that is the only difference between them.
It is why a sleeping branch is still a live database rather than an archive to restore.

### What "in seconds" actually means

A fork is usable in about ten seconds, and it is worth being precise about where those
seconds go, because almost none of them are the branch:

| | |
|---|---|
| The branch itself — the ZFS clone, however large the parent | **~150 ms** |
| Kubernetes and CloudNativePG bringing up a Postgres pod | ~8 s |
| Postgres starting on the cloned volume | ~1.4 s |

The clone is effectively free and does not grow with the database — forking a terabyte
costs what forking a gigabyte costs. What you wait for is a Postgres pod starting, which
is the same wait any CloudNativePG platform pays, and it is where the remaining work is:
keeping warm instances ready removes most of it without touching storage.

(Measured on a single-node Community deployment with an idle cluster. Treat them as
approximate — the shape is the point, not the third digit.)

On top of those, Zettabranch adds:

- a **branch operator** that owns every resource a branch needs, so deleting a branch
  reclaims its Postgres cluster, disk, and versions;
- a **SQL gateway** that routes connections by branch and wakes a sleeping branch on the
  first query, holding the connection while it comes back;
- a **REST API and web console** for projects, branches, versions, and scoped tokens;
- the **[`zettab` CLI](https://github.com/zettalane-systems/zettab)**, a git-shaped client
  over that API for terminals, CI, and agents.

### You do not need a Kubernetes cluster

Storage runs on its own nodes. Postgres and the control plane run on Kubernetes — and the
deployer installs that too, a single-node k3s on the client host it creates, with the CSI
driver, CloudNativePG and the Zettabranch services on top. There is no cluster to prepare,
no kubeconfig to hand over, and no Kubernetes knowledge needed to try it: you get a
`postgresql://` endpoint and a console.

### Already running AKS, GKE or EKS?

Point the deployer at your cluster and it installs there instead — add `--aks`, `--gke` or
`--eks` with the cluster's name:

```bash
./deploy-zettabranch.sh --cloud aws -n zb1 -l us-east-1 -k ~/.ssh/key.pem --eks my-cluster
```

Everything else is derived from the cluster itself, and **storage joins your cluster's own
network** — its VPC or VNet. Branches reach it by ordinary routing, so there is no peering
to arrange and nothing to expose outside the network you already run. Branches become
CloudNativePG clusters on your nodes; the CSI driver is a cluster-wide add-on that sits
alongside whatever else runs there.

Leave the name off and the deployer creates a cluster as well, and removes it on
`--destroy` — but only ever one it created itself, identified by a tag it wrote at
creation. A cluster you name is never created or deleted by us.

Two things worth knowing before you plan capacity: managed clusters cap pods per node far
lower than k3s does (Azure CNI defaults to 30), and CloudNativePG holds a pod slot for its
shutdown grace period after a branch is deleted. Branch density on a small managed cluster
is bounded by pod slots long before it is bounded by storage.

Full details — what is derived per cloud, the ownership model, and planning branch
density — are in **[MANAGED_KUBERNETES.md](MANAGED_KUBERNETES.md)**.

## Quick start

**Prerequisites**

- `terraform`, `git`, and `jq` on your machine
- Cloud credentials for the target account — `gcloud auth application-default login`,
  `aws configure`, or `az login`
- An SSH key (`-k`); on AWS the EC2 key-pair name is taken from the file's basename

**Step 1 — deploy**

```bash
git clone https://github.com/zettalane-systems/zettabranch
cd zettabranch
```

Pick your cloud. This is the free Community Edition; add `--marketplace` for high
availability.

```bash
# AWS
./deploy-zettabranch.sh --cloud aws -k ~/.ssh/mykey.pem -n zb1

# Azure
./deploy-zettabranch.sh --cloud azure -p <subscription-id> -g <resource-group> \
    -l westus -k ~/.ssh/id_rsa.pub -n zb1

# GCP
./deploy-zettabranch.sh --cloud gcp -p <project-id> -z us-central1-a \
    -k ~/.ssh/id_rsa.pub -n zb1
```

The whole thing takes a few minutes. Community Edition is a single storage node, so there
is no cluster to form: terraform brings up that node and a client host in about two minutes
— AWS and GCP are quicker than Azure — and the platform install adds a few more for the CSI
driver, CloudNativePG, and the Zettabranch operator and gateway, all pulled from public
container images. It finishes by printing your admin token, the console URL, and the
Postgres gateway endpoint.

`-b 2` enables the object cold tier, which needs a licence that carries it (above).
To install onto a Kubernetes cluster you
already run rather than the k3s the deployer builds, add `--aks`, `--gke` or `--eks` with
its name — see [Already running AKS, GKE or EKS?](#already-running-aks-gke-or-eks) above.

**Step 2 — create your first branch**

The installer puts the `zettab` CLI on the client and logs it in, so from there:

```bash
zettab project create acme
zettab create branch main -p acme

# load some data, then tag it
zettab version main --label v1 -p acme

# fork that version — instant, regardless of size
zettab create branch dev1 --from acme-main --at v1 -p acme

# connect
export DATABASE_URL="$(zettab branch url dev1 -p acme)"
psql "$DATABASE_URL"
```

`zettab branch tree` shows the branch tree with each branch's state and versions.
`zettab hibernate dev1` parks a branch; the next query wakes it.

**The CLI runs anywhere**, which is the point of it — CI runners, laptops, agent images.
It is a single static binary with no runtime to install:

```bash
curl -fsSL -o zettab \
  https://github.com/zettalane-systems/zettab/releases/latest/download/zettab_linux_amd64
sudo install -m 0755 zettab /usr/local/bin/zettab

zettab login --api http://<gateway-host>:30099 --token <admin-token>
```

Source and releases: **[zettalane-systems/zettab](https://github.com/zettalane-systems/zettab)**.
Every command is also a REST call, so anything without the CLI can use the API directly.

**Step 3 — tear down**

```bash
./deploy-zettabranch.sh --cloud <cloud> -n zb1 --destroy
```

## Where to go next

- **[zettabranch.ai/docs](https://zettabranch.ai/docs)** — deployment guide, branching
  model, cold tier, REST API, and CLI reference
- **[zettabranch.ai](https://zettabranch.ai)** — overview and use cases

## Getting help

If you are evaluating Zettabranch, we would like to hear from you. Open a
[GitHub issue](https://github.com/zettalane-systems/zettabranch/issues) or email
[hello@zettabranch.ai](mailto:hello@zettabranch.ai).
