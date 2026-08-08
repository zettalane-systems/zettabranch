#!/bin/bash
# Copyright (c) 2026 ZettaLane Systems, LLC.
# All Rights Reserved.
#
# install-zettabranch-k8s.sh -- install Zettabranch onto an EXISTING managed Kubernetes
# cluster: AKS, GKE or EKS. The clouds differ in exactly two places -- which CSI installer
# runs (step 1) and whether the snapshot controller is already there (step 2).
#
# The sibling install-zettabranch.sh targets the single-node k3s that deploy-zettabranch.sh
# stands up on a client host. This one assumes YOUR cluster: it never installs Kubernetes,
# never touches containerd, and talks to the cluster through your kubeconfig. Branch pods
# run on your nodes; storage stays on its own MayaScale VMs, reached over NVMe-oF.
#
# Deploy the storage side WITHOUT a client, then point this at the cluster:
#   deploy-zettabranch.sh --cloud azure --skip-client -n zbtest ... (storage only)
#   az aks get-credentials -g <rg> -n <cluster>
#   ./install-zettabranch-k8s.sh --platform aks --backend-json ./csi_backend.json
#
# Usage:
#   ./install-zettabranch-k8s.sh --platform <aks|gke|eks> --backend-json <file> [options]
#
#   --platform <p>      aks | gke | eks  (default: guessed from the kube context)
#   --backend-json <f>  REQUIRED. Storage endpoints + pools for the CSI driver, written by
#                       the storage deploy (validate-mayascale.sh --csi stages it as
#                       csi_backend.json). Same file aks-csi.sh takes.
#   --kubeconfig <f>    kubeconfig to use (default: $KUBECONFIG, else ~/.kube/config)
#   --context <name>    kube context, when the file holds several
#   --namespace <ns>    install namespace (default: zettabranch)
#   --cold-pool <name>  enable the object cold tier and name the cold pool
#   --hot-pool <name>   hot pool (default: first pool in the backend json)
#   --admin-token <t>   admin API token (default: generated)
#   --internal-lb       annotate the gateway LB as internal (VNet-only, recommended)
#   --console-lb        expose the console on a LoadBalancer too (default: port-forward)
#   --pgb-version <v>   chart version to install (default: newest published)
#   --skip-csi          the CSI driver is already installed; skip step 1
#   --keep-cluster      with --uninstall: never delete the cluster, even one we created.
#                       What `--skip-client` means on the managed path -- the client here
#                       IS the cluster.
#   --uninstall         remove Zettabranch + the CSI driver from the cluster. Deletes the
#                       CLUSTER only if we created it (tagged zettalane-created=true);
#                       a cluster you brought is left running with your other workloads.
#   --dry-run           print what would run, change nothing
#
# WHAT THIS DOES NOT DO -- the cluster must already be built to reach the storage:
#   * be in (or peered to) the storage VNet, with the storage NSG open to the node subnet
#     on 4430+ so nvme-of can connect;
#   * have nvme-tcp loadable on the nodes (Ubuntu node images: preinstalled).
#   AKS_CSI_DEPLOYMENT.md in the terraform repo is the runbook for standing that up; this
#   script checks what it can and tells you what it cannot.
set -uo pipefail

BACKEND="" KUBECONFIG_ARG="" CONTEXT="" NS="zettabranch" PLATFORM=""
# Passed to the per-cloud CSI installer so it targets YOUR cluster/network instead of
# building our test topology. Empty = let that script use its own defaults.
AKS_RG="" AKS_VNET="" AKS_SUBNET_NAME="" AKS_CLUSTER="" AKS_ROUTE_TABLE=""
OWNER_DEPLOYMENT=""
GKE_ZONE="" GKE_PROJECT="" EKS_REGION="" SHOW_VALIDATE=0
COLD_POOL="" HOT_POOL="" ADMIN_TOKEN="" PGB_VERSION=""
INTERNAL_LB=0 CONSOLE_LB=0 SKIP_CSI=0 DRY=0 UNINSTALL=0 KEEP_CLUSTER=0
PGB_CHART="${PGB_CHART:-oci://ghcr.io/zettalane-systems/charts/zettabranch}"

G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; Z=$'\e[0m'
log(){ echo "${G}[zettabranch-k8s]${Z} $*"; }
warn(){ echo "${Y}[zettabranch-k8s] WARN:${Z} $*" >&2; }
die(){ echo "${R}[zettabranch-k8s] ERROR:${Z} $*" >&2; exit 1; }
run(){ if [ "$DRY" = 1 ]; then echo "  + $*"; else "$@"; fi; }

# Transcript, for when this is run standalone. When deploy-zettabranch.sh exec's us it has
# already redirected, and inheriting that is fine -- we simply do not add a second file.
if [ -z "${ZB_TRANSCRIPT:-}" ]; then
    LOGDIR="$(dirname "$0")/deploy-results"; mkdir -p "$LOGDIR" 2>/dev/null || LOGDIR=/tmp
    LOGFILE="$LOGDIR/install-k8s-$(date +%Y%m%d_%H%M%S).log"
    export ZB_TRANSCRIPT="$LOGFILE"
    exec > >(tee -a "$LOGFILE") 2>&1
    trap 'log "transcript: $LOGFILE (exit $?)"' EXIT
    log "transcript: $LOGFILE"
fi

while [ $# -gt 0 ]; do case "$1" in
  --platform)     PLATFORM=$2; shift 2 ;;
  --resource-group) AKS_RG=$2; shift 2 ;;
  --vnet)         AKS_VNET=$2; shift 2 ;;
  --subnet)       AKS_SUBNET_NAME=$2; shift 2 ;;
  --cluster)      AKS_CLUSTER=$2; shift 2 ;;
  --owner)        OWNER_DEPLOYMENT=$2; shift 2 ;;
  --validate)     SHOW_VALIDATE=1; shift ;;   # undocumented: internal regression gates
  --zone)         GKE_ZONE=$2; shift 2 ;;
  --region)       EKS_REGION=$2; shift 2 ;;
  --project)      GKE_PROJECT=$2; shift 2 ;;
  --route-table)  AKS_ROUTE_TABLE=$2; shift 2 ;;
  --backend-json) BACKEND=$2; shift 2 ;;
  --kubeconfig)   KUBECONFIG_ARG=$2; shift 2 ;;
  --context)      CONTEXT=$2; shift 2 ;;
  --namespace)    NS=$2; shift 2 ;;
  --cold-pool)    COLD_POOL=$2; shift 2 ;;
  --hot-pool)     HOT_POOL=$2; shift 2 ;;
  --admin-token)  ADMIN_TOKEN=$2; shift 2 ;;
  --pgb-version)  PGB_VERSION=$2; shift 2 ;;
  --internal-lb)  INTERNAL_LB=1; shift ;;
  --console-lb)   CONSOLE_LB=1; shift ;;
  --skip-csi)     SKIP_CSI=1; shift ;;
  --uninstall)    UNINSTALL=1; shift ;;
  --keep-cluster) KEEP_CLUSTER=1; shift ;;
  --dry-run)      DRY=1; shift ;;
  -h|--help)      sed -n '4,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "unknown option: $1" ;;
esac; done

# ---- tools + cluster reachability -------------------------------------------
for t in kubectl helm; do command -v $t >/dev/null || die "$t not found on PATH"; done
# Not needed to REMOVE things -- teardown often happens when the storage (and its
# backend json) is already gone.
if [ "$UNINSTALL" != 1 ]; then
    [ -n "$BACKEND" ] || die "--backend-json is required (the storage deploy writes csi_backend.json)"
    [ -f "$BACKEND" ] || die "backend json not found: $BACKEND"
fi
[ -n "$KUBECONFIG_ARG" ] && export KUBECONFIG="$KUBECONFIG_ARG"
K=(kubectl); [ -n "$CONTEXT" ] && K+=(--context "$CONTEXT")
HELM=(helm);  [ -n "$CONTEXT" ] && HELM+=(--kube-context "$CONTEXT")

# On --uninstall an unreachable cluster is not fatal: there is nothing left to remove
# from inside it, and stopping here would strand a cluster WE created (the ownership
# check and the delete are below). Only the install path truly needs the API.
REACHABLE=1
if ! "${K[@]}" version >/dev/null 2>&1; then
    [ "$UNINSTALL" = 1 ] || die "cannot reach the cluster -- check kubeconfig/context"
    REACHABLE=0
    log "cluster API unreachable -- skipping in-cluster cleanup, still checking ownership"
fi
# The kubecontext can be left over from another deploy; --cluster is what we were
# actually asked to act on, so prefer it in the log.
CLUSTER=${AKS_CLUSTER:-$("${K[@]}" config current-context 2>/dev/null || echo "?")}
NODES=$("${K[@]}" get nodes --no-headers 2>/dev/null | wc -l)
log "cluster: $CLUSTER  ($NODES nodes)  namespace: $NS"

# Guess the platform from the node's provider when not told: AKS nodes are azure://,
# GKE gce://, EKS aws://. Guessing beats asking, but a wrong guess picks the wrong CSI
# installer, so say what we concluded.
if [ -z "$PLATFORM" ]; then
    PROVIDER=$("${K[@]}" get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null)
    case "$PROVIDER" in
        azure*) PLATFORM=aks ;;
        gce*)   PLATFORM=gke ;;
        aws*)   PLATFORM=eks ;;
        *)      die "could not tell which cloud this cluster is on (providerID='$PROVIDER') -- pass --platform aks|gke|eks" ;;
    esac
    log "platform: $PLATFORM (from providerID)"
fi
case "$PLATFORM" in aks|gke|eks) ;; *) die "--platform must be aks, gke or eks (got '$PLATFORM')" ;; esac

# This installer is for MANAGED clusters. On k3s the sibling script is the right one --
# it imports images into containerd and uses NodePort, which fits a single client host.
if "${K[@]}" get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}' 2>/dev/null | grep -qi k3s; then
    warn "this looks like a k3s node -- install-zettabranch.sh is the script for that"
fi

# ---- uninstall --------------------------------------------------------------
# Removes what WE installed and nothing else. The asymmetry matters: a customer's
# cluster runs their other workloads, so deleting it because we finished with the
# storage would be indefensible. Only a cluster this tooling created is disposable,
# and it says so in a tag written at creation time.
if [ "$UNINSTALL" = 1 ]; then
    log "uninstalling Zettabranch from $CLUSTER"
    if [ "$REACHABLE" = 1 ]; then
    # ORDER MATTERS. A VolumeSnapshot carries the finalizer
    # `snapshot.storage.kubernetes.io/volumesnapshot-bound-protection`, which only the CSI
    # snapshot controller can clear. Remove the driver first and any surviving snapshot
    # becomes unresolvable -- `delete ns` then hangs in Terminating FOREVER, with the
    # namespace's own status the only place that says why. So: tear down the workloads
    # and their snapshots WHILE the driver is still running, and only then remove it.
    log "  draining branches and snapshots (before the driver goes)"
    run "${K[@]}" -n "$NS" delete cluster.postgresql.cnpg.io --all --ignore-not-found \
        --timeout=180s >/dev/null 2>&1 || true
    run "${K[@]}" -n "$NS" delete volumesnapshot --all --ignore-not-found \
        --timeout=180s >/dev/null 2>&1 || true
    # Belt and braces: anything still holding that finalizer would deadlock the namespace,
    # and by the next step there is nothing left alive to clear it.
    for vs in $("${K[@]}" -n "$NS" get volumesnapshot -o name 2>/dev/null); do
        warn "snapshot $vs did not delete cleanly -- clearing its finalizer"
        run "${K[@]}" -n "$NS" patch "$vs" --type=merge \
            -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
    done

    run "${HELM[@]}" uninstall zettabranch -n "$NS" >/dev/null 2>&1 || true
    # release is named csi-mayascale (namespace zettalane-csi), not after the namespace
    run "${HELM[@]}" uninstall csi-mayascale -n zettalane-csi >/dev/null 2>&1 || true
    for sc in cnpg-mayascale cnpg-mayascale-cold; do
        run "${K[@]}" delete sc "$sc" --ignore-not-found >/dev/null 2>&1 || true
    done
    run "${K[@]}" delete volumesnapshotclass csi-mayascale-vsc --ignore-not-found >/dev/null 2>&1 || true
    run "${K[@]}" delete ns "$NS" --ignore-not-found --timeout=120s >/dev/null 2>&1 || \
        warn "namespace $NS is still terminating -- check:
       kubectl get ns $NS -o jsonpath='{.status.conditions}'"
    echo "  removed: zettabranch, CSI driver, StorageClasses, VolumeSnapshotClass, namespace $NS"
    echo "  left alone: CloudNativePG (other workloads may use it)"
    fi

    if [ "$KEEP_CLUSTER" = 1 ]; then
        echo "  --keep-cluster: leaving $AKS_CLUSTER running (and its network)"
    elif [ "$PLATFORM" = aks ] && [ -n "$AKS_CLUSTER" ] && [ -n "$AKS_RG" ]; then
        # The stamp, not the tooling tag: aks-csi.sh tags EVERY cluster it makes,
        # including one you built by hand and passed in by name. Only a cluster this
        # deployment created carries its name, and only that is ours to delete.
        OWNED=$(az aks show -g "$AKS_RG" -n "$AKS_CLUSTER" \
                 --query 'tags."zettalane-deployment"' -o tsv 2>/dev/null || true)
        if [ -n "$OWNER_DEPLOYMENT" ] && [ "$OWNED" = "$OWNER_DEPLOYMENT" ]; then
            log "cluster $AKS_CLUSTER was created by this tooling -- deleting it"
            run az aks delete -g "$AKS_RG" -n "$AKS_CLUSTER" --yes
            # ...and the VNet we made for it, but only if nothing else moved in: a
            # subnet we did not create means someone is using this network now.
            if [ -n "$AKS_VNET" ]; then
                # Ours: the AKS node subnet AND the storage subnet -- both were created
                # by this tooling in a VNet it also created. `--skip-client` makes the
                # storage teardown PRESERVE its subnet (it is "shared with the client"),
                # so counting it as somebody else's would keep the VNet alive forever.
                LEFT=$(az network vnet subnet list -g "$AKS_RG" --vnet-name "$AKS_VNET" \
                        --query "length([?!contains(name, 'aks-') && name != 'mayascale-subnet' && name != 'mayascale-backend-subnet'])" \
                        -o tsv 2>/dev/null || echo 1)
                if [ "$LEFT" = "0" ]; then
                    log "deleting VNet $AKS_VNET (created with the cluster, now empty)"
                    run az network vnet delete -g "$AKS_RG" -n "$AKS_VNET" 2>/dev/null || true
                else
                    echo "  VNet $AKS_VNET left: $LEFT subnet(s) not ours"
                fi
            fi
        else
            echo "  cluster $AKS_CLUSTER is YOURS${OWNER_DEPLOYMENT:+ (not created by deployment $OWNER_DEPLOYMENT)} -- left running"
        fi
    elif [ "$PLATFORM" = eks ] && [ -n "$AKS_CLUSTER" ] && [ -n "$EKS_REGION" ]; then
        # No VPC cleanup: a cluster we create goes in the account's DEFAULT VPC, which
        # is not ours to remove.
        OWNED=$(aws eks describe-cluster --name "$AKS_CLUSTER" --region "$EKS_REGION" \
                 --query 'cluster.tags."zettalane-deployment"' --output text 2>/dev/null || true)
        if [ -n "$OWNER_DEPLOYMENT" ] && [ "$OWNED" = "$OWNER_DEPLOYMENT" ]; then
            log "cluster $AKS_CLUSTER was created by this tooling -- deleting it"
            run eksctl delete cluster --name "$AKS_CLUSTER" --region "$EKS_REGION" --wait
        else
            echo "  cluster $AKS_CLUSTER is YOURS${OWNER_DEPLOYMENT:+ (not created by deployment $OWNER_DEPLOYMENT)} -- left running"
        fi
    elif [ "$PLATFORM" = gke ] && [ -n "$AKS_CLUSTER" ] && [ -n "$GKE_ZONE" ]; then
        # No network cleanup here on purpose: a GKE cluster we create lives on the
        # DEFAULT VPC, which is the project's, not ours.
        OWNED=$(gcloud container clusters describe "$AKS_CLUSTER" --zone "$GKE_ZONE" \
                 ${GKE_PROJECT:+--project "$GKE_PROJECT"} \
                 --format='value(resourceLabels.zettalane-deployment)' 2>/dev/null || true)
        if [ -n "$OWNER_DEPLOYMENT" ] && [ "$OWNED" = "$OWNER_DEPLOYMENT" ]; then
            log "cluster $AKS_CLUSTER was created by this tooling -- deleting it"
            run gcloud container clusters delete "$AKS_CLUSTER" --zone "$GKE_ZONE" \
                ${GKE_PROJECT:+--project "$GKE_PROJECT"} --quiet
        else
            echo "  cluster $AKS_CLUSTER is YOURS${OWNER_DEPLOYMENT:+ (not created by deployment $OWNER_DEPLOYMENT)} -- left running"
        fi
    fi
    exit 0
fi

# ---- 1. CSI driver ----------------------------------------------------------
# Delegated: aks-csi.sh already does the Azure-specific work (public ghcr image + OCI
# chart, nvme-tcp loader, node labels) and is the path validated end-to-end.
log "1/5 ZettaLane CSI driver"
if [ "$SKIP_CSI" = 1 ]; then
    echo "  --skip-csi: assuming the driver is installed"
elif "${K[@]}" get deploy -n zettalane-csi csi-mayascale-controller >/dev/null 2>&1; then
    echo "  csi-mayascale-controller already present -- skipping"
else
    CSI_SH=""; WANT="${PLATFORM}-csi.sh"
    for d in "$(dirname "$0")/terraform" "$(dirname "$0")/.." "${ZB_TF_DIR:-/nonexistent}"; do
        [ -x "$d/$WANT" ] && { CSI_SH="$d/$WANT"; break; }
    done
    [ -n "$CSI_SH" ] || die "$WANT not found -- clone zettalane-terraform beside this script
       (deploy-zettabranch.sh does that), or install the driver yourself and re-run with
       --skip-csi"
    # The per-cloud script reads these from the environment. Setting them makes it work
    # ON your cluster + network (associate the storage route table with YOUR node subnet,
    # open the storage NSG to it) instead of creating our test cluster and subnet.
    CSI_ENV=()
    [ -n "$AKS_RG" ]          && CSI_ENV+=("RG=$AKS_RG")
    [ -n "$AKS_VNET" ]        && CSI_ENV+=("VNET=$AKS_VNET")
    [ -n "$AKS_SUBNET_NAME" ] && CSI_ENV+=("AKS_SUBNET=$AKS_SUBNET_NAME")
    [ -n "$AKS_ROUTE_TABLE" ] && CSI_ENV+=("ROUTE_TABLE=$AKS_ROUTE_TABLE")
    CSI_ARGS=(--backend-json "$BACKEND")
    # --zone/--project are NOT optional: without them gke-csi.sh defaults to its own
    # zone, fails to find the cluster there, and CREATES A SECOND ONE of the same name
    # in the wrong zone. --no-create is the belt to that braces -- by the time we are
    # installing a driver, the cluster must already exist.
    [ -n "$AKS_CLUSTER" ] && CSI_ARGS+=(--cluster "$AKS_CLUSTER")
    if [ "$PLATFORM" = aks ]; then
        [ -n "$AKS_RG" ] || die "aks needs --resource-group (the cluster's group)"
        CSI_ARGS+=(--no-create)
    elif [ "$PLATFORM" = gke ]; then
        [ -n "$GKE_ZONE" ] || die "gke needs --zone (the cluster's zone)"
        CSI_ARGS+=(--zone "$GKE_ZONE" --no-create)
        [ -n "$GKE_PROJECT" ] && CSI_ARGS+=(--project "$GKE_PROJECT")
    elif [ "$PLATFORM" = eks ]; then
        [ -n "$EKS_REGION" ] || die "eks needs --region (the cluster's region)"
        CSI_ARGS+=(--region "$EKS_REGION" --no-create)
    fi
    log "  running ${CSI_ENV[*]:-} $CSI_SH ${CSI_ARGS[*]}"
    run env "${CSI_ENV[@]}" bash "$CSI_SH" "${CSI_ARGS[@]}" || die "CSI driver install failed"
fi

# If a cluster name was given and no explicit context, bind to that cluster now:
# `get-credentials` writes a context named after it. Without
# this, everything below would target whatever context happened to be current.
if [ -n "$AKS_CLUSTER" ] && [ -z "$CONTEXT" ]; then
    if kubectl config get-contexts -o name 2>/dev/null | grep -qx "$AKS_CLUSTER"; then
        CONTEXT="$AKS_CLUSTER"
        K=(kubectl --context "$CONTEXT"); HELM=(helm --kube-context "$CONTEXT")
        "${K[@]}" version >/dev/null 2>&1 || die "context $CONTEXT is not reachable"
        log "bound to cluster $CONTEXT ($("${K[@]}" get nodes --no-headers 2>/dev/null | wc -l) nodes)"
    else
        warn "no kube context named $AKS_CLUSTER -- continuing on $("${K[@]}" config current-context 2>/dev/null)"
    fi
fi

# ---- 2. snapshots -----------------------------------------------------------
# AKS and GKE ship the snapshot controller; EKS does not, and there it must be installed
# before anything can take a version. We only add the VolumeSnapshotClass -- versions and
# forks are VolumeSnapshots of a branch's PVC.
log "2/5 VolumeSnapshotClass"
if ! "${K[@]}" get crd volumesnapshots.snapshot.storage.k8s.io >/dev/null 2>&1; then
    if [ "$PLATFORM" = eks ]; then
        die "snapshot CRDs missing -- EKS does not ship the snapshot controller. Install
       external-snapshotter (CRDs + controller) first; ${PLATFORM}-csi.sh does this when
       run without --skip-csi."
    fi
    die "snapshot CRDs missing on a $PLATFORM cluster, which normally ships the snapshot
       controller. Install external-snapshotter before continuing."
fi
# NAME MATTERS: the operator asks for csi-mayascale-vsc by name (same as
# terraform/install-snapshotter.sh creates on the k3s path). A differently-named class
# is not a fallback -- snapshots fail with "snapshot class not found", versions never
# become ready, and forks are blocked behind them.
if "${K[@]}" get volumesnapshotclass csi-mayascale-vsc >/dev/null 2>&1; then
    echo "  csi-mayascale-vsc VolumeSnapshotClass already present -- skipping"
elif [ "$DRY" = 1 ]; then
    echo "  + would create VolumeSnapshotClass csi-mayascale-vsc"
else
    cat <<YAML | "${K[@]}" apply -f -
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata: { name: csi-mayascale-vsc }
driver: csi-mayascale.zettalane.com
deletionPolicy: Delete
YAML
fi

# ---- 3. CloudNativePG -------------------------------------------------------
# Same source as the k3s path (terraform/install-cnpg.sh): the upstream Helm chart, not a
# pinned manifest -- so both installers track the same CNPG rather than drifting apart.
log "3/5 CloudNativePG"
if "${K[@]}" get deploy -A 2>/dev/null | grep -q cloudnative-pg; then
    echo "  CNPG already present -- skipping"
else
    run "${HELM[@]}" repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null 2>&1 || true
    run "${HELM[@]}" repo update cnpg >/dev/null 2>&1 || true
    run "${HELM[@]}" upgrade --install cnpg cnpg/cloudnative-pg \
        -n cnpg-system --create-namespace --wait --timeout 6m || die "CNPG install failed"
fi

# ---- 4. StorageClasses ------------------------------------------------------
# The pool names come from the storage side, not from Kubernetes: the driver carves zvols
# on a named pool. Derive the hot pool from the backend json when not given.
log "4/5 StorageClasses"
if [ -z "$HOT_POOL" ]; then
    HOT_POOL=$(python3 -c "
import json,sys
print(next(iter(json.load(open('$BACKEND')).get('pools',{})),''))" 2>/dev/null || true)
fi
[ -n "$HOT_POOL" ] || die "could not derive the hot pool from $BACKEND -- pass --hot-pool"
echo "  hot pool: $HOT_POOL${COLD_POOL:+   cold pool: $COLD_POOL}"

mk_sc(){ # name, extra params
    if "${K[@]}" get sc "$1" >/dev/null 2>&1; then echo "  $1 already present -- skipping"; return; fi
    if [ "$DRY" = 1 ]; then echo "  + would create StorageClass $1"; return; fi
    cat <<YAML | "${K[@]}" apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: { name: $1 }
provisioner: csi-mayascale.zettalane.com
parameters: { protocol: nvme-of, pool: $HOT_POOL, fsType: xfs$2 }
reclaimPolicy: Delete
volumeBindingMode: Immediate
YAML
}
mk_sc cnpg-mayascale ""
# thin on cold: a cold twin holds an idle branch's delta -- reserving full volsize against
# the cold pool is what breaks "pay only for what changed".
[ -n "$COLD_POOL" ] && mk_sc cnpg-mayascale-cold ", coldPool: $COLD_POOL, thin: \"true\""

# Durable-by-default: with a cold pool, branches land on the cold SC so idle-sleep and
# drain protect them. The user never picks hot vs cold -- the deployment decides.
DEFAULT_SC=cnpg-mayascale
[ -n "$COLD_POOL" ] && DEFAULT_SC=cnpg-mayascale-cold

# ---- 5. Zettabranch ---------------------------------------------------------
log "5/5 Zettabranch operator + gateway"
[ -n "$ADMIN_TOKEN" ] || ADMIN_TOKEN="zb_$(head -c24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c32)"
run "${K[@]}" create namespace "$NS" >/dev/null 2>&1 || true

SET=(--set namespace="$NS" --set hotStorageClass="$DEFAULT_SC" --set apiToken="$ADMIN_TOKEN")
# Internal LB by default is the safer shape: the gateway carries Postgres traffic and the
# console carries an admin token -- neither wants a public IP unless you ask for it.
# Each cloud spells "internal load balancer" differently; the wrong key is silently
# ignored and you get a PUBLIC IP on the Postgres endpoint.
if [ "$INTERNAL_LB" = 1 ]; then
    case "$PLATFORM" in
        # --set-string, NOT --set: an annotation value must be a STRING. `--set ...=true`
        # types it as a bool and the API server rejects the object with
        # "cannot unmarshal bool into ObjectMeta" -- which reads like a chart bug.
        aks) SET+=(--set-string 'gateway.service.annotations.service\.beta\.kubernetes\.io/azure-load-balancer-internal=true') ;;
        gke) SET+=(--set-string 'gateway.service.annotations.networking\.gke\.io/load-balancer-type=Internal') ;;
        eks) SET+=(--set-string 'gateway.service.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-scheme=internal') ;;
    esac
fi
[ "$CONSOLE_LB" = 1 ] && SET+=(--set console.service.type=LoadBalancer)
[ -n "$PGB_VERSION" ] && SET+=(--version "$PGB_VERSION")

run "${HELM[@]}" upgrade --install zettabranch "$PGB_CHART" -n "$NS" "${SET[@]}" \
    || die "helm install failed"
[ "$DRY" = 1 ] || "${K[@]}" -n "$NS" rollout status deploy/pg-branch-operator --timeout=180s

# gatewayHost is what the CLI and psql connect to, so it has to be the LB address rather
# than a pod IP. The LB takes a moment to get one; poll instead of guessing.
GW=""
if [ "$DRY" != 1 ]; then
    for i in $(seq 1 30); do
        GW=$("${K[@]}" -n "$NS" get svc pg-branch-gateway \
             -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)
        [ -n "$GW" ] && break
        sleep 5
    done
    if [ -n "$GW" ]; then
        run "${HELM[@]}" upgrade zettabranch "$PGB_CHART" -n "$NS" --reuse-values \
            --set gatewayHost="$GW" >/dev/null || warn "could not set gatewayHost -- set it by hand"
    else
        warn "gateway LoadBalancer has no address yet; once it does:
       helm upgrade zettabranch $PGB_CHART -n $NS --reuse-values --set gatewayHost=<addr>"
    fi
fi

cat <<EOF

${G}Zettabranch is up on $CLUSTER.${Z}

  ADMIN TOKEN : $ADMIN_TOKEN
  gateway     : ${GW:-<pending LoadBalancer>}:5432   (psql -d <branch>)
  console     : kubectl -n $NS port-forward svc/pg-branch-console 9099:9099
                then http://localhost:9099 with the token above
  namespace   : $NS
  branch SC   : $DEFAULT_SC

  zettab login --api http://localhost:9099 --token $ADMIN_TOKEN
EOF

# --validate adds our regression gates. They live in the operator source tree, which a
# customer deploy does not have, so printing them by default is an instruction nobody can
# follow -- and it advertises internal tooling on someone else's terminal. Deliberately
# absent from --help for the same reason.
if [ "$SHOW_VALIDATE" = 1 ]; then
cat <<EOF

Validate it the same way the k3s path is validated -- both gates take NS/API:
  API_TOKEN=$ADMIN_TOKEN NS=$NS API=http://localhost:9099 ./sanity.sh
  API_TOKEN=$ADMIN_TOKEN NS=$NS API=http://localhost:9099 ./fork-latency.sh
EOF
fi
