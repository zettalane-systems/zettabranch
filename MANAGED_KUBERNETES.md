# Zettabranch on managed Kubernetes — AKS, GKE, EKS

Zettabranch installs onto a Kubernetes cluster you already run, or creates one for you.
Either way the storage joins **the cluster's own network**, so branches reach it by
ordinary VPC or VNet routing: there is no peering to arrange, and nothing is exposed
outside the network you already operate.

Branches become CloudNativePG clusters on your nodes. The ZettaLane CSI driver installs as
a cluster-wide add-on and sits alongside whatever else runs there.

## Usage

Add `--aks`, `--gke` or `--eks` with your cluster's name:

```bash
./deploy-zettabranch.sh --cloud aws   -n zb1 -l us-east-1 -k ~/.ssh/key.pem --eks my-cluster
./deploy-zettabranch.sh --cloud azure -n zb1 -g my-rg -l westus -k ~/.ssh/id_rsa.pub --aks my-cluster
./deploy-zettabranch.sh --cloud gcp   -n zb1 -p my-project -z us-central1-f -k ~/.ssh/id_rsa.pub --gke my-cluster
```

Leave the name off and the deployer creates a cluster as well, sized with
`--client-machine-type`:

```bash
./deploy-zettabranch.sh --cloud aws -n zb1 -l us-east-1 -k ~/.ssh/key.pem --eks
```

Tear down with `--destroy` and the same flags.

### Requirements

- The cluster must be running and reachable — `kubectl get nodes` should work before you
  start. A cluster still being created will fail with a message telling you to wait.
- The usual cloud CLI, authenticated: `az`, `gcloud`, or `aws` plus `eksctl`.
- The region or zone must be passed or discoverable: `-l` on AWS and Azure, `-z` on GCP.
  On AWS, `AWS_REGION` or your `aws configure` default is used if `-l` is absent.

## What the deployer works out for itself

You give it a cluster name; everything else is read from the cluster:

| | read from the cluster | used for |
|---|---|---|
| **AKS** | node resource group, VNet, subnet, node CIDR | storage joins that VNet; NSG opened to the node subnet |
| **EKS** | VPC id, subnet CIDRs | storage joins that VPC; security group opened to the node subnets |
| **GKE** | network name | storage lands on the same network |

### GKE: default VPC only

The GCP storage module attaches its nodes to the `default` network. A cluster on a custom
VPC is refused up front rather than deployed somewhere its pods cannot reach. A cluster the
deployer creates goes in `default` too, so the two are co-located by construction.

If you run GKE on a custom VPC, contact hello@zettabranch.ai — this is a storage-module
change, not a limitation of the platform.

## What `--destroy` removes

Zettabranch, the CSI driver, its StorageClasses and VolumeSnapshotClass, and the namespace
it created. **CloudNativePG is left alone**, since other workloads on your cluster may use
it.

**A cluster you named is never deleted.** Only a cluster the deployer created for this
deployment is removed, identified by a tag written when it was created. Passing
`--skip-client` keeps a created cluster as well.

Networks are never removed on GKE or EKS: a cluster created there lives in the account's
default VPC, which is not ours to delete. On Azure the deployer removes a VNet it created,
and only when no other subnets remain in it.

## Planning capacity

Two limits decide how many branches a cluster holds, and neither is storage:

- **Pods per node.** Managed clusters cap this far lower than k3s does — Azure CNI defaults
  to 30 per node, and AWS varies by instance type. Each running branch is a pod.
- **Shutdown grace period.** CloudNativePG holds a pod slot for its configured
  `stopDelay` after a branch is deleted, so slots free up gradually rather than at once.
  A burst of deletes then creates can queue behind it.

Branch density on a small managed cluster is bounded by pod slots long before it is bounded
by disk, because copy-on-write branches share their parent's blocks.

## Checks before anything is created

The deployer validates first and creates second, so a mistake costs nothing:

- Arguments are checked before any cluster or storage is built.
- The cluster is resolved and confirmed reachable before storage is deployed.
- The CSI step refuses to create a cluster: if the named one cannot be found, it stops
  rather than building a second cluster of the same name in another region or zone.
- Region, zone and project are each validated separately, so an error names the flag that
  is actually wrong.

## Getting help

Open an issue at https://github.com/zettalane-systems/zettabranch/issues or email
hello@zettabranch.ai. Include the transcript the deployer prints — it records every step of
the run.
