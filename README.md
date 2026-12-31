# QuantumSwitchingSDNarchitecture
Project to develop the quantum network infrastructure for SDN switching

This project works in tandem with the data plane repository: [QuantumNodeSwitchingSDNoperation](https://github.com/marcjofreProf/QuantumNodeSwitchingSDNoperation.git), which houses the nodes deployments for switching; and the operations and service repository: [QuantumServiceOperationSDNarchitecture](https://github.com/marcjofreProf/QuantumServiceOperationSDNarchitecture.git), which supports operations and services for users.

```text
quantum-sdn-architecture/
├── .github/workflows/          # CI/CD pipelines (linting, container builds)
├── deploy/                     # Infrastructure as Code (IaC) for 6G-OpenLab
│   ├── k8s-cluster/            # Kubernetes bootstrapping scripts/manifests
│   └── vm-provisioning/        # Terraform/Ansible for the µONOS VM
├── docs/                       # Architecture schematics, PDFs, and API references
├── hardware-agents/            # Device-level execution and translation
│   ├── gnoi-targets/           # Lightweight gNOI server stubs for physical switches
│   ├── netconf-servers/        # NETCONF server stubs for standardized switch management
│   └── switch-drivers/         # Vendor API scripts
├── inventory/                  # Quantum device target declarations & auto-registration
│   ├── devices/                # YAML definition files for simulators and switches
│   └── register-devices.sh     # Registration runner targeting onos-topo
├── orchestration/              # Open Source MANO (OSM) integration
│   ├── osm-packages/           # Network Service (NS) and CNF descriptors
│   └── yang-models/            # Standardized YANG models for orchestration
├── sdn-controller/             # µONOS deployment and custom microservices
│   ├── apps/                   # Custom µONOS apps for optical/quantum circuit pathing
│   ├── northbound-interfaces/  # gNMI streaming telemetry and RESTCONF endpoints
│   └── southbound-plugins/     # gNOI, gRPC, and NETCONF adapter implementations
├── scripts/                    # Developer utility scripts (setup, dummy traffic)
├── tests/                      # Validation and benchmarking
│   ├── e2e-path-provisioning/  # End-to-end tests for Port A to Port B mapping
│   └── latency-benchmarks/     # Control-plane to data-plane sub-millisecond tests
├── workloads/                  # 5G/6G containerized network functions
│   └── open5gs/                # Helm charts/Kustomize files for Open5GS pods
└── bootstrap-quantum-switching-sdn.sh
└── uninstall-bootstrap-quantum-switching-sdn.sh
```

# Quantum switching SDN Architecture

An ultra-low latency, pure circuit-switched Software Defined Networking (SDN) architecture designed for quantum data planes. 

Because packet inspection cannot be performed on a single photon without destroying its quantum state, traditional header-parsing pipelines (like P4) are unusable. This architecture relies on a **microONOS (µONOS)** control plane paired with **gNOI over gRPC** and **NETCONF** to bypass heavy datastore commits and XML parsing, achieving the sub-millisecond execution speeds required for dynamic quantum path provisioning.

Designed for deployment on the **6G-OpenLab** infrastructure.

---

## Device Inventory & Topology Registration

The architecture decouples device management from the controller deployment pipeline. Network nodes — both virtual simulators and physical switches — are declared as YAML manifests under `inventory/devices/`, and a single registration script pushes them into the µONOS topology service.

**Concept**

- **Template + rendered file.** The tracked source for each device is `inventory/devices/<node-id>.yaml.template`. On every bootstrap run, `bootstrap-quantum-switching-sdn.sh` renders it to `inventory/devices/<node-id>.yaml`, substituting `{{QUANTUM_NODE_IP}}` with the value written to `~/.quantum-sdn/config.env`. The rendered `.yaml` is listed in `.gitignore` and must never be edited by hand — it is overwritten on the next bootstrap.
- **Automated provisioning.** `./inventory/register-devices.sh` reads the rendered YAML, sets the `onos.topo.Configurable` and `onos.topo.TLSOptions` aspects on the corresponding entity, and pushes the address into `onos-topo`. `onos-config` then opens a southbound gNMI channel to that address using its built-in client — no plugin change is required.
- **Single source of truth for the address.** The physical node address lives in `~/.quantum-sdn/config.env` (written once by the bootstrap) and in the rendered YAML. Editing the tracked template's address has no effect on a deployment; edit the config file or delete it and re-run the bootstrap to be re-prompted.

**Adding a new quantum device**

1. Create the template inside `inventory/devices/` (e.g. `inventory/devices/quantum-node-2.yaml.template`):

   ```yaml
   id: "quantum-node-2"
   kind_id: "controller-quantum-switching"
   display_name: "Physical BeagleBone Quantum Switch 2"
   address: "{{QUANTUM_NODE_IP}}:50051"
   kind: "controller-quantum-switching"
   version: "1.0.0"
   role: "quantum-switch"

   protocols:
     - name: "gnmi"
       port: 50051
     - name: "gnoi"
       port: 50051
     - name: "netconf"
       port: 8300

   aspects:
     onos.topo.Configurable:
       address: "{{QUANTUM_NODE_IP}}:50051"
       type: "controller-quantum-switching"
       version: "1.0.0"

     onos.topo.TLSOptions:
       plain: true
       insecure: true
   ```

2. Execute the registration runner:
```bash
./inventory/register-devices.sh
```

3. Verify Registration:
   Query `onos-topo` directly to confirm the device is present with the correct address:

   ```bash
   kubectl -n micro-onos exec deployment/onos-cli -- \
     onos topo get entity quantum-node-1 -v \
       --service-address onos-topo:5150 \
       --tls-cert-path /etc/ssl/certs/client1.crt \
       --tls-key-path  /etc/ssl/certs/client1.key
   ```

## Quickstart: Environment Bootstrap

To quickly set up the repository structure and install all necessary cloud-native dependencies (Docker, Kubernetes/K3s, Helm, Protoc, µONOS, Open5GS, and optionally OSM), use the provided bootstrap script.

**1. Clone the repository and navigate into it:**
```bash
git clone https://github.com/marcjofreProf/QuantumSwitchingSDNarchitecture.git
cd QuantumSwitchingSDNarchitecture
sudo chmod +x ./bootstrap-quantum-switching-sdn.sh
./bootstrap-quantum-switching-sdn.sh
```

If the centralized server lacks the RAM/CPU to run a full Kubernetes cluster and µONOS, it can bypass the SDN controller layer for testing or lightweight deployments.

## Recovery after abrupt stop:

To recover the different elements after and abrupt stop and re-start:

```bash
NS=micro-onos; STS=onos-umbrella-consensus
DEPS="onos-topo onos-config onos-umbrella-device-provisioner"
sudo -v
while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &

# 1. Scale down to 0 (only wait for the pods we stopped)
kubectl scale deployment -n $NS $DEPS --replicas=0
kubectl scale statefulset -n $NS $STS --replicas=0
while kubectl get pods -n $NS --no-headers | grep -qE "^($STS|${DEPS// /|})-"; do sleep 2; done

# 2. NEW: delete the Raft bookkeeping objects (they keep old leaders/terms/snapshots
#    and are NOT removed by deleting the PVCs). The raft-controller recreates them.
for kind in raftreplicas.raft.atomix.io raftpartitions.raft.atomix.io; do
  for obj in $(kubectl get $kind -n $NS -o name); do
    kubectl patch -n $NS $obj -p '{"metadata":{"finalizers":null}}' --type=merge >/dev/null 2>&1 || true
  done
  kubectl delete $kind -n $NS --all --timeout=120s
done

# 3. Delete PVCs, PVs and the exact directories behind them
for pvc in $(kubectl get pvc -n $NS -o name | grep consensus); do
  pv=$(kubectl get -n $NS $pvc -o jsonpath='{.spec.volumeName}')
  dir=$(kubectl get pv $pv -o jsonpath='{.spec.hostPath.path}{.spec.local.path}')
  kubectl patch -n $NS $pvc -p '{"metadata":{"finalizers":null}}' --type=merge 2>/dev/null || true
  kubectl delete -n $NS $pvc --timeout=120s 2>/dev/null || true
  kubectl delete pv $pv --ignore-not-found --timeout=120s 2>/dev/null || true
  [ -n "$dir" ] && sudo rm -rf --one-file-system "$dir"
done

# 4. Restart the Atomix controllers so nothing is cached
ATOMIX=$(kubectl get deploy -n kube-system -o name | grep -i atomix)
kubectl rollout restart -n kube-system $ATOMIX
for d in $ATOMIX; do kubectl rollout status -n kube-system $d --timeout=180s; done

# 5. Consensus back to 3, then wait until every partition is recreated and Ready
kubectl scale statefulset -n $NS $STS --replicas=3
for i in 0 1 2; do
  until kubectl get pod -n $NS $STS-$i >/dev/null 2>&1; do sleep 2; done
  kubectl wait -n $NS --for=condition=Ready pod/$STS-$i --timeout=600s
done
for i in $(seq 1 120); do
  total=$(kubectl get raftpartitions -n $NS --no-headers 2>/dev/null | wc -l)
  ready=$(kubectl get raftpartitions -n $NS --no-headers 2>/dev/null | grep -c ' Ready$')
  echo "Raft partitions Ready: $ready/$total"
  [ "$total" -ge 16 ] && [ "$ready" -eq "$total" ] && break
  sleep 5
done
# 5b. Rebuild the DataStores so they list the NEW partition IDs
#     (they are owned by the RaftStores and are not updated on their own)
kubectl delete datastore -n $NS --all --timeout=60s
until [ "$(kubectl get datastore -n $NS --no-headers 2>/dev/null | wc -l)" -ge 3 ]; do sleep 3; done
kubectl get datastore -n $NS onos-topo-consensus -o jsonpath='{range .spec.config.partitions[*]}{.partitionId} {end}{"\n"}'
sleep 30

# 6. Scale dependents back up
kubectl scale deployment -n $NS onos-topo --replicas=1
kubectl scale deployment -n $NS onos-config --replicas=1
kubectl scale deployment -n $NS onos-umbrella-device-provisioner --replicas=1
for dep in $DEPS; do
  kubectl rollout status deployment/$dep -n $NS --timeout=480s || echo "WARN: $dep did not become Ready in 480s"
done

# 7. Re-register devices only if onos-config is up; otherwise show why not
if kubectl rollout status deployment/onos-config -n $NS --timeout=5s >/dev/null 2>&1; then
  kubectl rollout restart deploy -n $NS onos-umbrella-topo-discovery onos-cli restconf-gateway sdn-adapter
  ./inventory/register-devices.sh
else
  kubectl get pods -n $NS -o json | jq -r '.items[] | .metadata.name as $p
    | .status.containerStatuses[] | select(.ready==false)
    | "\($p)  \(.name)  restarts=\(.restartCount)  last=\(.lastState.terminated.reason // "-")"'
fi
kubectl get pods -n $NS -w
```

## Hardware Debugging Tools

In the full architecture, a central SDN Controller (like µONOS) will manage the network topology and send commands to the switches automatically. 

However, during initial deployment or hardware troubleshooting, you can bypass the SDN controller and issue gRPC commands directly to individual hardware nodes using the provided developer scripts.

**Note:** Ensure you have run the bootstrap script first, as it compiles the necessary gRPC stubs from the `proto/` directory.

### Manual Node Control
Use the CLI client to test individual connections to a node using its IP address.

```bash
## Check gNOI
# Check if the hardware node is connected or disconnected
python3 ./hardware-agents/switch-drivers/gnoi-switching-client.py <NODE_IP> status

# Force the physical switch to connect (cross-connect)
python3 ./hardware-agents/switch-drivers/gnoi-switching-client.py <NODE_IP> connect

# Force the physical switch to disconnect
python3 ./hardware-agents/switch-drivers/gnoi-switching-client.py <NODE_IP> disconnect

## Check gNMI
# Check if the hardware node is connected or disconnected
python3 ./hardware-agents/switch-drivers/gnmi-switching-client.py <NODE_IP> status

# Force the physical switch to connect (cross-connect)
python3 ./hardware-agents/switch-drivers/gnmi-switching-client.py <NODE_IP> connect

# Force the physical switch to disconnect
python3 ./hardware-agents/switch-drivers/gnmi-switching-client.py <NODE_IP> disconnect

## Check NETCONF
# Check if the hardware node is connected or disconnected
python3 ./hardware-agents/switch-drivers/netconf-switching-client.py <NODE_IP> status

# Force the physical switch to connect (cross-connect)
python3 ./hardware-agents/switch-drivers/netconf-switching-client.py <NODE_IP> connect

# Force the physical switch to disconnect
python3 ./hardware-agents/switch-drivers/netconf-switching-client.py <NODE_IP> disconnect
```

## Northbound Interface Tests
These end-to-end tests verify service provisioning across the SDN controller northbound interfaces:
 - test-gnmi-northbound.sh: Validates direct gNMI/gRPC operations (Capabilities, Set, Get) against onos-config: ./tests/e2e-path-provisioning/test-gnmi-northbound.sh
 - test-restconf-northbound.py: Validates HTTP RESTCONF operations (POST, GET) against restconf-gateway: /opt/sdn-venv/bin/python3 ./tests/e2e-path-provisioning/test-restconf-northbound.py

## Environment Teardown & Cleanup

To remove installed binaries, purge the Python virtual environment and compiled stubs, delete Helm repositories, and reset the workspace to a clean Git state, run the provided teardown script:

```bash
sudo chmod +x uninstall-bootstrap-quantum-switching-sdn.sh
./uninstall-bootstrap-quantum-switching-sdn.sh
```

## Lessons-Learned
# µONOS gNMI Access

## Northbound gNMI (onos-config:5150)

The northbound API is the entry point for operators and management tools. It is served by `onos-config` and is used for `Get`, `Set`, `Subscribe`,
and `Capabilities` requests against the whole µONOS deployment.

- Protocol: gRPC over mTLS
- Client identity: `client1.crt` + `client1.key` (ONF-signed, shipped in   the `onos-cli` pod at `/etc/ssl/certs/`)
- Server-side CA: `tls.cacrt` (the CA certificate generated by `bootstrap-quantum-switching-sdn.sh`)
- Server certificate: signed by `ca.opennetworking.org`, with SANs covering `onos-config`, `onos-config.opennetworking.org`, `onos-config.micro-onos.svc`, `onos-config.micro-onos.svc.cluster.local`, `localhost`, and `127.0.0.1`
- Hostname verification: works normally. The native Python gRPC clients (`gnmi_daemon.py` used by the benchmark, and the RESTCONF gateway) verify the server against `tls.cacrt` with full chain validation.
- `gnmic --skip-verify`: required only for the `gnmic` CLI, which does not handle the current cert layout cleanly. The production code paths do not use `gnmic`.

The three files inside the `onos-config` pod (`/etc/onos/certs/tls.crt`, `tls.key`, `tls.cacrt`) form a complete, self-consistent set: the CA plus a server certificate signed by it. The two files inside the `onos-cli` pod (`/etc/ssl/certs/client1.crt`, `client1.key`) are the **client's** credential set, signed by the same CA. Don't mix them.

# Example (from an operator terminal to the controller)

    gnmic -a <onos-config-LB-IP>:5150 \
      --tls-cert /etc/onos/certs/client1.crt \
      --tls-key  /etc/onos/certs/client1.key \
      --skip-verify \
      capabilities

`--skip-verify` is a workaround for the `gnmic` CLI, not a property of the certificates. The production Python gRPC clients verify the chain against `tls.cacrt` and succeed.

## Southbound gNMI (device targets, e.g. quantum-node-1)

The southbound direction connects `onos-config` to each managed device. In this direction `onos-config` is the **client** and the device is the
**server**. The connection parameters are not stored in cert files on disk — they live in the topology entity's aspects, so `onos-config` can
read them from `onos-topo` at any time.

- Protocol: gRPC, **plaintext** (no TLS) for the current BeagleBone and the in-cluster `devicesim` simulator
- Server endpoint: whatever address is written in the `onos.topo.Configurable` aspect (e.g. `10.0.0.254:50051` for the BeagleBone, `localhost:10161` for the in-cluster simulator)
- Client credentials: **none** — these targets do not require mTLS
- CA: **none** — plaintext, so there is nothing to verify

The connection is described by two aspects on the topology entity:

    onos.topo.Configurable={"address":"<ip>:<port>","type":"<type>","version":"<ver>"}
    onos.topo.TLSOptions={"plain":true,"insecure":true}

`plain: true` tells `onos-config` to speak plaintext gRPC to that target.
`insecure: true` is redundant alongside `plain: true` but harmless, and matches what the ONF Helm charts emit by default. 

# Example (probe the BeagleBone's own gNMI server directly)

    gnmic -a 10.0.0.254:50051 \
      --insecure \
      capabilities

`gnmic --insecure` means **plaintext gRPC** — no TLS handshake at all. Do not pass `--tls-cert`, `--tls-key`, or `--tls-ca` to a plaintext
endpoint: doing so triggers a TLS handshake the server didn't ask for, and you will see "error reading server preface: EOF".

# Example (probe the same device through onos-config)

    gnmic -a <onos-config-LB-IP>:5150 \
      --tls-cert /etc/onos/certs/client1.crt \
      --tls-key  /etc/onos/certs/client1.key \
      --skip-verify \
      get \
      --path "/switching/state"

Here the northbound hop is mTLS, and `onos-config` re-emits the request southbound to the BeagleBone using the address in `onos.topo.Configurable`.

## Making `Set` operations succeed

`onos-config` validates every write against the **model plugin** registered for the target's `type` field. If the plugin does not define a
YANG path as writable, the `Set` will not be applied — regardless of how correct the transport is.

The current deployment has two distinct targets:

- **`devicesim-1`** uses the built-in `devicesim` model plugin. It exercises the µONOS control loop in memory and is useful for CI and
  regression tests. It does **not** push config to a real device.

- **`quantum-node-1`** is bound to the **custom `controller-quantum-switching` model plugin** built from the BeagleBone's YANG schema (see
  `orchestration/yang-models/controller-quantum-switching.yang`). Writes to paths the YANG model marks as `config true` (e.g.
  `/switching/state`) are validated against the custom schema and pushed to the BeagleBone at `10.0.0.254:50051` over plaintext gNMI.

The custom model plugin is built and loaded automatically by `inventory/register-devices.sh` (Phase 1 and Phase 2). No manual steps are
required.

### Custom model plugin workflow (for reference)

If you need to change the schema, the end-to-end loop is:

1. Edit `orchestration/yang-models/controller-quantum-switching.yang`.
2. Run `./inventory/register-devices.sh`.
   The script rebuilds the plugin image, imports it into K3s, and `helm upgrade`s `onos-config` with the new sidecar.
3. Verify with:
   ```
   kubectl exec -n micro-onos deploy/onos-cli -- onos config get plugins
   ```
   You should see `controller-quantum-switching-1.0.0  Loaded`.

### Writable paths

The set of writable paths depends on which model plugin is loaded:

- With **`devicesim`**, a small, fixed subset of OpenConfig paths is writable.
- With the **`controller-quantum-switching`** plugin, every leaf marked `config true` in the custom YANG model is writable through
  `onos-config`.

For more information on building a custom model plugin, see `sdn-controller/northbound-interfaces/model-plugin`.

## Rate patterns

A rate pattern is the list of configurations of the optical switch with their holding times, and the time at which the pattern starts. The controller accepts it by RESTCONF (port 8181, resource `rate-pattern-service`) or gNMI, and sends it to the node by gNMI, gNOI or NETCONF.

| Northbound | Southbound | Path in the controller |
|---|---|---|
| RESTCONF | gNOI, NETCONF | gateway:8181, sdn-adapter |
| RESTCONF | gNMI | gateway:8181, onos-config |
| gNMI | gNOI, NETCONF | gateway:9339, sdn-adapter |
| gNMI | gNMI | onos-config:5150 |

In gNMI, the leaf is `/switching/rate-pattern`, with the text `configuration:holding_us,...@start_time_ns`, and `none` stops the pattern. On port 9339, `prefix.origin` selects the southbound protocol (`gnoi` or `netconf`). This port must be open between the terminal and the controller, and it does not use TLS.

The answers include the reception and reply times of the controller and the node, except with southbound gNMI, because `onos-config` answers before the node applies the change.

## Extensions 101 and 102

`onos-config` reads `onos-topo` **once at startup** and does not automatically pick up entities added later. When a target is added to
`onos-topo` after that read, the first `Set` request for that target must carry two gNMI extensions:

- **101** — the target's model plugin **version** (e.g. `"1.0.0"`)
- **102** — the target's model plugin **type** (e.g. `"controller-quantum-switching"`)

With these extensions present, `onos-config` loads the corresponding model plugin on the fly and stores the configuration internally,
applying it to the device when it becomes reachable. `gnmic` does not expose `--ext` on its command line, so the helper script
`inventory/gnmi_set_with_ext.py` is used to construct the `SetRequest` with both extensions embedded. See `inventory/register-devices.sh` for
the full invocation.
