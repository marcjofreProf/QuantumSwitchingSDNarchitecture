#!/usr/bin/env bash
# inventory/register-devices.sh

set -eo pipefail

DEVICES_DIR="$(dirname "$0")/devices"
NAMESPACE="${NAMESPACE:-micro-onos}"

# Load the deployment config written by bootstrap-quantum-switching-sdn.sh.
# Values here override the addresses declared in inventory/devices/*.yaml,
# so the same repository checkout can target different physical nodes
# without editing tracked files.
QUANTUM_SDN_CONF="${HOME}/.quantum-sdn/config.env"

if [ ! -f "$QUANTUM_SDN_CONF" ]; then
    echo "[!] ERROR: $QUANTUM_SDN_CONF not found."
    echo "    Run the bootstrap once to generate it:"
    echo "      ./bootstrap-quantum-switching-sdn.sh"
    exit 1
fi

# The bootstrap writes this file once and it is the deployment's single
# source of truth. Values in the file always win over whatever happens to
# be in the shell, so that re-running this script after a reboot, after a
# redeploy, or in a fresh terminal always uses the same address the
# bootstrap was told to configure.
while IFS='=' read -r k v; do
    case "$k" in ''|\#*) continue ;; esac
    printf -v "$k" '%s' "$v"
    export "$k"
done < "$QUANTUM_SDN_CONF"

echo "[*] Loaded deployment config from $QUANTUM_SDN_CONF"

# Required values. If any is missing the script cannot do its job.
for var in CONTROLLER_HOST QUANTUM_NODE_ID QUANTUM_NODE_IP; do
    if [ -z "${!var:-}" ]; then
        echo "[!] ERROR: $var is missing from $QUANTUM_SDN_CONF."
        exit 1
    fi
done

echo "[*] Deployment values:"
echo "      CONTROLLER_HOST = $CONTROLLER_HOST"
echo "      QUANTUM_NODE_ID = $QUANTUM_NODE_ID"
echo "      QUANTUM_NODE_IP = $QUANTUM_NODE_IP"

if [ ! -d "$DEVICES_DIR" ]; then
    echo "[ERROR] Directory $DEVICES_DIR not found."
    exit 1
fi

echo "=================================================================="
echo "  Registering Quantum Devices in µONOS Topology (onos-topo)"
echo "=================================================================="

CLI_POD=$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=onos-cli -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || \
          kubectl get pods -n "$NAMESPACE" -l app=onos-cli -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || \
          kubectl get pods -n "$NAMESPACE" 2>/dev/null | grep onos-cli | awk '{print $1}' | head -n1)

if [ -z "$CLI_POD" ]; then
    echo "[!] ERROR: Unable to locate 'onos-cli' pod in namespace '$NAMESPACE'."
    exit 1
fi

# Track device IDs for post-registration verification
declare -a REGISTERED_DEVICES=()
for f in "$DEVICES_DIR"/*.yaml "$DEVICES_DIR"/*.yml; do
    [ -f "$f" ] || continue
    dev_id=$(grep -E '^[[:space:]]*id:[[:space:]]*' "$f" | head -n1 | \
             sed -E 's/^[[:space:]]*id:[[:space:]]*["'"'"']?([^"'"'"'#]+).*/\1/' | tr -d ' ')
    if [ -n "$dev_id" ]; then
        REGISTERED_DEVICES+=("$dev_id")
    fi
done

echo "[*] Devices to register: ${REGISTERED_DEVICES[*]}"
echo

# ---------------------------------------------------------------------------
# Phase 1: Build the custom YANG model plugin for the Quantum Switching device
#
# The model plugin is what teaches onos-config how to validate Set requests
# against the BeagleBone's own schema. Without it, onos-config falls back to
# the built-in "devicesim" plugin, which only implements a small subset of
# OpenConfig paths.
#
# The plugin is built as a Docker image and later added as a sidecar to the
# onos-config deployment (see Phase 2).
# ---------------------------------------------------------------------------
echo
echo "=================================================================="
echo "  Building Quantum Switching model plugin"
echo "=================================================================="

PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)/sdn-controller/northbound-interfaces/model-plugin"
YANG_SRC="$(cd "$(dirname "$0")/.." && pwd)/orchestration/yang-models/controller-quantum-switching.yang"
YANG_DST="${PLUGIN_DIR}/yang/controller-quantum-switching.yang"

if ! command -v docker >/dev/null 2>&1; then
    echo "[!] ERROR: docker not available; cannot build model plugin."
    exit 1
fi

mkdir -p "${PLUGIN_DIR}/yang"

if [ ! -f "${YANG_SRC}" ]; then
    echo "[!] ERROR: YANG model not found at ${YANG_SRC}"
    echo "    Expected repository file describing the Quantum Switching schema."
    exit 1
fi

echo "[*] Copying ${YANG_SRC} → ${YANG_DST}"
cp "${YANG_SRC}" "${YANG_DST}"

# metadata.yaml is required by the onosproject/model-compiler image.
# Derive its revision from the YANG file so the two never drift apart.
YANG_REVISION=$(grep -oE 'revision[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}' "${YANG_DST}" \
                | head -n1 | awk '{print $2}')
YANG_REVISION=${YANG_REVISION:-2026-08-29}

cat > "${PLUGIN_DIR}/metadata.yaml" <<EOF
name: controller-quantum-switching
version: 1.0.0
contactName: "SDN Architecture Team"
licenseName: "Apache-2.0"
artifactName: controller-quantum-switching
goPackage: github.com/onosproject/controller-quantum-switching
modules:
  - name: controller-quantum-switching
    organization: custom
    revision: "${YANG_REVISION}"
    file: controller-quantum-switching.yang
EOF

echo "[*] Running onosproject/model-compiler to generate Go code..."
PLUGIN_DIR_ABS=$(realpath "${PLUGIN_DIR}")
docker run --rm -v "${PLUGIN_DIR_ABS}:/config-model" \
    onosproject/model-compiler:v0.11.13

sudo chown -R "$(id -u):$(id -g)" "${PLUGIN_DIR}"

# The Makefile reads ./VERSION to build the image tag. model-compiler does
# not write this file; it must exist beforehand or the image tag becomes
# "-controller-quantum-switching-1.0.0" (no version), which Docker rejects.
# See: https://github.com/onosproject/config-models/blob/master/Makefile
PLUGIN_VERSION="1.0.0"
echo "${PLUGIN_VERSION}" > "${PLUGIN_DIR}/VERSION"

if [ ! -f "${PLUGIN_DIR}/Makefile" ]; then
    echo "[!] ERROR: model-compiler did not produce a Makefile in ${PLUGIN_DIR}."
    echo "    The YANG model likely has errors. Re-run:"
    echo "      docker run --rm -v ${PLUGIN_DIR_ABS}:/config-model onosproject/model-compiler:v0.11.13"
    exit 1
fi

# Fix the pinned libc6-compat version that no longer exists in Alpine 3.17
if [ -f "${PLUGIN_DIR}/Dockerfile" ]; then
    sed -i 's/libc6-compat=[0-9.]*-r[0-9]*/libc6-compat/g' "${PLUGIN_DIR}/Dockerfile"
fi

echo "[*] Building plugin image onosproject/controller-quantum-switching:1.0.0-... "
(
    cd "${PLUGIN_DIR}"
    make image
) || { echo "[!] ERROR: Failed to build model plugin image."; exit 1; }

PLUGIN_IMAGE="onosproject/controller-quantum-switching:${PLUGIN_VERSION}-controller-quantum-switching-${PLUGIN_VERSION}"

if ! docker images --format '{{.Repository}}:{{.Tag}}' | grep -qF "${PLUGIN_IMAGE}"; then
    echo "[!] ERROR: Expected image ${PLUGIN_IMAGE} was not produced."
    docker images | grep controller-quantum-switching || true
    exit 1
fi

# Ensure the image is present in K3s containerd. Re-importing is cheap and
# idempotent, so do it unconditionally rather than guarding on a check.
echo "[*] Importing ${PLUGIN_IMAGE} into K3s containerd..."
docker save "${PLUGIN_IMAGE}" | sudo k3s ctr images import -

# Sanity check — retry because containerd indexes the image asynchronously.
image_found=false
for i in $(seq 1 15); do
    if sudo k3s ctr images ls -q | grep -qF "docker.io/${PLUGIN_IMAGE}"; then
        image_found=true
        break
    fi
    sleep 2
done

if [ "$image_found" != true ]; then
    echo "[!] ERROR: ${PLUGIN_IMAGE} is not present in K3s containerd after 30s."
    echo "    Current images matching 'controller-quantum-switching':"
    sudo k3s ctr images ls | grep controller-quantum-switching || echo "    (none)"
    exit 1
fi

echo "[*] Confirmed: ${PLUGIN_IMAGE} is present in K3s containerd."

echo "[SUCCESS] Model plugin built and imported."

# ---------------------------------------------------------------------------
# Phase 2: Attach the model plugin as a sidecar to onos-config
#
# onos-config loads model plugins as sidecar containers. Adding a new one
# requires a `helm upgrade` with a values override, followed by a rollout.
# ---------------------------------------------------------------------------
echo
echo "=================================================================="
echo "  Attaching model plugin to onos-config"
echo "=================================================================="

ONOS_HELM_DIR="$(cd "$(dirname "$0")/.." && pwd)/onos-helm-charts"
if [ ! -d "${ONOS_HELM_DIR}/onos-umbrella" ]; then
    echo "[!] ERROR: ${ONOS_HELM_DIR}/onos-umbrella not found."
    exit 1
fi

# Check whether the plugin sidecar is already configured
CURRENT_SIDECARS=$(kubectl get deploy onos-config -n "${NAMESPACE}" \
    -o jsonpath='{.spec.template.spec.containers[*].name}' 2>/dev/null || echo "")

if echo "${CURRENT_SIDECARS}" | grep -qw "controller-quantum-switching"; then
    echo "[*] onos-config already has the controller-quantum-switching sidecar."
    echo "[*] Restarting onos-config so that it uses the plugin just built..."
    kubectl rollout restart deployment/onos-config -n "${NAMESPACE}"
    kubectl rollout status deployment/onos-config -n "${NAMESPACE}" --timeout=300s || {
        echo "[!] WARNING: onos-config rollout did not complete in time."
    }
    sleep 15
else
    echo "[*] Applying onos-config overrides (LoadBalancer + model plugins)..."

    # The overrides live in the tracked file
    # onos-helm-charts/onos-umbrella/values-quantum-sdn.yaml so that every
    # helm upgrade — here and in the bootstrap — produces the same Service
    # type and plugin list.
    OVERRIDE_VALUES="${ONOS_HELM_DIR}/onos-umbrella/values-quantum-sdn.yaml"
    if [ ! -f "${OVERRIDE_VALUES}" ]; then
        echo "[!] ERROR: ${OVERRIDE_VALUES} not found."
        exit 1
    fi

    (
        cd "${ONOS_HELM_DIR}"
        helm upgrade onos-umbrella ./onos-umbrella \
            -n "${NAMESPACE}" \
            -f "${OVERRIDE_VALUES}"
    ) || {
        echo "[!] ERROR: helm upgrade failed."
        exit 1
    }

    echo "[*] Waiting for onos-config rollout to complete..."
    kubectl rollout status deployment/onos-config -n "${NAMESPACE}" --timeout=180s || {
        echo "[!] WARNING: onos-config rollout did not complete in time."
    }

    echo "[*] Giving onos-config 15s to initialize the plugin..."
    sleep 15
fi

# Verify the sidecar exists
CURRENT_SIDECARS=$(kubectl get deploy onos-config -n "${NAMESPACE}" \
    -o jsonpath='{.spec.template.spec.containers[*].name}' 2>/dev/null || echo "")

if ! echo "${CURRENT_SIDECARS}" | grep -qw "controller-quantum-switching"; then
    echo "[!] WARNING: controller-quantum-switching sidecar is not present on onos-config."
    echo "    The device will fall back to the devicesim model plugin."
fi

# Verify onos-config sees the plugin as Loaded. If it does not, the later
# Set requests will fail with "unknown method ValidateConfigChunked" or
# similar, so abort now rather than producing a misleading config list.
echo "[*] Checking plugin status inside onos-config..."

# onos-config restarted shortly before this script runs; give it time and
# retry the plugin query. The plugin sidecar needs a few seconds after the
# main container to register itself.
CLI_POD_FOR_CHECK=$(kubectl get pods -n "${NAMESPACE}" \
    -l app.kubernetes.io/name=onos-cli \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

PLUGIN_LOADED=false
for attempt in 1 2 3 4 5 6 7 8 9 10; do
    PLUGIN_TABLE=$(kubectl exec -n "${NAMESPACE}" "$CLI_POD_FOR_CHECK" -- \
    onos config get plugins \
        --tls-cert-path /etc/ssl/certs/client1.crt \
        --tls-key-path  /etc/ssl/certs/client1.key \
        2>/dev/null || true)
    if echo "${PLUGIN_TABLE}" | grep -qE '^controller-quantum-switching-1\.0\.0[[:space:]]+Loaded'; then
        PLUGIN_LOADED=true
        break
    fi
    echo "    [attempt $attempt] plugin not Loaded yet; retrying in 6s..."
    sleep 6
done

echo "${PLUGIN_TABLE}"

if [ "$PLUGIN_LOADED" != true ]; then
    echo "[!] ERROR: controller-quantum-switching plugin is not Loaded in onos-config."
    echo "    Inspect onos-config logs:"
    echo "      kubectl logs -n ${NAMESPACE} deploy/onos-config -c controller-quantum-switching"
    echo "      kubectl logs -n ${NAMESPACE} deploy/onos-config -c onos-config | grep -i plugin"
    exit 1
fi

echo "[SUCCESS] controller-quantum-switching plugin is Loaded."

# ---------------------------------------------------------------------------
# Phase 1b: Register devices in onos-topo
# ---------------------------------------------------------------------------
python3 - "$DEVICES_DIR" "$NAMESPACE" "$CLI_POD" << 'PYEOF'
import os
import sys
import glob
import json
import subprocess
import re

devices_dir = sys.argv[1]
namespace = sys.argv[2]
cli_pod = sys.argv[3]

try:
    import yaml
    HAS_YAML = True
except ImportError:
    HAS_YAML = False

yaml_files = glob.glob(os.path.join(devices_dir, "*.yaml")) + glob.glob(os.path.join(devices_dir, "*.yml"))

if not yaml_files:
    print(f"[!] No device definition files found in {devices_dir}")
    sys.exit(0)

active_dev_ids = set()
device_configs = []

for filepath in yaml_files:
    dev_id = None
    address = None
    kind = "devicesim"
    role = "quantum-switch"
    version = "1.0.x"
    gnmi_port = None
    yaml_aspects = {}

    if HAS_YAML:
        with open(filepath, 'r') as f:
            data = yaml.safe_load(f) or {}
            dev_id = data.get("id")
            address = data.get("address")
            kind = data.get("kind_id") or data.get("kind", "devicesim")
            role = data.get("role", role)
            version = str(data.get("version", version))
            yaml_aspects = data.get("aspects", {})
            
            protocols = data.get("protocols", [])
            for proto in protocols:
                if isinstance(proto, dict):
                    name = str(proto.get("name", "")).lower()
                    port = str(proto.get("port", ""))
                    if name == "gnmi":
                        gnmi_port = port
    else:
        with open(filepath, 'r') as f:
            content = f.read()
            m_id = re.search(r'id:\s*["\']?([^"\x27\n]+)', content)
            m_addr = re.search(r'address:\s*["\']?([^"\x27\n]+)', content)
            m_kind = re.search(r'(?:kind_id|kind):\s*["\']?([^"\x27\n]+)', content)
            m_ver = re.search(r'version:\s*["\']?([^"\x27\n]+)', content)
            m_role = re.search(r'role:\s*["\']?([^"\x27\n]+)', content)
            if m_id: dev_id = m_id.group(1).strip()
            if m_addr: address = m_addr.group(1).strip()
            if m_kind: kind = m_kind.group(1).strip()
            if m_ver: version = m_ver.group(1).strip()
            if m_role: role = m_role.group(1).strip()

    if not dev_id or not address:
        print(f"[EXCLUDED] Skipping {filepath}: Missing 'id' or 'address'.")
        continue

    # Runtime override: if QUANTUM_NODE_IP is set in the environment and
    # this device matches QUANTUM_NODE_ID, rewrite the address before it
    # is pushed to onos-topo. The YAML keeps its declared default; the
    # environment provides the deployment-specific value.
    env_node_id = os.environ.get("QUANTUM_NODE_ID")
    env_node_ip = os.environ.get("QUANTUM_NODE_IP")
    if env_node_id and env_node_ip and dev_id == env_node_id:
        override_addr = f"{env_node_ip}:50051"
        print(f"[*] Using address for '{dev_id}' from config.env: "
              f"{address} -> {override_addr}")
        address = override_addr

        # Always rebuild the Configurable aspect so the config file's
        # value wins whether or not the tracked YAML declared one. Without
        # this, if the YAML lacks the aspect, the entity gets registered
        # without an address and onos-config cannot open a southbound
        # channel to the device.
        if not isinstance(yaml_aspects, dict):
            yaml_aspects = {}
        cfg = yaml_aspects.get("onos.topo.Configurable")
        if not isinstance(cfg, dict):
            cfg = {}
        cfg["address"] = override_addr
        cfg.setdefault("type", kind)
        cfg.setdefault("version", version)
        yaml_aspects["onos.topo.Configurable"] = cfg

        # The BeagleBone's gNMI server is plaintext; make sure onos-config
        # knows it should not attempt TLS to the device.
        yaml_aspects.setdefault(
            "onos.topo.TLSOptions",
            {"plain": True, "insecure": True},
        )

    active_dev_ids.add(dev_id)
    device_configs.append({
        'dev_id': dev_id,
        'address': address,
        'kind': kind,
        'role': role,
        'version': version,
        'gnmi_port': gnmi_port,
        'yaml_aspects': yaml_aspects
    })

# Remove stale topology entities from onos-topo
res_topo = subprocess.run(
    ["kubectl", "exec", "-n", namespace, cli_pod, "--", "onos",
     "topo", "get", "entities",
     "--service-address", "onos-topo:5150",
     "--tls-cert-path", "/etc/ssl/certs/client1.crt",
     "--tls-key-path",  "/etc/ssl/certs/client1.key"],
    capture_output=True, text=True
)
if res_topo.returncode == 0:
    for line in res_topo.stdout.splitlines():
        parts = line.split()
        if parts:
            ent_id = parts[0]
            if ent_id not in active_dev_ids and ent_id not in ["Entity", "ID", "Entity ID"] and not ent_id.startswith("gnmi:"):
                print(f"[*] Removing stale topology entity: '{ent_id}'")
                subprocess.run(
                    ["kubectl", "exec", "-n", namespace, cli_pod, "--", "onos",
                     "topo", "delete", "entity", ent_id,
                     "--service-address", "onos-topo:5150",
                     "--tls-cert-path", "/etc/ssl/certs/client1.crt",
                     "--tls-key-path",  "/etc/ssl/certs/client1.key"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
                )

# Provision active devices cleanly
for cfg in device_configs:
    dev_id = cfg['dev_id']
    address = cfg['address']
    kind = cfg['kind']
    version = cfg['version']
    yaml_aspects = cfg['yaml_aspects']
    
    address = cfg['address']
    kind = cfg['kind']
    version = cfg['version']
    yaml_aspects = cfg['yaml_aspects']

    print(f"[*] Provisioning Topology Entity: '{dev_id}' "
          f"(Kind: '{kind}') -> Primary: '{address}'")
    
    subprocess.run(
        ["kubectl", "exec", "-n", namespace, cli_pod, "--", "onos",
         "topo", "delete", "entity", dev_id,
         "--service-address", "onos-topo:5150",
         "--tls-cert-path", "/etc/ssl/certs/client1.crt",
         "--tls-key-path",  "/etc/ssl/certs/client1.key"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )

    cmd_create = [
        "kubectl", "exec", "-n", namespace, cli_pod, "--",
        "onos", "topo", "create", "entity", dev_id, "-k", kind,
        "--service-address", "onos-topo:5150",
        "--tls-cert-path", "/etc/ssl/certs/client1.crt",
        "--tls-key-path",  "/etc/ssl/certs/client1.key"
    ]
    res_create = subprocess.run(cmd_create, capture_output=True, text=True)

    attrs = []
    
    if "onos.topo.Configurable" in yaml_aspects:
        configurable = yaml_aspects["onos.topo.Configurable"]
        
        if not isinstance(configurable, dict):
            print(f"    [WARNING] Invalid onos.topo.Configurable "
                  f"for '{dev_id}'")
            continue
        
        attrs.append(
            f"onos.topo.Configurable={json.dumps(configurable, separators=(',', ':'))}"
        )
    else:
        attrs.append(
            "onos.topo.Configurable=" +
            json.dumps({
                "address": address,
                "type": kind,
                "version": version
            }, separators=(',', ':'))
        )
    
    if "onos.topo.TLSOptions" in yaml_aspects:
        tls_options = yaml_aspects["onos.topo.TLSOptions"]

        if not isinstance(tls_options, dict):
            print(f"    [WARNING] Invalid onos.topo.TLSOptions "
                  f"for '{dev_id}'")
            continue

        attrs.append(
            f"onos.topo.TLSOptions={json.dumps(tls_options, separators=(',', ':'))}"
        )
    else:
        attrs.append(
            'onos.topo.TLSOptions={"plain":true,"insecure":true}'
        )

    cmd_set = [
        "kubectl", "exec", "-n", namespace, cli_pod, "--",
        "onos", "topo", "set", "entity", dev_id,
        "--service-address", "onos-topo:5150",
        "--tls-cert-path", "/etc/ssl/certs/client1.crt",
        "--tls-key-path",  "/etc/ssl/certs/client1.key"
    ]
    for attr in attrs:
        cmd_set.extend(["-a", attr])

    result = subprocess.run(cmd_set, capture_output=True, text=True)

    verify = subprocess.run(
        [
            "kubectl", "exec", "-n", namespace, cli_pod, "--",
            "onos", "topo", "get", "entity", dev_id, "-v",
            "--service-address", "onos-topo:5150",
            "--tls-cert-path", "/etc/ssl/certs/client1.crt",
            "--tls-key-path",  "/etc/ssl/certs/client1.key"
        ],
        capture_output=True,
        text=True
    )

    if verify.returncode == 0:
        print(f"    [SUCCESS] Verified topology entity '{dev_id}'.")
        print(verify.stdout.strip())

        # Confirm the Configurable aspect actually carries the address we
        # wrote. If onos-topo accepted the entity but dropped the aspect,
        # onos-config's southbound client will silently never connect.
        if f"{address}" not in verify.stdout:
            print(
                f"    [ERROR] Entity '{dev_id}' does not carry the expected "
                f"address '{address}'."
            )
            print(
                "            onos-topo may have rejected the Configurable "
                "aspect. Aborting."
            )
            sys.exit(1)
    else:
        print(
            f"    [WARNING] Entity '{dev_id}' was created, "
            f"but verification failed:"
        )
        print(verify.stderr.strip())

PYEOF

# ---------------------------------------------------------------------------
# Phase 3: Register devices with onos-config directly via gNMI extensions
#
# onos-config reads onos-topo ONCE at startup and does not automatically
# pick up entities added later (known limitation). Extensions 101 (version)
# and 102 (type) tell onos-config which model plugin to use for a target
# it does not know about, allowing it to store config internally without
# needing the device to be reachable.
# ---------------------------------------------------------------------------
echo
echo "=================================================================="
echo "  Registering devices with onos-config via gNMI extensions"
echo "=================================================================="

# -------------------------------------------------------------------------
# Note on cleanup: onos-config's `rollback` command is designed for
# user-driven "undo my last change" workflows, not for bulk-clearing a
# config store. Every rollback itself creates a new transaction, and the
# strict "latest change per target" rule makes out-of-order rollbacks fail.
# We do NOT attempt automatic cleanup here. To reset the store, delete
# the micro-onos namespace and re-run the bootstrap.
# -------------------------------------------------------------------------
echo "[*] Current onos-config configurations (before Set):"
kubectl exec -n "$NAMESPACE" "$CLI_POD" -- \
    onos config get configurations \
        --tls-cert-path /etc/ssl/certs/client1.crt \
        --tls-key-path  /etc/ssl/certs/client1.key \
        2>/dev/null || true
echo

# Extract the client certs from the onos-cli pod to a temp dir on the host.
# Use `kubectl exec -- cat` instead of `kubectl cp`, because the cert files
# inside the pod may be symlinks (Secret volume mount) and `kubectl cp`
# silently skips symlinks, leaving the destination empty.
# Extract the client certs from the onos-cli pod
CERT_DIR="$(mktemp -d)"
kubectl exec -n "${NAMESPACE}" "${CLI_POD}" -- cat /etc/ssl/certs/client1.crt > "${CERT_DIR}/client1.crt"
kubectl exec -n "${NAMESPACE}" "${CLI_POD}" -- cat /etc/ssl/certs/client1.key > "${CERT_DIR}/client1.key"

# Also extract the server's CA from the onos-config pod so the Python
# client can verify the server certificate properly.
CONFIG_POD=$(kubectl get pods -n "${NAMESPACE}" -l app.kubernetes.io/name=onos-config -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || \
             kubectl get pods -n "${NAMESPACE}" -l app=onos -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

if [ -n "${CONFIG_POD}" ]; then
    kubectl exec -n "${NAMESPACE}" "${CONFIG_POD}" -- cat /etc/onos/certs/tls.cacrt > "${CERT_DIR}/tls.cacrt" 2>/dev/null || true
fi

# Sanity check
for f in client1.crt client1.key; do
    if [ ! -s "${CERT_DIR}/${f}" ]; then
        echo "[!] ERROR: Failed to extract ${f} from ${CLI_POD}."
        exit 1
    fi
done

if [ ! -s "${CERT_DIR}/tls.cacrt" ]; then
    echo "[!] WARNING: Could not extract server CA (tls.cacrt) from onos-config."
    echo "    Python client will fail server verification."
fi

# Sanity check: both files must be non-empty
if [ ! -s "${CERT_DIR}/client1.crt" ] || [ ! -s "${CERT_DIR}/client1.key" ]; then
    echo "[!] ERROR: Failed to extract certs from ${CLI_POD}."
    echo "    Check: kubectl exec -n ${NAMESPACE} ${CLI_POD} -- ls -l /etc/ssl/certs/"
    exit 1
fi

# Kill any stale port-forward from a previous interrupted run so it can
# never confuse the health check below.
pkill -f 'kubectl.*port-forward.*onos-config' 2>/dev/null || true

# We don't use port-forward at all. The bootstrap pins onos-config's
# externalIP to ${CONTROLLER_HOST}, and `gnmic capabilities` against
# ${CONTROLLER_HOST}:5150 works from this host. Direct is both faster and
# immune to the "port bound, tunnel dead" failure mode.
ONOS_CONFIG_ADDR="${CONTROLLER_HOST}:5150"
echo "[*] onos-config endpoint: ${ONOS_CONFIG_ADDR}"

# Hard pre-flight so a broken onos-config fails in seconds, not minutes.
if ! timeout 5 nc -z -w 3 "${CONTROLLER_HOST}" 5150 2>/dev/null; then
    echo "[!] ERROR: onos-config not reachable at ${ONOS_CONFIG_ADDR}."
    echo "    kubectl -n ${NAMESPACE} get svc onos-config -o yaml | grep -A3 externalIPs"
    echo "    nc -zv ${CONTROLLER_HOST} 5150"
    exit 1
fi
echo "[*] onos-config TCP :5150 reachable."

trap 'rm -rf "$CERT_DIR"' EXIT

# Resolve the project venv Python (has grpc/grpc_tools installed)
VENV_PY="$(cd "$(dirname "$0")/.." && pwd)/.venv/bin/python"
if [ ! -x "$VENV_PY" ]; then
    echo "[!] ERROR: Project venv Python not found at: $VENV_PY"
    echo "    Create it with:"
    echo "      python3 -m venv .venv"
    echo "      .venv/bin/pip install grpcio grpcio-tools protobuf"
    exit 1
fi
echo "[*] Using venv Python: $VENV_PY"

# Verify the Python gNMI stubs are present (we do NOT regenerate them here;
# the bootstrap script is responsible for generating them).
PROTO_DIR="$(cd "$(dirname "$0")/.." && pwd)/proto"
GNMI_EXT_PB2="${PROTO_DIR}/github/com/openconfig/gnmi/proto/gnmi_ext/gnmi_ext_pb2.py"

if [ ! -f "${PROTO_DIR}/gnmi_pb2.py" ] || [ ! -f "${PROTO_DIR}/gnmi_pb2_grpc.py" ] || [ ! -f "${GNMI_EXT_PB2}" ]; then
    echo "[!] ERROR: Python gNMI stubs missing. Expected:"
    echo "      ${PROTO_DIR}/gnmi_pb2.py"
    echo "      ${PROTO_DIR}/gnmi_pb2_grpc.py"
    echo "      ${GNMI_EXT_PB2}"
    echo "    Regenerate with:"
    echo "      .venv/bin/python -m grpc_tools.protoc \\"
    echo "        -I${PROTO_DIR} \\"
    echo "        --python_out=${PROTO_DIR} \\"
    echo "        --grpc_python_out=${PROTO_DIR} \\"
    echo "        ${PROTO_DIR}/gnmi.proto \\"
    echo "        ${PROTO_DIR}/github.com/openconfig/gnmi/proto/gnmi_ext/gnmi_ext.proto"
    exit 1
fi

# Count Set failures so we can report accurately at the end
SET_FAILURES=0

# Run the extension-based registration for each device
for cfg in "${REGISTERED_DEVICES[@]}"; do
    # Read kind and version from the YAML
    yaml_file=$(grep -l "id:\s*[\"']\?${cfg}[\"']\?" "$DEVICES_DIR"/*.yaml 2>/dev/null | head -n1)
    if [ -z "$yaml_file" ]; then
        echo "[!] Could not find YAML for device '$cfg'; skipping."
        continue
    fi

    dev_type=$(grep -E '^\s*(kind_id|kind):\s*' "$yaml_file" | head -n1 | \
               sed -E 's/^\s*(kind_id|kind):\s*["'"'"']?([^"'"'"'#]+).*/\2/' | tr -d ' ')
    dev_version=$(grep -E '^\s*version:\s*' "$yaml_file" | head -n1 | \
                  sed -E 's/^\s*version:\s*["'"'"']?([^"'"'"'#]+).*/\1/' | tr -d ' ')
    dev_type=${dev_type:-devicesim}
    dev_version=${dev_version:-1.0.x}

    echo
    echo "[*] Sending Set with extensions to onos-config for '$cfg'"
    echo "    type='$dev_type' version='$dev_version'"

    # Per-device path/value
    # Every device registered with kind_id=controller-quantum-switching uses
    # the same custom model plugin. Its only writable leaf is /switching/state.
    # The old /system/config/motd-banner path belonged to the devicesim
    # model, which is no longer the kind used for devicesim-1.
    set_path="/switching/state"
    set_value="enabled"

    timeout -k 5 30 "$VENV_PY" "$(dirname "$0")/gnmi_set_with_ext.py" \
        --address "${ONOS_CONFIG_ADDR}" \
        --target "$cfg" \
        --type "$dev_type" \
        --version "$dev_version" \
        --path "$set_path" \
        --value "$set_value" \
        --cert "${CERT_DIR}/client1.crt" \
        --key  "${CERT_DIR}/client1.key" \
        --ca   "${CERT_DIR}/tls.cacrt" \
        --server-name "onos-config.opennetworking.org" \
        || { echo "    [WARNING] Set failed for '$cfg' (see above)."; SET_FAILURES=$((SET_FAILURES + 1)); }
done

echo
echo "[*] Verifying onos-config now knows about the targets..."
kubectl exec -n "$NAMESPACE" "$CLI_POD" -- \
    onos config get configurations \
        --tls-cert-path /etc/ssl/certs/client1.crt \
        --tls-key-path  /etc/ssl/certs/client1.key || true

echo
if [ "$SET_FAILURES" -gt 0 ]; then
    echo "[WARNING] Device registration finished with $SET_FAILURES Set failure(s)."
else
    echo "[SUCCESS] Device registration with onos-config complete."
fi
