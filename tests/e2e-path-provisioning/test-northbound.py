#!/usr/bin/env python3
"""Connects and disconnects the node by the six protocol paths of the controller.

Usage: ./tests/e2e-path-provisioning/test-northbound.py

Run it in the controller. RESTCONF (TCP 8181) and gNMI (TCP 5150) are the
northbound protocols, and the target selects the southbound one. In each path
the state is read in the node after each change. The addresses are read from
~/.quantum-sdn/config.env, and the switch ends disconnected.
"""
import json
import os
import sys
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
VENV_PYTHON = os.path.join(ROOT, ".venv", "bin", "python")
if os.path.exists(VENV_PYTHON) and sys.executable != VENV_PYTHON:
    os.execv(VENV_PYTHON, [VENV_PYTHON] + sys.argv)

sys.path.insert(0, os.path.join(ROOT, "proto"))
import grpc
import gnmi_pb2
import gnmi_pb2_grpc

MODULE = "example-quantum-switching-terminal-service:"
CERTS = "/etc/onos/certs/"
SUFFIX = {"gNMI": "", "gNOI": "-gnoi", "NETCONF": "-netconf"}

config = {"CONTROLLER_HOST": "172.21.2.23", "QUANTUM_NODE_ID": "quantum-node-1"}
with open(os.path.expanduser("~/.quantum-sdn/config.env")) as f:
    config.update(line.strip().split("=", 1) for line in f if "=" in line and line[0] != "#")
HOST, NODE = config["CONTROLLER_HOST"], config["QUANTUM_NODE_ID"]


def read(name):
    with open(CERTS + name, "rb") as f:
        return f.read()


def restconf(sb, state=None):
    """Sets the state, if given, and returns the state of the node."""
    url = "http://%s:8181/restconf/data/%squantum-services/cross-connect-service?target-node=%s" % (
        HOST, MODULE, NODE)
    body = None
    if state:
        body = json.dumps({"service-id": "test", "target-node": NODE, "admin-state": state}).encode()
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data=body, headers={
                "Content-Type": "application/json", "X-Southbound-Target": sb}), timeout=20) as r:
            reply = json.loads(r.read())
    except urllib.error.HTTPError as e:
        raise RuntimeError("HTTP %d: %s" % (e.code, e.read().decode()))
    if state:
        return restconf(sb)
    return reply[MODULE + "cross-connect-service"][0]["admin-state"]


def gnmi(sb, state):
    target = NODE + SUFFIX[sb]

    def path(leaf):
        return gnmi_pb2.Path(target=target, elem=[gnmi_pb2.PathElem(name="switching"),
                                                  gnmi_pb2.PathElem(name=leaf)])

    request = gnmi_pb2.SetRequest(prefix=gnmi_pb2.Path(target=target), update=[
        gnmi_pb2.Update(path=path(leaf), val=gnmi_pb2.TypedValue(string_val=value))
        for leaf, value in (("state", state.lower()), ("rate-pattern", "none"))])
    extension = request.extension.add().registered_ext  # Synchronous transaction
    extension.id, extension.msg = 111, b"\x08\x01"
    stub.Set(request, timeout=20)
    reply = stub.Get(gnmi_pb2.GetRequest(
        prefix=gnmi_pb2.Path(target=target), path=[path("state")],
        type=gnmi_pb2.GetRequest.STATE, encoding=gnmi_pb2.JSON_IETF), timeout=20)
    return reply.notification[0].update[0].val.string_val.upper()


stub = gnmi_pb2_grpc.gNMIStub(grpc.secure_channel(
    HOST + ":5150",
    grpc.ssl_channel_credentials(read("tls.cacrt"), read("client1.key"), read("client1.crt")),
    options=[("grpc.ssl_target_name_override", "onos-config.opennetworking.org")]))
failed = 0
for nb, function in (("RESTCONF", restconf), ("gNMI", gnmi)):
    for sb in SUFFIX:
        try:
            states = [function(sb, state) for state in ("ENABLED", "DISABLED")]
            ok, detail = states == ["ENABLED", "DISABLED"], "read in the node: " + ", ".join(states)
        except Exception as e:
            ok, detail = False, str(e).split("\n")[0]
            if isinstance(e, grpc.RpcError):
                detail = "%s: %s" % (e.code().name, e.details())
        failed += not ok
        print("[%s] %s -> %s: %s" % ("OK" if ok else "FAILED", nb, sb, detail))
sys.exit(1 if failed else 0)
