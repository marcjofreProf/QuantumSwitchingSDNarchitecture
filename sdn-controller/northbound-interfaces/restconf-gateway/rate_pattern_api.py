"""Northbound interfaces for rate patterns: RESTCONF and gNMI.

Both accept the southbound protocol as a parameter (gNMI, gNOI or NETCONF) and
return the reception and reply times of the controller and of the node, in ns
since 1970 (UTC). A node behind gNMI does not return its times, because
onos-config applies the change after it has answered.
"""
import json
import time
from concurrent import futures

import gnmi_pb2
import gnmi_pb2_grpc
import grpc
from flask import jsonify, request

RESOURCE = ("/restconf/data/example-quantum-switching-terminal-service:"
            "quantum-services/rate-pattern-service")
GNMI_PORT = 9339


def parse_text(text):
    """"configuration:holding_us,...@start_time_ns" -> slots, start time."""
    if text == "none":
        return [], 0
    body, _, start = text.partition("@")
    slots = []
    for slot in body.split(","):
        configuration, holding_us = slot.split(":")
        slots.append([int(configuration), round(float(holding_us) * 1000)])
    return slots, int(start or 0)


def format_text(slots, start):
    if not slots:
        return "none"
    return "%s@%d" % (",".join("%d:%.3f" % (c, h / 1000) for c, h in slots), start)


def init(app, gw):
    """gw: the gateway module namespace, for its southbound helpers."""

    def push(sb, data, slots, start, sent):
        """Returns (success, dictionary with message and times)."""
        received = time.time_ns()
        sb = (sb or "gNMI").upper()
        out = {}
        if sb in ("GNOI", "NETCONF"):
            body = {"host": gw["_resolve_adapter_host"](data), "slots": slots,
                    "start_time_ns": start, "sent_time_ns": sent}
            if sb == "NETCONF":
                body.update(port=gw["NETCONF_PORT"], user=gw["NETCONF_USER"],
                            password=gw["NETCONF_PASS"])
            else:
                body["port"] = gw["GNOI_PORT"]
            ok, details = gw["_adapter_post"]("/%s/rate-pattern" % sb.lower(), body)
            if ok:
                reply = json.loads(details)
                ok = reply.pop("ok")
                out.update(reply)
            else:
                out["message"] = details
        elif sb == "GNMI":
            # onos-config ignores a value equal to the stored one. Without a
            # start time, the sending time makes the value unique, and the node
            # reads a time in the past as "start of the next period".
            text = format_text(slots, start or sent or received)
            try:
                gw["_gnmi_set_with_retry"](gw["_resolve_target"](data),
                                           ["switching", "rate-pattern"], string_val=text)
                ok, out["message"] = True, "Rate pattern stored in onos-config"
            except grpc.RpcError as e:
                ok, out["message"] = False, "gNMI Set failed (%s): %s" % (e.code().name, e.details())
        else:
            ok, out["message"] = False, "unknown southbound protocol '%s'" % sb
        out["controller_received_time_ns"] = received
        out["controller_replied_time_ns"] = time.time_ns()
        return ok, out

    # -- RESTCONF -----------------------------------------------------------
    store = {}

    @app.route(RESOURCE, methods=["POST", "PUT", "DELETE"])
    def set_rate_pattern():
        data = request.get_json(silent=True) or {}
        sb = request.headers.get("X-Southbound-Target") or request.args.get("sb", "gNMI")
        try:
            slots = ([] if request.method == "DELETE" else
                     [[int(s["configuration"]), int(s["holding-ns"])] for s in data["slot"]])
            start, sent = int(data.get("start-time-ns", 0)), int(data.get("sent-time-ns", 0))
        except (KeyError, TypeError, ValueError) as e:
            return jsonify({"status": "ERROR", "message": "bad payload: %r" % e}), 400
        ok, out = push(sb, data, slots, start, sent)
        if ok:
            store["active"] = data if slots else None
        out.update(status="SUCCESS" if ok else "ERROR", sb=sb)
        return jsonify(out), (201 if ok else 502)

    @app.route(RESOURCE, methods=["GET"])
    def get_rate_pattern():
        active = store.get("active")
        return jsonify({"example-quantum-switching-terminal-service:rate-pattern-service":
                        [active] if active else []}), 200

    # -- gNMI ---------------------------------------------------------------
    class Servicer(gnmi_pb2_grpc.gNMIServicer):
        """prefix.target = node, prefix.origin = southbound protocol."""

        def Capabilities(self, req, context):
            return gnmi_pb2.CapabilityResponse(
                supported_models=[gnmi_pb2.ModelData(
                    name="controller-quantum-switching", organization="Quantum SDN Project",
                    version="2026-12-31")],
                supported_encodings=[gnmi_pb2.Encoding.JSON_IETF], gNMI_version="0.9.0")

        def Get(self, req, context):
            """State of the switch, read in the node."""
            if len(req.path) != 1 or not req.path[0].elem or req.path[0].elem[-1].name != "state":
                context.abort(grpc.StatusCode.INVALID_ARGUMENT, "only /switching/state can be read")
            ok, value = gw["_dispatch_southbound_get"](
                (req.prefix.origin or "gNMI").upper(), {"target-node": req.prefix.target})
            if not ok:
                context.abort(grpc.StatusCode.FAILED_PRECONDITION, str(value))
            state = "enabled" if str(value).lower() in ("enabled", "true") else "disabled"
            return gnmi_pb2.GetResponse(notification=[gnmi_pb2.Notification(
                prefix=req.prefix, timestamp=time.time_ns(), update=[gnmi_pb2.Update(
                    path=req.path[0], val=gnmi_pb2.TypedValue(string_val=state))])])

        def Set(self, req, context):
            if len(req.update) != 1 or not req.update[0].path.elem:
                context.abort(grpc.StatusCode.INVALID_ARGUMENT, "exactly one update expected")
            update, sb = req.update[0], req.prefix.origin or "gNMI"
            data = {"target-node": req.prefix.target}
            leaf, value = update.path.elem[-1].name, update.val.string_val
            if leaf == "rate-pattern":
                sent = dict(context.invocation_metadata()).get("sent-time-ns", 0)
                try:
                    slots, start = parse_text(value)
                except ValueError as e:
                    context.abort(grpc.StatusCode.INVALID_ARGUMENT, str(e))
                ok, out = push(sb, data, slots, start, int(sent))
                context.set_trailing_metadata(tuple(
                    (k.replace("_", "-"), str(v)) for k, v in out.items() if k.endswith("_ns")))
                message = out["message"]
            elif leaf == "state" and value in ("enabled", "disabled"):
                ok, message = gw["dispatch_southbound_config"](
                    "SET" if value == "enabled" else "DELETE", data, sb)
            else:
                ok, message = False, "unknown leaf or value: %s = '%s'" % (leaf, value)
            if not ok:
                context.abort(grpc.StatusCode.FAILED_PRECONDITION, message)
            return gnmi_pb2.SetResponse(
                prefix=req.prefix, timestamp=time.time_ns(),
                response=[gnmi_pb2.UpdateResult(op=gnmi_pb2.UpdateResult.UPDATE,
                                                path=update.path)])

    server = grpc.server(futures.ThreadPoolExecutor(max_workers=4))
    gnmi_pb2_grpc.add_gNMIServicer_to_server(Servicer(), server)
    server.add_insecure_port("[::]:%d" % GNMI_PORT)
    server.start()
    return server
