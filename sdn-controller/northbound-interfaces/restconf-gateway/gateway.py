"""
RESTCONF northbound interface of the controller.

Every request becomes a gNMI request to onos-config, whatever the southbound
protocol. The southbound protocol only selects the target of onos-topo:

    gNMI     <node>             gNMI server of the node
    gNOI     <node>-gnoi        sdn-adapter, which uses gNOI with the node
    NETCONF  <node>-netconf     sdn-adapter, which uses NETCONF with the node

The protocol is given in the header X-Southbound-Target or in the parameter sb.
The writes are synchronous: onos-config answers after the node has applied the
change, or with the error of the node. The reads come from the node.
"""
import json
import os
import sys
import threading
import time

import grpc
from flask import Flask, jsonify, request
from werkzeug.serving import WSGIRequestHandler

# gNMI stubs are compiled into /app at image build time.
sys.path.insert(0, "/app")
import gnmi_pb2
import gnmi_pb2_grpc

app = Flask(__name__)

GNMI_TARGET = os.getenv("GNMI_TARGET", "onos-config.micro-onos.svc.cluster.local:5150")
TLS_CA = os.getenv("TLS_CA", "/etc/onos/certs/tls.cacrt")
TLS_CERT = os.getenv("TLS_CERT", "/etc/onos/certs/tls.crt")
TLS_KEY = os.getenv("TLS_KEY", "/etc/onos/certs/tls.key")
GNMI_TIMEOUT = float(os.getenv("GNMI_TIMEOUT", "15"))
NODE_ID = os.getenv("QUANTUM_NODE_ID", "quantum-node-1")
NODE_IP = os.getenv("QUANTUM_NODE_IP", "172.21.128.254")

MODULE = "example-quantum-switching-terminal-service:"
SERVICES = "/restconf/data/" + MODULE + "quantum-services"
SUFFIX = {"GNMI": "", "GNOI": "-gnoi", "NETCONF": "-netconf"}

# Extension 111 of onos-config: TransactionStrategy{synchronicity: SYNCHRONOUS}
SYNCHRONOUS = (111, b"\x08\x01")


# ---------------------------------------------------------------------------
# gNMI client of onos-config, with one channel for the life of the process
# ---------------------------------------------------------------------------
_stub = None
_stub_lock = threading.Lock()


def _read(path):
    with open(path, "rb") as f:
        return f.read()


def _get_stub():
    global _stub
    with _stub_lock:
        if _stub is None:
            credentials = grpc.ssl_channel_credentials(_read(TLS_CA), _read(TLS_KEY), _read(TLS_CERT))
            _stub = gnmi_pb2_grpc.gNMIStub(grpc.secure_channel(GNMI_TARGET, credentials))
        return _stub


def _path(leaf, target):
    return gnmi_pb2.Path(target=target, elem=[gnmi_pb2.PathElem(name="switching"),
                                              gnmi_pb2.PathElem(name=leaf)])


def set_switch(target, state, pattern):
    """Both leaves go in one transaction, so that the stored intent is consistent."""
    req = gnmi_pb2.SetRequest(prefix=gnmi_pb2.Path(target=target), update=[
        gnmi_pb2.Update(path=_path(leaf, target), val=gnmi_pb2.TypedValue(string_val=value))
        for leaf, value in (("state", state), ("rate-pattern", pattern))])
    extension = req.extension.add().registered_ext
    extension.id, extension.msg = SYNCHRONOUS
    _get_stub().Set(req, timeout=GNMI_TIMEOUT, wait_for_ready=True)


def get_switch(target, *leaves):
    """Reads the node. type=STATE avoids the copy stored in onos-config."""
    reply = _get_stub().Get(gnmi_pb2.GetRequest(
        prefix=gnmi_pb2.Path(target=target), path=[_path(leaf, target) for leaf in leaves],
        type=gnmi_pb2.GetRequest.STATE, encoding=gnmi_pb2.JSON_IETF),
        timeout=GNMI_TIMEOUT, wait_for_ready=True)
    values = [u.val for n in reply.notification for u in n.update]
    return [json.loads(v.json_ietf_val) if v.json_ietf_val else v.string_val for v in values]


# ---------------------------------------------------------------------------
# Requests
# ---------------------------------------------------------------------------
class BadRequest(Exception):
    pass


def _body(resource):
    """Payload, as an object, or as a list under its (qualified) name."""
    data = request.get_json(silent=True) or {}
    for key in (MODULE + resource, resource):
        if isinstance(data, dict) and key in data:
            data = data[key]
    if isinstance(data, list):
        data = data[0] if data else {}
    if not isinstance(data, dict):
        raise BadRequest("the payload must be an object")
    return data


def _node(data):
    """Node of the payload, which may carry its id, its address or both."""
    node = data.get("target-node") or data.get("target-node-ip") or NODE_ID
    return NODE_ID if node == NODE_IP else node


def _protocol(default="gNMI"):
    sb = request.headers.get("X-Southbound-Target") or request.args.get("sb") or default
    if sb.upper() not in SUFFIX:
        raise BadRequest("unknown southbound protocol '%s'" % sb)
    return sb


@app.errorhandler(BadRequest)
def _bad_request(e):
    return jsonify(status="ERROR", message=str(e)), 400


@app.errorhandler(grpc.RpcError)
def _onos_error(e):
    return jsonify(status="ERROR", message="%s: %s" % (e.code().name, e.details())), 502


@app.route("/healthz", methods=["GET"])
def healthz():
    return jsonify(status="ok")


# -- Cross-connect ----------------------------------------------------------
# The attributes of the service (ids and ports) are kept here, one service per
# node. The state always comes from the node.
services = {}


@app.route(SERVICES + "/cross-connect-service", methods=["POST", "PUT"])
def set_cross_connect():
    data, sb = _body("cross-connect-service"), _protocol()
    node = _node(data)
    state = data.get("admin-state", "ENABLED")
    if state not in ("ENABLED", "DISABLED"):
        raise BadRequest("admin-state must be ENABLED or DISABLED")
    set_switch(node + SUFFIX[sb.upper()], state.lower(), "none")
    services[node] = (data, sb)
    return jsonify(status="SUCCESS", service=data, sb=sb), 201


@app.route(SERVICES + "/cross-connect-service", methods=["GET"])
def get_cross_connect():
    node = _node(request.args)
    if node not in services:
        return jsonify(status="ERROR", message="no service in " + node), 404
    data, sb = services[node]
    state, = get_switch(node + SUFFIX[_protocol(sb).upper()], "state")
    return jsonify({MODULE + "cross-connect-service": [dict(data, **{"admin-state": state.upper()})]})


@app.route(SERVICES + "/cross-connect-service", methods=["DELETE"])
def delete_cross_connect():
    node = _node(dict(request.args, **_body("cross-connect-service")))
    sb = _protocol(services.get(node, (None, "gNMI"))[1])
    set_switch(node + SUFFIX[sb.upper()], "disabled", "none")
    services.pop(node, None)
    return jsonify(status="DELETED", sb=sb)


# -- Rate pattern -----------------------------------------------------------
@app.route(SERVICES + "/rate-pattern-service", methods=["POST", "PUT", "DELETE"])
def set_rate_pattern():
    received = time.time_ns()
    data, sb = _body("rate-pattern-service"), _protocol()
    state, text = "disabled", "none"
    if request.method != "DELETE":
        try:
            text = "%s@%d" % (",".join("%d:%.3f" % (int(s["configuration"]), int(s["holding-ns"]) / 1000)
                                       for s in data["slot"]), int(data.get("start-time-ns", 0)))
        except (KeyError, TypeError, ValueError) as e:
            raise BadRequest("bad payload: %r" % e)
        state = "enabled"
    set_switch(_node(data) + SUFFIX[sb.upper()], state, text)
    return jsonify(status="SUCCESS", sb=sb, message="Rate pattern applied in the node",
                   controller_received_time_ns=received,
                   controller_replied_time_ns=time.time_ns()), 200 if text == "none" else 201


@app.route(SERVICES + "/rate-pattern-service", methods=["GET"])
def get_rate_pattern():
    """Pattern and status of the node, with the times of the node."""
    node, sb = _node(request.args), _protocol()
    text, status = get_switch(node + SUFFIX[sb.upper()], "rate-pattern", "rate-pattern-status")
    return jsonify({MODULE + "rate-pattern-service": {
        "target-node": node, "rate-pattern": text, "rate-pattern-status": status}})


if __name__ == "__main__":
    # Persistent HTTP connections, without the wait of Nagle's algorithm
    WSGIRequestHandler.protocol_version = "HTTP/1.1"
    WSGIRequestHandler.disable_nagle_algorithm = True
    app.run(host="0.0.0.0", port=8181, threaded=True)
