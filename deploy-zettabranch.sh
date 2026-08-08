#!/bin/bash
# Copyright (c) 2026 ZettaLane Systems, LLC.
# All Rights Reserved.
#
# deploy-zettabranch.sh -- one command to stand up Zettabranch (branchable Postgres
# on MayaScale) in YOUR cloud account, from public ghcr images.
#
# THIN WRAPPER, no duplicated terraform: it passes every argument straight through to
# terraform/validate-mayascale.sh (the proven storage-deploy spine), auto-adding
# --fsx zfs-single --csi for the single-node trial, then installs the branching
# platform on the client that validate created. No benchmarks -- that's what
# validate-mayascale.sh itself is for.
#
# Editions: --community (DEFAULT) = free, single node, hot NVMe, nothing metered.
#           --marketplace          = paid listing; adds HA (2-node active-active).
#
# Usage: the SAME flags as validate-mayascale.sh, e.g.
#   ./deploy-zettabranch.sh --cloud azure -g <rg> -l <loc> -p <sub> -k <key> -n <name>
#   ./deploy-zettabranch.sh --cloud gcp   -p <project> -z <zone>    -k <key> -n <name>
#   ./deploy-zettabranch.sh --cloud azure ... --marketplace -b 2
# (--fsx zfs-single + --csi are added for you; -b <n> > 0 turns on the object cold
#  tier, available in BOTH editions -- beta on community. HA is the paid line.)
#
# Where Postgres runs -- the "client" is that compute, and it is one of two things: a VM
# running k3s, or a managed Kubernetes cluster. The client flags mean the same in both:
#   --client-machine-type   sizes it (the VM, or the AKS node pool)
#   --skip-client           do not build one / do not destroy one. On --destroy with a
#                           cluster WE created, this is what keeps it alive.
#
#   default              a client VM is created and the platform installed on its k3s --
#                        nothing for you to prepare, nothing to bring.
#   --aks <name>         YOUR cluster. The storage is deployed INTO ITS VNet, so there is
#                        no peering and no cross-VNet routing to arrange. Everything is
#                        derived from the one name via `az aks show`: the VNet and subnet
#                        to join, the node CIDR to authorise for nvme-of, and the
#                        kubeconfig context to install onto. Implies --skip-client.
#   --aks                no name = WE create <deployment>-aks and <deployment>-vnet, and
#                        own them: --destroy deletes them again. Ownership is a tag on the
#                        cluster, so a cluster you brought is never mistaken for ours.
#                        Node size comes from --client-machine-type (no client VM is built
#                        on this path, so the flag is free to mean the AKS nodes).
#   --eks <name>         as --aks: the VPC and node CIDRs come from `aws eks
#                        describe-cluster`, storage joins that VPC, and the kube context
#                        comes from `aws eks update-kubeconfig`.
#   --gke <name>         DEFAULT VPC ONLY. The gcp storage module attaches its nodes to
#                        network "default" and cannot yet be pointed elsewhere, so a
#                        cluster on a custom VPC is refused with a clear message rather
#                        than deployed somewhere its pods cannot reach.
#   --gke                without a name: we create one on the DEFAULT VPC, where the
#                        storage lands anyway -- so it is co-located by construction.
#                        Needs -p <project> and -z <zone>.
#   --eks                without a name: we create one in the account's DEFAULT VPC,
#                        where the storage joins it. Needs a region (-l or AWS_REGION).
#                        Slowest of the three: a control plane plus nodegroup, 15-20 min.
#
#   ./deploy-zettabranch.sh --cloud azure --aks my-cluster -g <rg> -l <loc> -p <sub> -n zbtest
#
# Whichever cluster is used, it must be able to reach the storage: pods need a routable
# path to the data VIPs (Azure CNI, and the storage route table associated with the node
# subnet), and nvme-tcp on the nodes. Deploying storage into the cluster's own VNet is
# what removes the hard part of that.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF="$SCRIPT_DIR/terraform"                 # clone of zettalane-systems/zettalane-terraform
VALIDATE="$TF/validate-mayascale.sh"
INSTALLER="$SCRIPT_DIR/install-zettabranch.sh"

G=$'\e[32m'; R=$'\e[31m'; Z=$'\e[0m'
log(){ echo "${G}[deploy-zettabranch]${Z} $*"; }
die(){ echo "${R}[deploy-zettabranch] ERROR:${Z} $*" >&2; exit 1; }

# ---- transcript ----------------------------------------------------------------------
# ONE redirect rather than tee-ing inside log()/die(): this way the file also captures
# terraform, az, helm, kubectl and the phase-2 installer -- which is where failures
# actually surface. It survives the `exec` handoff at the end of phase 2 too, because the
# redirection is inherited. Without this a failed run leaves nothing but scrollback.
LOGDIR="$SCRIPT_DIR/deploy-results"; mkdir -p "$LOGDIR"
LOGFILE="$LOGDIR/deploy-$(date +%Y%m%d_%H%M%S).log"
exec > >(tee -a "$LOGFILE") 2>&1
export ZB_TRANSCRIPT="$LOGFILE"   # children inherit this stream; no second file
log "transcript: $LOGFILE"
# Name the run once it is known -- the terraform per-phase logs live there, one hop away.
trap 'st=$?; [ -n "${RESULTS_HINT:-}" ] && log "terraform logs: $RESULTS_HINT"; \
      log "transcript: $LOGFILE (exit $st)"' EXIT

# ---- ensure the zettalane-terraform clone in ./terraform (skip if already present) ----
# The machinery (cloud modules + the validate spine) is a DEPENDENCY, fetched here
# rather than vendored, so this repo stays what a customer sees: one README, one
# deploy script. ZB_TF_REF pins it to a tag/branch -- pin it for a release, leave it
# unset to track the tip during development.
TF_REPO="${ZB_TF_REPO:-https://github.com/zettalane-systems/zettalane-terraform.git}"
TF_REF="${ZB_TF_REF:-}"
if [ -x "$VALIDATE" ]; then
    log "using existing terraform clone at $TF"
else
    command -v git >/dev/null || die "git needed to clone $TF (or clone $TF_REPO there yourself)"
    log "cloning $TF_REPO${TF_REF:+ @$TF_REF} -> ./terraform"
    git clone --depth 1 ${TF_REF:+--branch "$TF_REF"} "$TF_REPO" "$TF" \
        || die "git clone failed -- clone $TF_REPO into ./terraform manually"
    [ -x "$VALIDATE" ] || die "cloned, but $VALIDATE still missing -- wrong repo?"
fi
[ -f "$INSTALLER" ] || die "install-zettabranch.sh not found next to this script"

# ---- images per edition --------------------------------------------------------------
# --marketplace : pass NOTHING. The terraform module already defaults to the paid public
#                 image (gcp: zettalane-public/mayascale-enterprise), which carries the
#                 metering; azure resolves the plan-bound Marketplace listing.
# --community   : free, single node, no metering -- a public image with no licence code
#                 (gcp) / no publisher plan (azure).
# Any other image (internal builds): pass --image-project/--image-family (gcp) or
# --image-id (azure/aws) straight through; they reach validate-mayascale.sh untouched.
CE_GCP_FAMILY="zettabranch-images"          # project = module default (zettalane-public)
# Azure community gallery (created by terraform/azure/create-community-gallery.sh; the
# public name is permanent). Any tenant can deploy this -- no RBAC, no plan terms.
CE_AZURE_GALLERY="${ZB_CE_AZURE_GALLERY:-zettalane-81d42575-10ae-47f7-9859-d497d576683e}"
# No /versions/... segment: azurerm resolves a version-less community gallery image id to
# the NEWEST version, so publishing a new CE image reaches users without re-releasing this
# script. Pin one during an incident with ZB_CE_AZURE_IMAGE_ID=.../versions/<v>.
CE_AZURE_IMAGE_ID="${ZB_CE_AZURE_IMAGE_ID:-/communityGalleries/${CE_AZURE_GALLERY}/images/zettabranch-mayascale}"
# AWS has no image-family / "latest" primitive (gcp resolves a family, azure resolves a
# version-less community id). So we emulate it: newest AVAILABLE AMI owned by us whose
# name matches the publish prefix. AMIs are also REGIONAL -- the lookup runs in the
# deploy region, and CE is only published where we have copied it.
# The PUBLISHING account (crossmeta), not the build account: the public CE AMI is a
# cross-account copy owned there, so that is the owner customers filter on.
CE_AWS_OWNER="${ZB_CE_AWS_OWNER:-761780141985}"
CE_AWS_NAME="${ZB_CE_AWS_NAME:-zettabranch-mayascale-*}"

# ---- peek the args phase 2 needs; CONSUME only the edition flags -------------------
CLOUD="" CLUSTER="" KEY="" BUCKET_COUNT="" HAS_B="" HAS_FSX="" FSX_VAL="" DESTROY="" SKIP_CLIENT=""
EDITION="" ASSUME_YES="" MANAGED="" KUBE_CONTEXT="" MANAGED_CLUSTER=""
MANAGED_RG="" MANAGED_VNET="" MANAGED_SUBNET="" USER_SKIP_CLIENT="" EKS_REGION=""
SHOW_VALIDATE=0        # --validate; NOT $VALIDATE, which is the validate-mayascale.sh path
PASS=()                                     # everything except the edition flags
argv=("$@")
for ((i = 0; i < ${#argv[@]}; i++)); do case "${argv[i]}" in
  --community)   EDITION="community"; continue ;;   # consumed: validate doesn't know it
  --marketplace) EDITION="marketplace"; continue ;;
  --yes|-y)      ASSUME_YES=1; continue ;;
  --cloud|-c)   CLOUD="${argv[i + 1]:-}" ;;
  -n)           CLUSTER="${argv[i + 1]:-}" ;;
  -k)           KEY="${argv[i + 1]:-}" ;;
  -b)           BUCKET_COUNT="${argv[i + 1]:-0}"; HAS_B=1 ;;
  --fsx)        HAS_FSX=1; FSX_VAL="${argv[i + 1]:-}" ;;
  -d|--destroy) DESTROY=1 ;;
  # Typed by YOU it is an instruction: keep the client -- whether that client is the k3s
  # VM or a managed cluster. Added by --aks below it is only plumbing (tell validate not
  # to build a VM), and must NOT protect a cluster we created and own.
  --skip-client) SKIP_CLIENT=1; USER_SKIP_CLIENT=1 ;;
  # Managed Kubernetes: deploy storage only, then install the platform onto YOUR cluster.
  # Consumed here -- validate does not know them; they imply --skip-client.
  # i=$((i+1)) not ((i++)): the latter returns the OLD value, so at i=0 it exits 1 and
  # `set -e` kills the script on the first argument.
  --kube-context) KUBE_CONTEXT="${argv[i + 1]:-}"; i=$((i + 1)); continue ;;
  # Optional argument: `--aks` alone stands a cluster up; `--aks <name>` uses yours and
  # derives everything else from it. A following word that starts with "-" is the next
  # flag, not a cluster name.
  --validate) SHOW_VALIDATE=1; continue ;;   # undocumented: internal regression gates
  --aks|--gke|--eks)
      MANAGED="${argv[i]#--}"; SKIP_CLIENT=1
      case "${argv[i + 1]:-}" in
          ""|-*) ;;
          *) MANAGED_CLUSTER="${argv[i + 1]}"; i=$((i + 1)) ;;
      esac
      continue ;;
esac; PASS+=("${argv[i]}"); done
# --aks/--gke/--eks were consumed above, but validate still has to know not to build a
# client. Add it once, unless the caller already passed it.
if [ -n "$MANAGED" ]; then
    case " ${PASS[*]} " in *" --skip-client "*) ;; *) PASS+=(--skip-client) ;; esac
fi
# -g / -l are needed by the managed paths (create, derive, destroy), so resolve them once
# rather than re-scanning argv in three places.
# `return 0` at the end matters: without it a not-found flag leaves the last `&&` test as
# the function's status, and `set -e` kills the script on the assignment with no message.
scan_arg(){ for ((j = 0; j < ${#argv[@]}; j++)); do
              [ "${argv[j]}" = "$1" ] && { echo "${argv[j + 1]:-}"; return 0; }
            done; return 0; }
RESOURCE_GROUP="$(scan_arg -g)"
LOCATION_ARG="$(scan_arg -l)"
ZONE_ARG="$(scan_arg -z)"        # gcp: cluster zone, needed to describe a GKE cluster
PROJECT_ARG="$(scan_arg -p)"     # gcp: project id (azure reuses -p for subscription)

# Check the arguments BEFORE creating a cluster of our own. validate-mayascale.sh does
# its own checking and stops at --check-args without deploying anything, so this catches
# every flag it knows about -- not just the ones we thought to re-check here. A typo'd
# -o used to cost a GKE cluster, because it was only caught in phase 1.
if [ -x "$VALIDATE" ]; then
    "$VALIDATE" --check-args "${PASS[@]}" >/dev/null 2>&1 || {
        # `|| true`: with pipefail the failing validator sets the pipeline status, and
        # set -e would kill us here -- before the message that explains why.
        "$VALIDATE" --check-args "${PASS[@]}" 2>&1 | tail -5 || true
        die "argument check failed -- nothing has been deployed"
    }
fi

# On the managed path no client VM is built, so --client-machine-type is free to say what
# size the AKS NODES should be. Reusing it beats inventing a flag that means the same thing.
CLIENT_MT="$(scan_arg --client-machine-type)"
RG_HINT="${RESOURCE_GROUP:-<resource-group>}"

set -- "${PASS[@]}"                         # pass through everything we did not consume
EDITION="${EDITION:-community}"             # unspecified = free CE; paid is opt-in only
[ -n "$CLOUD" ]   || die "--cloud <aws|gcp|azure> required (passed through to validate)"
[ -n "$CLUSTER" ] || die "-n <cluster-name> required (passed through to validate)"
[ -n "$DESTROY" ] || [ -n "$KEY" ] || log "WARN: no -k <ssh-key> -- phase 2 scp/ssh relies on your default ssh key"

# Auto-added flags: --csi always; the single-node trial (--fsx zfs-single) ONLY if the
# caller didn't pass their own --fsx. -b is never auto-added for community (cold stays
# opt-in there); --marketplace defaults it on.
EXTRA=(--csi)
[ -n "$HAS_FSX" ] || EXTRA+=(--fsx zfs-single)

# Destroy is just `terraform destroy` against existing state -- it needs no edition, no
# image and no -b. Skip all of it, so tearing down never depends on which edition is
# published for that cloud (otherwise e.g. --cloud aws --destroy would be refused).
if [ -n "$DESTROY" ]; then
    :
elif [ "$EDITION" = "community" ]; then
    # HA is the paid line: the CE licence has z/s/p but not f (failover), so the cold
    # tier works here and 2-node active-active does not.
    case "$FSX_VAL" in
        *active-active) die "--community is single node; high availability (--fsx $FSX_VAL) needs --marketplace." ;;
    esac

    case "$CLOUD" in
      gcp)   EXTRA+=(--image-family "$CE_GCP_FAMILY") ;;   # project = module default
      azure) EXTRA+=(--image-id "$CE_AZURE_IMAGE_ID") ;;
      aws)
        # Pin with ZB_CE_AWS_AMI=ami-xxxx (an incident, or a region we have not indexed).
        if [ -n "${ZB_CE_AWS_AMI:-}" ]; then
            CE_AMI="$ZB_CE_AWS_AMI"
        else
            # Same region convention validate-mayascale.sh uses for its AWS checks.
            CE_AWS_REGION=$(aws configure get region 2>/dev/null || echo "us-east-1")
            CE_AMI=$(aws ec2 describe-images --region "$CE_AWS_REGION" \
                       --owners "$CE_AWS_OWNER" \
                       --filters "Name=name,Values=$CE_AWS_NAME" "Name=state,Values=available" \
                       --query 'sort_by(Images,&CreationDate)[-1].ImageId' \
                       --output text 2>/dev/null || echo "")
            [ -n "$CE_AMI" ] && [ "$CE_AMI" != "None" ] || die \
"no community AMI ($CE_AWS_NAME, owner $CE_AWS_OWNER) in region $CE_AWS_REGION.
  AMIs are regional -- copy one in, then re-run:
    aws ec2 copy-image --source-region us-east-1 --source-image-id <ami> \\
        --region $CE_AWS_REGION --name zettabranch-mayascale-<date>
  Or pin one directly:  ZB_CE_AWS_AMI=ami-xxxx $0 ..."
            log "community AMI in $CE_AWS_REGION: $CE_AMI"
        fi
        EXTRA+=(--image-id "$CE_AMI")
        ;;
    esac
    cat <<'BANNER'

  Deploying the FREE Community Edition -- no software licence fee.
  But you are responsible for the cloud provider infrastructure costs.

  Use of this software is subject to the EULA: https://zettabranch.ai/eula

  Run with --marketplace for high availability -- two-node active-active
  with automatic failover. Visit https://zettabranch.ai for more information.

BANNER
    # The cold tier is a LICENSED option: without the replication key `create
    # replication` returns EOPNOTSUPP. Provisioning buckets first and failing there is a
    # long walk to a confusing error, so refuse it here and say what to ask for.
    if [ -n "$HAS_B" ] && [ "${BUCKET_COUNT:-0}" -gt 0 ] 2>/dev/null; then
        die "the object cold tier (-b $BUCKET_COUNT) is not enabled by the Community licence.

       Community covers branching, versions, revert, and sleep/wake on a single node.
       The cold tier needs a licence that carries it -- email hello@zettabranch.ai for an
       evaluation licence, or run with --marketplace.

       To deploy Community without the cold tier, drop -b (or pass -b 0)."
    fi
else
    # Paid: the Marketplace listing meters per instance-hour. The binding consent is the
    # cloud's own plan-terms / subscription step (validate checks Azure's); this banner
    # just makes the charge visible before anything is created.
    if [ -z "$HAS_B" ]; then
        EXTRA+=(-b 2); BUCKET_COUNT=2
        log "no -b given -> defaulting the cold tier on (-b 2); pass -b 0 for hot-only"
    fi
    cat <<BANNER

  PAID EDITION -- $CLOUD Marketplace software charges apply
    metered per instance-hour, per node, by the cloud Marketplace
    cloud infrastructure (VMs, NVMe, buckets, egress) is billed separately
    accepting the listing's terms in your account is what authorises billing

BANNER
    if [ -z "$ASSUME_YES" ] && [ -t 0 ]; then
        read -r -p "  Continue with the paid edition? [y/N] " a
        case "$a" in y|Y|yes|YES) ;; *) die "aborted -- run without --marketplace for the free community edition" ;; esac
    fi
fi

# ---- preflight: managed Kubernetes ----------------------------------------------------
# `--aks <name>` = YOUR cluster. Everything else is derived from it rather than asked for:
# one input cannot disagree with itself the way four hand-typed ones can.
#
#   az aks show -> agentPoolProfiles[0].vnetSubnetId
#     = /subscriptions/<s>/resourceGroups/<rg>/providers/Microsoft.Network/
#       virtualNetworks/<vnet>/subnets/<subnet>
#
# From that one string comes: the VNet the STORAGE should join (so no peering and no
# cross-VNet route table -- the storage NICs land in the customer's own address space),
# and the node subnet CIDR that must be authorised for nvme-of, or the PVC provisions and
# the attach hangs silently.
#
# `--aks` with no name = stand a cluster up (aks-csi.sh does that correctly, inside the
# storage VNet). That is our test path and a greenfield customer; it is never implied.
if [ -n "$MANAGED" ] && [ -z "$DESTROY" ]; then
    command -v kubectl >/dev/null || die "--$MANAGED needs kubectl on PATH"

    # Bare `--$MANAGED` names no cluster, and we will not pick one for you: falling back
    # to the current kube context would install onto an unrelated cluster, and creating
    # one silently would spend your money on infrastructure you did not ask for. Stop
    # here, before anything is deployed, and say exactly what is needed.
    # Bare `--$MANAGED` = WE create the cluster and its network, and own them: --destroy
    # deletes them again. A cluster you name is yours and is never touched. Ownership is
    # recorded as a tag on the cluster, not inferred from the name, so a later run cannot
    # mistake your cluster for ours.
    if [ -z "$MANAGED_CLUSTER" ]; then
        if [ "$MANAGED" = eks ]; then
            # Same reasoning as gke: eks-csi.sh puts a cluster it creates in the account's
            # DEFAULT VPC, and the storage then joins that VPC -- co-located, no peering.
            command -v eksctl >/dev/null || die "--eks needs eksctl to create a cluster"
            EKS_REGION="${LOCATION_ARG:-${AWS_REGION:-$(aws configure get region 2>/dev/null || echo "")}}"
            [ -n "$EKS_REGION" ] || die "--eks needs a region: pass -l <region>, or set AWS_REGION"
            MANAGED_CLUSTER="${CLUSTER}-eks"
            CREATE_SH="$TF/eks-csi.sh"
            [ -x "$CREATE_SH" ] || die "eks-csi.sh not found in $TF"
            if aws eks describe-cluster --name "$MANAGED_CLUSTER" --region "$EKS_REGION" \
                 >/dev/null 2>&1; then
                log "reusing cluster $MANAGED_CLUSTER (already exists)"
            else
                cat <<BANNER

  CREATING AN EKS CLUSTER -- this is ours, and --destroy will delete it.
  This is the slowest step by far: a control plane plus nodegroup, 15-20 minutes.

    cluster   $MANAGED_CLUSTER
    network   the account default VPC  (the storage joins it, so there is no peering)
    nodes     ${CLIENT_MT:-eks-csi.sh default}${CLIENT_MT:+   (from --client-machine-type)}
    region    $EKS_REGION

  A cluster you pass by name (--eks <name>) is never created or deleted by us.

BANNER
                "$CREATE_SH" --create-only --cluster "$MANAGED_CLUSTER" \
                    --region "$EKS_REGION" --owner "$CLUSTER" \
                    ${CLIENT_MT:+--node-type "$CLIENT_MT"} \
                    || die "cluster creation failed -- nothing else has been deployed"
                log "cluster $MANAGED_CLUSTER created"
            fi
        elif [ "$MANAGED" = gke ]; then
            # The gcp storage module always attaches to network "default", so a cluster
            # WE create goes there too and the two are co-located by construction. This
            # is why bare --gke works while an existing cluster on a custom VPC does not.
            command -v gcloud >/dev/null || die "--gke needs the gcloud CLI to create a cluster"
            MANAGED_CLUSTER="${CLUSTER}-gke"
            CREATE_SH="$TF/gke-csi.sh"
            [ -x "$CREATE_SH" ] || die "gke-csi.sh not found in $TF"
            GKE_ZONE="${ZONE_ARG:-${ZONE:-}}"
            [ -n "$GKE_ZONE" ] || die "--gke needs -z <zone> (e.g. -z us-central1-a)"
            GKE_PROJECT="${PROJECT_ARG:-${PROJECT:-}}"
            [ -n "$GKE_PROJECT" ] || die "--gke needs -p <project-id>"
            # gcloud reports both a bad project and a misspelt zone as "403 Permission
            # denied on locations/<zone>", which sends you hunting for a credentials
            # problem. Check the project first so each says which one is wrong.
            gcloud projects describe "$GKE_PROJECT" >/dev/null 2>&1 \
                || die "cannot access project $GKE_PROJECT (check -p, and that you are logged in)"
            gcloud compute zones describe "$GKE_ZONE" --project "$GKE_PROJECT" \
                >/dev/null 2>&1 || die "no such zone: $GKE_ZONE (check the spelling)"
            if gcloud container clusters describe "$MANAGED_CLUSTER" --zone "$GKE_ZONE" \
                 --project "$GKE_PROJECT" >/dev/null 2>&1; then
                log "reusing cluster $MANAGED_CLUSTER (already exists)"
            else
                cat <<BANNER

  CREATING A GKE CLUSTER -- this is ours, and --destroy will delete it.

    cluster   $MANAGED_CLUSTER
    network   default  (the storage lands there too, so there is no peering)
    nodes     ${CLIENT_MT:-gke-csi.sh default}${CLIENT_MT:+   (from --client-machine-type)}
    zone      $GKE_ZONE

  A cluster you pass by name (--gke <name>) is never created or deleted by us.

BANNER
                "$CREATE_SH" --create-only --cluster "$MANAGED_CLUSTER" \
                    --owner "$CLUSTER" \
                    --zone "$GKE_ZONE" --project "$GKE_PROJECT" \
                    ${CLIENT_MT:+--machine-type "$CLIENT_MT"} \
                    || die "cluster creation failed -- nothing else has been deployed"
                log "cluster $MANAGED_CLUSTER created"
            fi
        else
        command -v az >/dev/null || die "--aks needs the az CLI to create a cluster"
        [ -n "$RESOURCE_GROUP" ] || die "--$MANAGED needs -g <resource-group>"
        MANAGED_CLUSTER="${CLUSTER}-aks"
        CREATE_SH="$TF/aks-csi.sh"
        [ -x "$CREATE_SH" ] || die "aks-csi.sh not found in $TF"
        if az aks show -g "$RESOURCE_GROUP" -n "$MANAGED_CLUSTER" >/dev/null 2>&1; then
            log "reusing cluster $MANAGED_CLUSTER (already exists)"
        else
            cat <<BANNER

  CREATING AN AKS CLUSTER -- this is ours, and --destroy will delete it.

    cluster   $MANAGED_CLUSTER
    network   ${CLUSTER}-vnet  (the storage joins it, so there is no peering)
    nodes     ${CLIENT_MT:-aks-csi.sh default}${CLIENT_MT:+   (from --client-machine-type)}
    region    ${LOCATION_ARG:-<from resource group>}

  A cluster you pass by name (--aks <name>) is never created or deleted by us.

BANNER
            RG="$RESOURCE_GROUP" LOCATION="${LOCATION_ARG:-}" VNET="${CLUSTER}-vnet" \
                "$CREATE_SH" --create-only --cluster "$MANAGED_CLUSTER" \
                --owner "$CLUSTER" \
                ${CLIENT_MT:+--node-type "$CLIENT_MT"} \
                || die "cluster creation failed -- nothing else has been deployed"
            log "cluster $MANAGED_CLUSTER created"
        fi
        fi
    fi

    if [ -n "$MANAGED_CLUSTER" ]; then
      case "$MANAGED" in
      aks)
          [ "$MANAGED" = aks ] || die "--$MANAGED <name> derivation is implemented for aks only
         so far; for $MANAGED, pass --kube-context and place the storage yourself"
          command -v az >/dev/null || die "--aks <name> needs the az CLI"
          [ -n "$RESOURCE_GROUP" ] || die "--aks <name> needs -g <resource-group>"

          log "resolving AKS cluster $MANAGED_CLUSTER in $RESOURCE_GROUP"
          SUBNET_ID=$(az aks show -g "$RESOURCE_GROUP" -n "$MANAGED_CLUSTER" \
              --query 'agentPoolProfiles[0].vnetSubnetId' -o tsv 2>/dev/null || true)
          case "$SUBNET_ID" in
              "" | None)
                  die "cluster $MANAGED_CLUSTER has no vnetSubnetId -- it is on an AKS-managed
         VNet (kubenet). Pods there cannot route to the storage VIPs; the cluster needs
         Azure CNI on a subnet you own. Nothing has been deployed." ;;
          esac
          AKS_VNET=$(echo "$SUBNET_ID" | sed -n 's#.*/virtualNetworks/\([^/]*\)/subnets/.*#\1#p')
          AKS_SUBNET=$(echo "$SUBNET_ID" | sed -n 's#.*/subnets/\([^/]*\).*#\1#p')
          AKS_VNET_RG=$(echo "$SUBNET_ID" | sed -n 's#.*/resourceGroups/\([^/]*\)/.*#\1#p')
          [ -n "$AKS_VNET" ] && [ -n "$AKS_SUBNET" ] || die "could not parse vnetSubnetId: $SUBNET_ID"
          NODE_CIDR=$(az network vnet subnet show --ids "$SUBNET_ID" \
              --query 'addressPrefix' -o tsv 2>/dev/null || true)

          log "  vnet=$AKS_VNET (rg $AKS_VNET_RG)  node subnet=$AKS_SUBNET${NODE_CIDR:+ $NODE_CIDR}"
          # Storage joins THEIR network. The module has always supported this
          # (vnet_name/subnet_name, "leave empty to create new"); validate now exposes it.
          EXTRA+=(--vnet "$AKS_VNET")
          [ -n "$NODE_CIDR" ] && EXTRA+=(--nvmeof-cidrs "$NODE_CIDR") \
              || log "  WARN: could not read the node subnet CIDR -- set allowed_nvmeof_cidrs
         yourself, or the attach will hang with nothing in the logs"

          az aks get-credentials -g "$RESOURCE_GROUP" -n "$MANAGED_CLUSTER" --overwrite-existing >/dev/null 2>&1 \
              || die "az aks get-credentials failed for $MANAGED_CLUSTER"
        KUBE_CONTEXT="$MANAGED_CLUSTER"
        # Carried to phase 2: the CSI installer must associate the storage route table
        # with THIS node subnet and open the storage NSG to it.
        MANAGED_RG="$RESOURCE_GROUP"; MANAGED_VNET="$AKS_VNET"; MANAGED_SUBNET="$AKS_SUBNET"
        ;;

      eks)
        # Same idea as AKS: one name in, everything else derived. The storage joins the
        # cluster's VPC, so pods reach it over ordinary VPC routing with no peering.
        command -v aws >/dev/null || die "--eks <name> needs the aws CLI"
        # Resolve the region ONCE and pass it explicitly from here on. Left implicit, the
        # CSI step falls back to its own default and builds a duplicate cluster there.
        EKS_REGION="${LOCATION_ARG:-${AWS_REGION:-$(aws configure get region 2>/dev/null || echo "")}}"
        [ -n "$EKS_REGION" ] || die "--eks needs a region: pass -l <region>, or set AWS_REGION"
        log "resolving EKS cluster $MANAGED_CLUSTER (region $EKS_REGION)"
        EKS_JSON=$(aws eks describe-cluster --name "$MANAGED_CLUSTER" --region "$EKS_REGION" \
                     --query 'cluster.resourcesVpcConfig' --output json 2>/dev/null || true)
        [ -n "$EKS_JSON" ] || die "cannot describe EKS cluster $MANAGED_CLUSTER -- check
       the name and that AWS_REGION/--region matches. Nothing has been deployed."
        EKS_VPC=$(echo "$EKS_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("vpcId",""))')
        EKS_SUBNETS=$(echo "$EKS_JSON" | python3 -c 'import json,sys;print(" ".join(json.load(sys.stdin).get("subnetIds",[])))')
        [ -n "$EKS_VPC" ] || die "EKS cluster $MANAGED_CLUSTER reports no VPC"
        # Node CIDRs, so the storage security group admits them. AWS calls this
        # client_access_control; azure calls it allowed_nvmeof_cidrs. Same intent.
        NODE_CIDR=""
        for sn in $EKS_SUBNETS; do
            c=$(aws ec2 describe-subnets --subnet-ids "$sn" \
                  --query 'Subnets[0].CidrBlock' --output text 2>/dev/null || true)
            [ -n "$c" ] && [ "$c" != None ] && NODE_CIDR="${NODE_CIDR:+$NODE_CIDR,}$c"
        done
        log "  vpc=$EKS_VPC  node CIDRs=${NODE_CIDR:-<none found>}"
        EXTRA+=(--vpc-id "$EKS_VPC")
        [ -n "$NODE_CIDR" ] && EXTRA+=(--nvmeof-cidrs "$NODE_CIDR") \
            || log "  WARN: no subnet CIDRs read -- set client_access_control yourself or
       the attach will hang with nothing in the logs"
        # A cluster still building answers describe-cluster (so the VPC derivation above
        # succeeds) but not update-kubeconfig -- which then fails as if the name or your
        # credentials were wrong. Say what is actually happening.
        EKS_STATUS=$(aws eks describe-cluster --name "$MANAGED_CLUSTER" --region "$EKS_REGION" \
                       --query 'cluster.status' --output text 2>/dev/null || echo UNKNOWN)
        [ "$EKS_STATUS" = ACTIVE ] || die "EKS cluster $MANAGED_CLUSTER is $EKS_STATUS, not ACTIVE.

       A cluster still creating cannot be used yet -- wait for it and re-run:
         aws eks wait cluster-active --name $MANAGED_CLUSTER --region $EKS_REGION

       Nothing has been deployed."
        aws eks update-kubeconfig --name "$MANAGED_CLUSTER" --region "$EKS_REGION" >/dev/null 2>&1 \
            || die "aws eks update-kubeconfig failed for $MANAGED_CLUSTER (region $EKS_REGION)"
        # update-kubeconfig names the context after the cluster ARN, not the name.
        KUBE_CONTEXT=$(kubectl config current-context 2>/dev/null)
        MANAGED_RG=""; MANAGED_VNET="$EKS_VPC"; MANAGED_SUBNET=""
        ;;

      gke)
        # DEFAULT NETWORK ONLY. The gcp storage module hardcodes `network = "default"`
        # for the storage NICs -- there is no variable to point it elsewhere -- so a
        # cluster on a custom VPC would deploy storage somewhere its pods cannot reach.
        # Rather than let that fail at attach time, stop here and say so.
        command -v gcloud >/dev/null || die "--gke <name> needs the gcloud CLI"
        log "resolving GKE cluster $MANAGED_CLUSTER"
        GKE_LOC_FLAG=""
        [ -n "${ZONE_ARG:-}" ] && GKE_LOC_FLAG="--zone $ZONE_ARG"
        # Without --project this reads gcloud's default, which is how a cluster we had
        # just created came back "cannot describe".
        [ -n "${PROJECT_ARG:-}" ] && GKE_LOC_FLAG="$GKE_LOC_FLAG --project $PROJECT_ARG"
        GKE_NET=$(gcloud container clusters describe "$MANAGED_CLUSTER" $GKE_LOC_FLAG \
                    --format='value(network)' 2>/dev/null || true)
        [ -n "$GKE_NET" ] || die "cannot describe GKE cluster $MANAGED_CLUSTER -- check the
       name and pass -z <zone>. Nothing has been deployed."
        if [ "$GKE_NET" != default ]; then
            die "cluster $MANAGED_CLUSTER is on VPC '$GKE_NET'.

       Zettabranch on GKE currently supports the DEFAULT VPC only: the storage module
       attaches its nodes to 'default' and cannot yet be pointed at another network, so
       storage would land somewhere your pods cannot reach.

       For an existing cluster on a custom VPC, contact hello@zettabranch.ai -- it is a
       storage-module change, not a limitation of the platform. Nothing has been deployed."
        fi
        log "  network=default (supported)"
        gcloud container clusters get-credentials "$MANAGED_CLUSTER" $GKE_LOC_FLAG >/dev/null 2>&1 \
            || die "gcloud get-credentials failed for $MANAGED_CLUSTER"
        KUBE_CONTEXT=$(kubectl config current-context 2>/dev/null)
        MANAGED_RG=""; MANAGED_VNET="default"; MANAGED_SUBNET=""
        ;;
      esac
    fi

    {
    KCTX_ARG=(); [ -n "$KUBE_CONTEXT" ] && KCTX_ARG=(--context "$KUBE_CONTEXT")
    if ! kubectl "${KCTX_ARG[@]}" version >/dev/null 2>&1; then
        echo >&2
        echo "  Contexts in your kubeconfig:" >&2
        kubectl config get-contexts -o name 2>/dev/null | sed 's/^/    /' >&2 || echo "    (none)" >&2
        echo >&2
        die "--$MANAGED: cannot reach the cluster${KUBE_CONTEXT:+ (context $KUBE_CONTEXT)}.
       Pass --$MANAGED <cluster-name> to have it resolved for you, or --kube-context.
       A kubeconfig entry left over from a DELETED cluster looks fine until it is called:
       a DNS failure on an *.azmk8s.io / *.gke / *.eks host means that cluster is gone.
       Nothing has been deployed."
    fi
    log "preflight: $MANAGED cluster reachable ($(kubectl "${KCTX_ARG[@]}" config current-context 2>/dev/null))"
    }
fi

# ---- managed teardown, BEFORE storage ------------------------------------------------
# Order matters and it is easy to get backwards: validate (below) is what destroys the
# storage, so removing the platform afterwards would ask the CSI driver to detach volumes
# from VMs that no longer exist. It also deletes a cluster we created -- see the tag check
# in install-zettabranch-k8s.sh; a cluster you brought is left running.
if [ -n "$DESTROY" ] && [ -n "$MANAGED" ] && [ -x "$SCRIPT_DIR/install-zettabranch-k8s.sh" ]; then
    # A cluster we created carries our own name; only that default is ours to guess.
    [ -n "$MANAGED_CLUSTER" ] || MANAGED_CLUSTER="${CLUSTER}-${MANAGED}"
    # Derivation is skipped on --destroy, so EKS_REGION is unset here. Without it the
    # teardown's `[ -n "$EKS_REGION" ]` guard fails and the cluster is silently LEFT
    # RUNNING. gke does not hit this: its zone comes from -z, not from derivation.
    if [ "$MANAGED" = eks ] && [ -z "$EKS_REGION" ]; then
        EKS_REGION="${LOCATION_ARG:-${AWS_REGION:-$(aws configure get region 2>/dev/null || echo "")}}"
        [ -n "$EKS_REGION" ] || log "WARN: no region for --eks teardown; cluster will be left running"
    fi
    log "removing Zettabranch from your $MANAGED cluster (before the storage goes)"
    "$SCRIPT_DIR/install-zettabranch-k8s.sh" --platform "$MANAGED" --uninstall \
        --namespace "cnpg-$CLUSTER" \
        ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} \
        ${MANAGED_CLUSTER:+--cluster "$MANAGED_CLUSTER"} \
        ${RESOURCE_GROUP:+--resource-group "$RESOURCE_GROUP"} \
        ${USER_SKIP_CLIENT:+--keep-cluster} \
        --owner "$CLUSTER" \
        ${ZONE_ARG:+--zone "$ZONE_ARG"} \
        ${PROJECT_ARG:+--project "$PROJECT_ARG"} \
        ${EKS_REGION:+--region "$EKS_REGION"} \
        --vnet "${CLUSTER}-vnet" || \
        log "WARN: uninstall reported a problem -- continuing with storage teardown"
fi

# ---- phase 1: STORAGE + client + CSI staging -- validate does it all -----------------
RUN_T0=$(date +%s)                          # anything older than this belongs to a past run
log "phase 1: $VALIDATE $* ${EXTRA[*]}"
"$VALIDATE" "$@" "${EXTRA[@]}"

# --destroy tears down state -- there is no client left to install onto. Stop here.
if [ -n "$DESTROY" ]; then
    log "--destroy: teardown complete, skipping phase 2 (platform install)"
    exit 0
fi

# ---- phase 2 on MANAGED Kubernetes ---------------------------------------------------
# No client was built, so the platform goes onto the cluster you already run. validate
# still wrote csi_backend.json locally (it builds it before staging), which is the one
# input the managed installer needs.
if [ -n "$SKIP_CLIENT" ]; then
    COLD_ARG=""
    [ "${BUCKET_COUNT:-0}" -gt 0 ] 2>/dev/null && COLD_ARG="--cold-pool ${CLUSTER}-cold-node1"
    # Only THIS run's file. Picking the newest by mtime would happily hand back a backend
    # from an earlier, since-destroyed cluster -- the driver would then be pointed at VIPs
    # that no longer exist, and nothing would say so.
    RESULTS_HINT=$(ls -1dt "$TF"/mayascale-results/*/ 2>/dev/null | head -1)
    BE=$(find "$TF"/mayascale-results -name csi_backend.json -newermt "@$RUN_T0" 2>/dev/null \
         | xargs -r ls -1t 2>/dev/null | head -1)

    if [ -z "$MANAGED" ]; then
        log "--skip-client: storage is up, no client created, so nothing to install onto."
        echo "  For a cluster you already run, re-run with --aks / --gke / --eks, or:"
        echo "    ./install-zettabranch-k8s.sh --backend-json ${BE:-<csi_backend.json>} $COLD_ARG"
        exit 0
    fi

    [ -n "$BE" ] || die "no csi_backend.json under $TF/mayascale-results/ -- the storage
       deploy writes it; re-run with --csi, or pass it yourself:
         ./install-zettabranch-k8s.sh --platform $MANAGED --backend-json <file> $COLD_ARG"

    K8S_INSTALLER="$SCRIPT_DIR/install-zettabranch-k8s.sh"
    [ -x "$K8S_INSTALLER" ] || die "install-zettabranch-k8s.sh not found next to this script"

    log "phase 2: installing onto your $MANAGED cluster (backend: $BE)"
    # No kubeconfig is created here on purpose: whichever context you are already using is
    # the one you meant. The installer prints it before doing anything.
    # shellcheck disable=SC2086
    # The storage deploy names its route table after the cluster; aks-csi.sh associates
    # it with the node subnet so pods can reach the VIPs (they sit outside every subnet).
    exec "$K8S_INSTALLER" --platform "$MANAGED" --backend-json "$BE" \
        ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} \
        ${MANAGED_CLUSTER:+--cluster "$MANAGED_CLUSTER"} \
        ${MANAGED_RG:+--resource-group "$MANAGED_RG"} \
        ${MANAGED_VNET:+--vnet "$MANAGED_VNET"} \
        ${MANAGED_SUBNET:+--subnet "$MANAGED_SUBNET"} \
        ${ZONE_ARG:+--zone "$ZONE_ARG"} \
        ${PROJECT_ARG:+--project "$PROJECT_ARG"} \
        ${EKS_REGION:+--region "$EKS_REGION"} \
        $([ "$SHOW_VALIDATE" = 1 ] && echo --validate) \
        --namespace "cnpg-$CLUSTER" --internal-lb $COLD_ARG
fi

# ---- phase 2: install the branching platform on the client validate created ----------
# validate --csi already staged csi_backend.json + csi-client-setup.sh on the client;
# add the installer + the two pgbranch helpers, then run it.
CLIENT_DIR="$TF/$CLOUD/client-testing"
CLIENT_IP=$( (cd "$CLIENT_DIR" 2>/dev/null && terraform output -raw client_public_ip 2>/dev/null) || true )
CLIENT_USER=$( (cd "$CLIENT_DIR" 2>/dev/null && terraform output -raw ssh_user 2>/dev/null) || echo mayascale )

# `terraform output` on a client-less state prints "No outputs found" -- and some versions
# put that on STDOUT, so it lands in the variable and we would scp to a warning banner.
# Keep only something that can actually be a host.
case "$CLIENT_IP" in *[!A-Za-z0-9.:_-]*|"") CLIENT_IP="" ;; esac
case "$CLIENT_USER" in *[!A-Za-z0-9._-]*|"") CLIENT_USER=mayascale ;; esac

COLD_ARG=""
[ "${BUCKET_COUNT:-0}" -gt 0 ] 2>/dev/null && COLD_ARG="--cold-pool ${CLUSTER}-cold-node1"

STAGE=("$INSTALLER" "$TF/install-snapshotter.sh" "$TF/install-cnpg.sh")
# install-zettabranch.sh runs ON the client and cannot read csi-version.env, so inject
# the pinned driver image here -- otherwise its own copy of the default drifts.
CSI_ENV="$TF/csi-version.env"; [ -r "$CSI_ENV" ] && . "$CSI_ENV"
CSI_IMG="${CSI_IMAGE_REGISTRY:-ghcr.io/zettalane-systems}/zettalane-csi:${CSI_IMAGE_VERSION:-1.0.6}"
RUN="chmod +x ~/*.sh && sudo ./install-zettabranch.sh --backend-json ~/csi_backend.json --namespace cnpg-$CLUSTER --image $CSI_IMG $COLD_ARG"
[ "$SHOW_VALIDATE" = 1 ] && RUN="$RUN --validate"

if [ -z "$CLIENT_IP" ]; then
    log "no client_public_ip from validate -- finish phase 2 yourself on the client:"
    echo "  scp ${STAGE[*]} <user>@<client>:~/"
    echo "  ssh <user>@<client> '$RUN'"
    exit 0
fi

SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=15"
[ -n "$KEY" ] && SSH_OPTS="-i $KEY $SSH_OPTS"

log "phase 2: install on ${CLIENT_USER}@${CLIENT_IP}"
# shellcheck disable=SC2086
scp $SSH_OPTS "${STAGE[@]}" "${CLIENT_USER}@${CLIENT_IP}:~/" || die "scp to client failed"
# shellcheck disable=SC2086
ssh $SSH_OPTS "${CLIENT_USER}@${CLIENT_IP}" "$RUN" \
    || die "install-zettabranch.sh failed on client (see output above)"

log "Zettabranch is up -- console URL + gateway + admin token are printed above."
