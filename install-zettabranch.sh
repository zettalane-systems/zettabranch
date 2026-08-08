#!/usr/bin/env bash
# install-zettabranch.sh -- one-shot installer for Zettabranch (branchable Postgres
# on MayaScale) on a CLIENT host, after a terraform storage deploy. Turns the manual
# bootstrap into one idempotent script; everything pulls from PUBLIC ghcr by default:
#   0. host psql (postgresql-client) -- the gateway + sanity need it
#   1. CSI driver (k3s + helm + image)     via terraform/csi-client-setup.sh
#   2. external-snapshotter (if absent)    via terraform/install-snapshotter.sh
#   3. CloudNativePG + hot StorageClass    via terraform/install-cnpg.sh
#   4. cold StorageClass (pool + coldPool) (only with --cold-pool)
#   5. the platform image                  (pulled from ghcr, or a local tar)
#   6. operator + gateway + CRDs           via `helm install`
# Helper scripts for steps 1-3 are resolved from ./terraform/ -- the clone of
# zettalane-systems/terraform that ships in this repo (override --scripts-dir).
# Everything runs in-cluster: no host Node, no systemd units, nothing distro-specific.
# Re-runnable: each step guards on "already installed". Prints the ADMIN TOKEN +
# console URL + gateway endpoint at the end.
#
#   # all-ghcr (defaults shown in [] -- only --backend-json is required):
#   sudo ./install-zettabranch.sh --backend-json ~/csi_backend.json \
#        [--image ghcr.io/zettalane-systems/zettalane-csi:1.0.6] \
#        [--pgb-chart oci://ghcr.io/zettalane-systems/charts/zettabranch] \
#        [--pgb-version 1.0.0] [--cold-pool <cold-pool>] [--gateway-host <ip>]
#   # registry-less (local tars):
#        [--image-tar ~/zettalane-csi-1.0.6.tar]
#        [--pgb-image-tar ~/zettabranch-1.0.0.tar --pgb-chart ~/...tgz]
#   # override the helper location (default ./terraform): [--scripts-dir <dir>]
set -euo pipefail

SHOW_VALIDATE=""   # --validate: print the internal smoke-test line
BACKEND="" IMAGE_TAR="" IMAGE="" COLD_POOL="" HOT_POOL="" ADMIN_TOKEN="" GATEWAY_HOST=""
NS="zettabranch" PLAT="" SCRIPTS=""
PGB_IMAGE_TAR="" PGB_CHART="" PGB_VERSION=""
# CSI + platform artifacts default to the PUBLIC ghcr channel (source of truth).
CSI_CHART="oci://ghcr.io/zettalane-systems/charts/zettalane-csi" CSI_CHART_VERSION="1.0.0"
# the fixed CSI image (single-node ownerServer + cold-pool support); override with --image.
# FALLBACK ONLY -- deploy-zettabranch.sh passes --image from terraform/csi-version.env,
# which is the source of truth. Keep this in step when that file moves.
CSI_IMAGE_DEFAULT="ghcr.io/zettalane-systems/zettalane-csi:1.0.6"
while [ $# -gt 0 ]; do case "$1" in
  --validate)     SHOW_VALIDATE=1; shift ;;   # undocumented: internal smoke test
  --backend-json) BACKEND=$2; shift 2 ;;
  --image-tar)    IMAGE_TAR=$2; shift 2 ;;
  --image)        IMAGE=$2; shift 2 ;;
  --csi-chart)    CSI_CHART=$2; shift 2 ;;
  --csi-chart-version) CSI_CHART_VERSION=$2; shift 2 ;;
  --pgb-image-tar) PGB_IMAGE_TAR=$2; shift 2 ;;
  --pgb-chart)     PGB_CHART=$2; shift 2 ;;
  --pgb-version)   PGB_VERSION=$2; shift 2 ;;
  --cold-pool)    COLD_POOL=$2; shift 2 ;;
  --hot-pool)     HOT_POOL=$2; shift 2 ;;
  --admin-token)  ADMIN_TOKEN=$2; shift 2 ;;
  --gateway-host) GATEWAY_HOST=$2; shift 2 ;;
  --namespace)    NS=$2; shift 2 ;;
  --platform-dir) PLAT=$2; shift 2 ;;
  --scripts-dir)  SCRIPTS=$2; shift 2 ;;
  -h|--help)      grep '^#' "$0" | sed 's/^# \?//'; exit 0 ;;
  *) echo "unknown arg: $1"; exit 2 ;;
esac; done

log(){ echo; echo "==> $*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
have(){ command -v "$1" >/dev/null 2>&1; }
HERE=$(cd "$(dirname "$0")" && pwd)
# helpers ship in the zettalane-terraform clone; find_file also checks $HERE + $HOME
# (scp'd flat next to the installer). NOT $PWD -- CWD could pick a stale stray copy.
SCRIPTS="${SCRIPTS:-$HERE/terraform}"
K="sudo k3s kubectl"

# ---- inputs -----------------------------------------------------------------
[ -n "$BACKEND" ] || die "--backend-json required (terraform -chdir=<cloud>/mayascale output -json csi_backend > csi_backend.json)"
[ -f "$BACKEND" ] || die "backend json not found: $BACKEND"
# default to the published fixed CSI image unless a tar or explicit image was given.
[ -n "$IMAGE_TAR" ] || [ -n "$IMAGE" ] || IMAGE="$CSI_IMAGE_DEFAULT"
[ -z "$IMAGE_TAR" ] || [ -f "$IMAGE_TAR" ] || die "image tar not found: $IMAGE_TAR"

# locate the CSI helper scripts in ./terraform (the zettalane-terraform clone).
find_file(){ for d in "$SCRIPTS" "$HERE" "$HOME"; do [ -n "$d" ] && [ -e "$d/$1" ] && { echo "$d/$1"; return 0; }; done; return 1; }
CSI_SETUP=$(find_file csi-client-setup.sh) || die "csi-client-setup.sh not found in ./terraform (clone zettalane-systems/terraform there, or pass --scripts-dir <dir>)"
SNAP=$(find_file install-snapshotter.sh) || true
CNPG=$(find_file install-cnpg.sh) || true
# the platform repo is OPTIONAL (the chart carries CRDs + manifests); only used to
# locate a chart tgz sitting next to the installer.
[ -n "$PLAT" ] || { for d in "$HERE/.." "$HOME/pg-branch-platform"; do [ -f "$d/services/operator/index.js" ] && { PLAT=$(cd "$d" && pwd); break; }; done; }

# chart: explicit --pgb-chart, else a local tgz, else the published OCI chart on ghcr.
[ -n "$PGB_IMAGE_TAR" ] || PGB_IMAGE_TAR=$(ls -1t "$HOME"/zettabranch-*.tar 2>/dev/null | head -1 || true)
[ -z "$PGB_IMAGE_TAR" ] || [ -f "$PGB_IMAGE_TAR" ] || die "platform image tar not found: $PGB_IMAGE_TAR"
if [ -z "$PGB_CHART" ]; then
  for d in "$HOME" "$HERE" "${PLAT:-/nonexistent}/dist"; do
    c=$(ls -1t "$d"/zettabranch-*.tgz 2>/dev/null | head -1 || true)
    [ -n "$c" ] && { PGB_CHART=$c; break; }
  done
fi
# ghcr fallback. Deliberately NO version default: helm resolves an unversioned OCI chart
# to the newest published one, so a fresh install always gets the current release. Pinning
# it here is how installs kept landing on 1.0.0 after 1.0.1 shipped -- the tag existed on
# ghcr, nothing ever asked for it. Pin explicitly with --pgb-version when you need to.
# (Needs a helm that resolves unversioned OCI refs; csi-client-setup installs a current one.)
[ -n "$PGB_CHART" ] || PGB_CHART="oci://ghcr.io/zettalane-systems/charts/zettabranch"

# derived defaults
[ -n "$ADMIN_TOKEN" ] || ADMIN_TOKEN="zb_$(head -c24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c32)"
[ -n "$GATEWAY_HOST" ] || GATEWAY_HOST=$(hostname -I 2>/dev/null | awk '{print $1}')
[ -n "$HOT_POOL" ] || HOT_POOL=$(python3 -c "import json;print(next(iter(json.load(open('$BACKEND')).get('pools',{})),''))" 2>/dev/null || true)

echo "Zettabranch installer (branchable Postgres on MayaScale)"
echo "  backend=$BACKEND  image=${IMAGE_TAR:-$IMAGE}"
echo "  hot-pool=${HOT_POOL:-?}  cold-pool=${COLD_POOL:-<none, hot-only>}  ns=$NS"
echo "  chart=$PGB_CHART${PGB_VERSION:+ @$PGB_VERSION}  pgb-image=${PGB_IMAGE_TAR:-<from registry>}"
echo "  helpers=$SCRIPTS  gateway-host=$GATEWAY_HOST"

# apt on Ubuntu clients races apt-daily (the boot-time auto-update holds the apt
# lock, and can hang on a mirror). Wait for the lock (DPkg::Lock::Timeout); if a
# hung apt-get still holds it after the timeout, kill it (a metadata 'update' --
# safe, ours has returned) and retry once. Stop the timers so a fresh apt-daily
# can't grab the lock mid-run.
_SUDO=""; [ "$(id -u)" -eq 0 ] || _SUDO="sudo"
apt_get() {
    $_SUDO systemctl stop apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
    $_SUDO env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 "$@" && return 0
    $_SUDO pkill -9 -x apt-get 2>/dev/null || true; sleep 2
    $_SUDO dpkg --configure -a >/dev/null 2>&1 || true
    $_SUDO env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 "$@"
}

# ---- client tools: psql (gateway connect + sanity + the closing hints) ------
# The gateway hands out PG connection URIs; sanity.sh and the "psql -d <branch>"
# steps below need a HOST psql. Nothing else installs it (csi-client-setup pulls
# only CSI deps), so ensure it here, cross-distro (deb: postgresql-client).
if ! have psql; then
  log "installing postgresql client (psql)"
  . /etc/os-release 2>/dev/null || true
  case "${ID:-}" in
    ubuntu|debian) apt_get update -qq >/dev/null 2>&1 && apt_get install -y -qq postgresql-client >/dev/null 2>&1 ;;
    rocky|rhel|almalinux|centos|fedora) sudo dnf install -y -q postgresql >/dev/null 2>&1 ;;
    *) echo "  WARN: unknown distro '${ID:-?}' -- install a postgresql client manually" ;;
  esac
  have psql || echo "  WARN: psql still missing -- gateway connect / sanity will fail until installed"
fi

# ---- 1. CSI driver ----------------------------------------------------------
log "1/6 CSI driver"
if have k3s && $K get deploy -n zettalane-csi csi-mayascale-controller >/dev/null 2>&1; then
  echo "  CSI driver already deployed -- skipping csi-client-setup"
else
  IMG_ARG=(--image-tar "$IMAGE_TAR")
  if [ -n "$IMAGE" ]; then
    # pulling the driver image from a registry -> pull the chart from ghcr too
    # (a local tar carries its own chart expectation, so only add for --image).
    IMG_ARG=(--image "$IMAGE" --chart "$CSI_CHART")
    [ -n "$CSI_CHART_VERSION" ] && IMG_ARG+=(--chart-version "$CSI_CHART_VERSION")
  fi
  sudo bash "$CSI_SETUP" --backend-json "$BACKEND" "${IMG_ARG[@]}"
fi
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

# ---- 2. external-snapshotter ------------------------------------------------
log "2/6 external-snapshotter"
if $K get crd volumesnapshotclasses.snapshot.storage.k8s.io >/dev/null 2>&1 \
   && $K get volumesnapshotclass csi-mayascale-vsc >/dev/null 2>&1; then
  echo "  snapshotter + VolumeSnapshotClass already present -- skipping"
elif [ -n "$SNAP" ]; then
  sudo bash "$SNAP"
else
  die "install-snapshotter.sh not found in ./terraform and snapshotter absent (pass --scripts-dir)"
fi

# ---- 3. CloudNativePG + hot StorageClass ------------------------------------
log "3/6 CloudNativePG + hot StorageClass"
if $K get sc cnpg-mayascale >/dev/null 2>&1 && $K get deploy -A 2>/dev/null | grep -q cloudnative-pg; then
  echo "  CNPG + cnpg-mayascale SC already present -- skipping"
elif [ -n "$CNPG" ]; then
  sudo bash "$CNPG"
else
  die "install-cnpg.sh not found in ./terraform and CNPG absent (pass --scripts-dir)"
fi

# ---- 4. cold StorageClass ---------------------------------------------------
log "4/6 cold StorageClass"
if [ -z "$COLD_POOL" ]; then
  echo "  --cold-pool not given -- hot-only install (no cold tier)"
elif $K get sc cnpg-mayascale-cold >/dev/null 2>&1; then
  echo "  cnpg-mayascale-cold already present -- skipping"
else
  [ -n "$HOT_POOL" ] || die "could not derive hot pool from backend json (pass --hot-pool)"
  cat <<YAML | $K apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: { name: cnpg-mayascale-cold }
provisioner: csi-mayascale.zettalane.com
# thin: a cold twin holds an idle branch's delta -- reserving full volsize
# against the cold pool is what breaks "pay only for what changed".
parameters: { protocol: nvme-of, pool: $HOT_POOL, coldPool: $COLD_POOL, fsType: xfs, thin: "true" }
reclaimPolicy: Delete
volumeBindingMode: Immediate
YAML
  echo "  created cnpg-mayascale-cold (pool=$HOT_POOL coldPool=$COLD_POOL)"
fi

# Default branch StorageClass -- durable-by-default. With a cold pool, new branches
# land on the cold SC (live on NVMe + a cold twin) so idle-sleep and drain-on-shutdown
# protect them; the user never picks hot vs cold. Hot-only installs use the plain hot SC.
DEFAULT_SC=cnpg-mayascale
[ -n "$COLD_POOL" ] && DEFAULT_SC=cnpg-mayascale-cold
echo "  default branch StorageClass -> $DEFAULT_SC"

# ---- 5. platform image ------------------------------------------------------
# Containers, not host Node: nothing distro-specific is installed on the client.
log "5/6 platform image"
if [ -n "$PGB_IMAGE_TAR" ]; then
  # registry-less: the tar carries the same ref the chart defaults to, so the
  # only override needed is pullPolicy=Never (set at helm install below).
  # ctr's output format varies by version ("unpacking <ref>" vs "<ref> saved"),
  # so don't parse it -- import, then ask containerd what it now holds.
  sudo k3s ctr images import "$PGB_IMAGE_TAR" || die "ctr import failed ($PGB_IMAGE_TAR)"
  PGB_IMAGE_REF=$(sudo k3s ctr images ls -q | grep -m1 zettabranch || true)
  [ -n "$PGB_IMAGE_REF" ] || die "no zettabranch image in containerd after import"
  echo "  imported $PGB_IMAGE_REF"
  PGB_PULL=Never
else
  echo "  pulling from registry at install time ($PGB_CHART)"
  PGB_PULL=IfNotPresent
fi

# ---- 6. operator + gateway (helm) -------------------------------------------
log "6/6 Zettabranch services (helm: CRDs + operator + gateway)"
$K create namespace "$NS" >/dev/null 2>&1 || true
sudo pkill -f "[h]ttp.server 9099" 2>/dev/null || true   # free :9099 if a preview holds it
HELM="sudo helm --kubeconfig /etc/rancher/k3s/k3s.yaml"
have helm || die "helm not found (csi-client-setup.sh installs it -- run step 1 first)"
# shellcheck disable=SC2086
$HELM upgrade --install zettabranch "$PGB_CHART" ${PGB_VERSION:+--version "$PGB_VERSION"} \
  --namespace "$NS" \
  --set namespace="$NS" \
  --set image.pullPolicy="$PGB_PULL" \
  --set hotStorageClass="$DEFAULT_SC" \
  --set gatewayHost="$GATEWAY_HOST" \
  --set apiToken="$ADMIN_TOKEN" \
  --set console.service.type=NodePort \
  --set console.service.nodePort=30099 \
  --wait --timeout 5m
$K -n "$NS" rollout status deploy/pg-branch-operator --timeout=90s
$K -n "$NS" rollout status deploy/pg-branch-gateway  --timeout=90s
$K -n "$NS" get deploy,svc -l 'app in (pg-branch-operator,pg-branch-gateway)' 2>/dev/null || true

# ---- zettab CLI -------------------------------------------------------------
# The console + REST API bind the client's PRIVATE ip, so this box is where people
# actually drive them -- ship the CLI here and log it in, rather than leaving curl as
# the only interface. BEST EFFORT: an air-gapped or egress-filtered client must still
# finish the install, the platform is unaffected.
# (Future: serve it from the storage node instead -- mayaserv already exposes
#  /unauthenticated/ on :2020 with no login, so no egress at all. See memory
#  zettab-cli-distribution.)
# The asset is the RAW static binary, not a tarball: one curl, nothing to unpack, and
# no layout contract that a future release could break silently (this fetch fails quiet
# by design). Download to a temp file and move it into place only on success, so a
# truncated transfer can't leave a half-written binary on PATH.
CLI_URL="${ZB_CLI_URL:-https://github.com/zettalane-systems/zettab/releases/latest/download/zettab_linux_amd64}"
if command -v zettab >/dev/null 2>&1; then
  echo "  zettab already installed ($(command -v zettab))"
  ZB_CLI=zettab
elif curl -fsSL --connect-timeout 10 -o /tmp/zettab.$$ "$CLI_URL" 2>/dev/null \
     && sudo install -m 0755 /tmp/zettab.$$ /usr/local/bin/zettab 2>/dev/null; then
  rm -f /tmp/zettab.$$
  echo "  zettab installed -> /usr/local/bin/zettab"
  ZB_CLI=zettab
else
  rm -f /tmp/zettab.$$
  echo "  zettab CLI not fetched (no release yet / no egress) -- REST API is unaffected"
  ZB_CLI=""
fi
# Log in as the INVOKING user, not root: under `sudo ./install-...` the config would
# land in /root and the human's own shell would still be unconfigured.
if [ -n "$ZB_CLI" ]; then
  CLI_USER="${SUDO_USER:-$(id -un)}"
  CLI_HOME=$(getent passwd "$CLI_USER" | cut -d: -f6)
  ZB_LOGIN="zettab login --api http://$GATEWAY_HOST:30099 --token $ADMIN_TOKEN"
  if [ "$CLI_USER" = "$(id -un)" ]; then LOGIN_AS=""; else LOGIN_AS="sudo -u $CLI_USER env HOME=$CLI_HOME"; fi
  if $LOGIN_AS $ZB_LOGIN >/dev/null 2>&1; then
    echo "  zettab logged in as $CLI_USER (config: $CLI_HOME/.config/zettab)"
  else
    echo "  zettab installed but not logged in -- run: $ZB_LOGIN"
  fi
fi

# ---- done -------------------------------------------------------------------
cat <<DONE

============================================================
 Zettabranch is UP (branchable Postgres on MayaScale).

  ADMIN TOKEN : $ADMIN_TOKEN
  console     : http://$GATEWAY_HOST:30099  (Authorization: Bearer <admin token>)
  gateway     : $GATEWAY_HOST:5432          (psql -d <branch> as the branch app user)
  namespace   : $NS

 Next:${ZB_CLI:+
  - the zettab CLI is installed and logged in:
        zettab project create acme && zettab create branch main -p acme && zettab branch tree -p acme}
  - open the console (or curl the REST API) with the admin token
  - create a project:   curl -H "Authorization: Bearer $ADMIN_TOKEN" \\
        -d '{"name":"acme"}' http://$GATEWAY_HOST:30099/v1/projects
  - mint a project-scoped token (a "user") to hand a team:
        curl -H "Authorization: Bearer $ADMIN_TOKEN" -d '{"projects":["acme"]}' \\
        http://$GATEWAY_HOST:30099/v1/tokens
${SHOW_VALIDATE:+  - smoke test:  cd ${PLAT:-<repo>}/services/operator/tests && API_TOKEN=$ADMIN_TOKEN ./sanity.sh
}============================================================
DONE
