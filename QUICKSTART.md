# Quickstart

Deploy Zettabranch into your own cloud, create a branch, connect, and watch it sleep
and wake. About 15 minutes, most of it terraform.

## 0. Prerequisites

- `terraform` and `jq` installed locally
- Cloud credentials for the target account:
  - **GCP** — `gcloud auth application-default login`, a project id
  - **AWS** — `aws configure`, an EC2 key pair name
  - **Azure** — `az login`, a subscription id
- **Marketplace image accepted once** in that account (the deployer reminds you)
- An SSH public key — default `~/.ssh/id_rsa.pub` (override with `--ssh-key`)
- A **client host** with Kubernetes:
  - a VM in the same network where the installer brings up k3s, **or**
  - a managed cluster (EKS/GKE/AKS) whose kubeconfig is on that host

## 1. Deploy

```bash
git clone https://github.com/zettalane-systems/zettabranch
cd zettabranch
```

Pick your cloud:

```bash
# GCP
./deploy-zettabranch.sh --cloud gcp   --project <PROJECT_ID> --zone us-central1-a \
    --cluster zb1 --client-host <CLIENT_IP>

# AWS
./deploy-zettabranch.sh --cloud aws   --key-pair <KEY_PAIR> --region us-east-1 \
    --cluster zb1 --client-host <CLIENT_IP>

# Azure
./deploy-zettabranch.sh --cloud azure --subscription <SUB_ID> --location eastus \
    --cluster zb1 --client-host <CLIENT_IP>
```

What happens:
1. **Storage** — terraform brings up a two-node MayaScale cluster (marketplace image).
2. **Platform** — the installer runs on `--client-host`: CSI driver → CloudNativePG →
   operator + gateway, all from public container images.

> Leave off `--client-host` and the deployer finishes the storage phase, then **prints
> the exact `install-pgbranch.sh` command** (with your cluster's values filled in) to run
> on a client yourself.

At the end you'll see:

```
ADMIN TOKEN : ****************
CONSOLE     : http://<client>:9099
GATEWAY     : <client>:5432
```

Keep the token — it authorizes the REST API and console.

## 2. Create a project and a branch

Four equivalent interfaces — the `zettab` CLI, the web console, the REST API, or plain
Kubernetes. The installer puts the CLI on the client and logs it in, so it is the
quickest way in:

**CLI:**

```bash
zettab project create acme
zettab create branch main -p acme

# tag a version, then fork it -- instant, whatever the database size
zettab version main --label v1 -p acme
zettab create branch agent-run-4711 --from acme-main --at v1 -p acme

export DATABASE_URL="$(zettab branch url agent-run-4711 -p acme)"
```

`zettab branch tree` shows the branch tree with each branch's state and versions.
The CLI is a single static binary, so it runs in CI and agent images too:
[zettalane-systems/zettab](https://github.com/zettalane-systems/zettab).

**Kubernetes (declarative):**

```yaml
# branch.yaml
apiVersion: branch.mayascale.io/v1alpha1
kind: Branch
metadata:
  name: agent-run-4711
spec:
  storage:
    sizeGi: 4
    storageClass: cnpg-mayascale        # hot tier
  compute:
    instances: 1
  scaleToZero:
    idleAfter: 30m                       # sleep after 30 min idle
```

```bash
kubectl apply -f branch.yaml
kubectl get branch agent-run-4711 -w     # wait for phase: Ready
```

Fork an existing branch at a version by adding `spec.parent` + `spec.source`:

```yaml
spec:
  parent: main
  source: { type: VolumeSnapshot, version: v3 }
```

**REST API:**

```bash
GW=<client>:9099 ; TOKEN=<admin-token>
curl -sX POST http://$GW/v1/projects/acme/branches \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"name":"agent-run-4711","sizeGi":4,"idleAfter":"30m"}'
```

## 3. Connect

Ask for the connection string (points at the gateway, which wakes the branch on the
first query):

```bash
curl -s http://$GW/v1/projects/acme/branches/agent-run-4711/credentials \
  -H "Authorization: Bearer $TOKEN" | jq -r .uri
# postgres://app:…@<client>:5432/agent-run-4711
```

```bash
psql "postgres://app:…@<client>:5432/agent-run-4711"
agent-run-4711=# ALTER TABLE orders ADD COLUMN risk_score real;   -- real, writable Postgres
```

## 4. Sleep & wake

Walk away — after `idleAfter`, the branch powers down its compute on its own. Come
back and the first query wakes it on the **same connection string**; the gateway holds
your connection while it comes up. No restore job, no new endpoint.

```bash
# force it, or just let it idle
curl -sX POST http://$GW/v1/projects/acme/branches/agent-run-4711/hibernate -H "Authorization: Bearer $TOKEN"
psql "postgres://app:…@<client>:5432/agent-run-4711" -c 'select now();'   # wakes it
```

## 5. (Add-on) Object cold tier

By default a sleeping branch keeps its data on fast NVMe. Enable the **cold tier** and
idle branches move to object storage instead — cheap to keep, and still a live database
that wakes on a query. Redeploy (or run the installer) with `--cold-pool <name>` once
the cluster's cold pool exists.

The cold tier is a licensed option and is not enabled by the Community licence — email
hello@zettabranch.ai for an evaluation licence, or deploy with `--marketplace`.

## 6. Tear down

```bash
./deploy-zettabranch.sh --cloud <cloud> --cluster zb1 --destroy
```

---

Trouble? The installer is re-runnable (each step guards on "already installed"), so you
can re-run phase 2 on the client safely. Questions → hello@zettabranch.ai.
