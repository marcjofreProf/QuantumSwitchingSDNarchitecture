#!/usr/bin/env python3
"""
sdn-adapter: southbound plugin of onos-config for gNOI and NETCONF devices.

onos-config speaks only gNMI to its targets. This plugin gives one gNMI server
to each target whose device uses gNOI or NETCONF. In onos-topo the target is an
ordinary entity whose address is the port of the plugin. Therefore, the three
protocols share the model plugin, the store, the transactions and the
confirmation of onos-config.

    TARGETS = name=protocol,device_host:device_port,gnmi_port;...

Both protocols are treated in the same way:
  - The session with the device is opened at the start and kept open.
  - An idle session is checked every KEEPALIVE_INTERVAL seconds.
  - The gNMI server of a target listens only while its session is alive. Then,
    onos-config sees the state of the device, and it sends the stored
    configuration again after a reconnection, as with a gNMI device.
  - A request has the timeout DEVICE_TIMEOUT, and it is never repeated here,
    because onos-config repeats the requests that fail as UNAVAILABLE.
"""
import json
import logging
import os
import sys
import threading
import time
from concurrent import futures

import grpc
from lxml import etree
from ncclient import manager as nc_manager
from ncclient.transport import session as nc_session
from ncclient.xml_ import to_ele

# ncclient looks for messages to send every 100 ms by default, which would
# add a random wait of up to 100 ms to each request.
nc_session.TICK = 0.005

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gnmi_pb2
import gnmi_pb2_grpc
import quantum_gnoi_switching_pb2 as gnoi_pb2
import quantum_gnoi_switching_pb2_grpc as gnoi_grpc

TARGETS = os.environ.get("TARGETS", "")
KEEPALIVE_INTERVAL = float(os.environ.get("KEEPALIVE_INTERVAL", "10"))
RECONNECT_INTERVAL = float(os.environ.get("RECONNECT_INTERVAL", "2"))
DEVICE_TIMEOUT = float(os.environ.get("DEVICE_TIMEOUT", "5"))
NETCONF_USER = os.environ.get("NETCONF_USER", "sdn")
NETCONF_PASS = os.environ.get("NETCONF_PASS", "quantum")
NETCONF_NS = "urn:quantum:sdn:netconf-switch"
MODEL_VERSION = "2027-01-01"
STATUS_LEAVES = ("running", "start-time-ns", "changes", "mean-delay-ns", "max-delay-ns",
                 "missed", "received-time-ns", "replied-time-ns")

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
logging.getLogger("ncclient").setLevel(logging.WARNING)  # Logs every message otherwise
log = logging.getLogger("sdn-adapter")


class Rejected(Exception):
    """The device answered, but it did not accept the request."""


def parse_pattern(text):
    """"configuration:holding_us,...@start_time_ns" or none -> slots, start time."""
    if text == "none":
        return [], 0
    body, _, start = text.partition("@")
    slots = []
    for slot in body.split(","):
        configuration, holding_us = slot.split(":")
        slots.append((int(configuration), round(float(holding_us) * 1000)))
    return slots, int(start or 0)


# ---------------------------------------------------------------------------
# Devices. Any exception other than Rejected means that the session is lost.
# ---------------------------------------------------------------------------
class GnoiDevice:
    def __init__(self, host, port):
        self.address = "%s:%d" % (host, port)
        self.channel = None

    def open(self):
        self.channel = grpc.insecure_channel(self.address)
        grpc.channel_ready_future(self.channel).result(timeout=DEVICE_TIMEOUT)
        self.stub = gnoi_grpc.QuantumGnoiSwitchingServiceStub(self.channel)

    def close(self):
        if self.channel is not None:
            self.channel.close()

    def set_state(self, connected, keep_pattern):
        r = self.stub.SetCrossConnect(gnoi_pb2.CrossConnectRequest(
            state=connected, keep_pattern=keep_pattern), timeout=DEVICE_TIMEOUT)
        if not r.success:
            raise Rejected(r.message)

    def set_pattern(self, slots, start):
        request = gnoi_pb2.RatePatternRequest(start_time_ns=start, sent_time_ns=time.time_ns())
        for configuration, holding_ns in slots:
            request.slots.add(configuration=configuration, holding_ns=holding_ns)
        r = self.stub.SetRatePattern(request, timeout=DEVICE_TIMEOUT)
        if not r.success:
            raise Rejected(r.message)

    def get_state(self):
        return self.stub.GetCrossConnectStatus(
            gnoi_pb2.StatusRequest(), timeout=DEVICE_TIMEOUT).is_connected

    def get_pattern(self):
        r = self.stub.GetRatePatternStatus(gnoi_pb2.StatusRequest(), timeout=DEVICE_TIMEOUT)
        status = {k: getattr(r, k.replace("-", "_")) for k in STATUS_LEAVES}
        return r.pattern, {k: v if isinstance(v, bool) else str(v) for k, v in status.items()}


class NetconfDevice:
    def __init__(self, host, port):
        self.host, self.port = host, port
        self.manager = None

    def open(self):
        self.manager = nc_manager.connect(
            host=self.host, port=self.port, username=NETCONF_USER, password=NETCONF_PASS,
            hostkey_verify=False, allow_agent=False, look_for_keys=False,
            device_params={"name": "default"}, timeout=DEVICE_TIMEOUT)

    def close(self):
        if self.manager is not None:
            # Closes the transport without waiting for an answer of the device.
            self.manager._session.close()

    def _rpc(self, xml):
        root = etree.fromstring(str(self.manager.dispatch(to_ele(xml))).encode())
        if root.findtext("{*}success") != "true":
            raise Rejected(root.findtext("{*}message") or "no answer")

    def _get(self, leaves):
        reply = self.manager.get(filter=(
            "subtree", '<netconf-switch xmlns="%s">%s</netconf-switch>' % (NETCONF_NS, leaves)))
        return etree.fromstring(reply.xml.encode()).find(".//{%s}netconf-switch" % NETCONF_NS)

    def set_state(self, connected, keep_pattern):
        self._rpc('<set-netconf-switch xmlns="%s"><state>%s</state><keep-pattern>%s</keep-pattern>'
                  "</set-netconf-switch>" % (NETCONF_NS, str(connected).lower(),
                                             str(keep_pattern).lower()))

    def set_pattern(self, slots, start):
        self._rpc(
            '<set-rate-pattern xmlns="%s"><start-time-ns>%d</start-time-ns>'
            "<sent-time-ns>%d</sent-time-ns>%s</set-rate-pattern>" % (
                NETCONF_NS, start, time.time_ns(), "".join(
                    "<slot><configuration>%d</configuration><holding-ns>%d</holding-ns></slot>" % s
                    for s in slots)))

    def get_state(self):
        return self._get("<switch-state/>").findtext("{*}switch-state") == "true"

    def get_pattern(self):
        data = self._get("<rate-pattern/><rate-pattern-status/>")
        status = {k: data.findtext("{*}rate-pattern-status/{*}" + k) for k in STATUS_LEAVES}
        status["running"] = status["running"] == "true"
        return data.findtext("{*}rate-pattern"), status


DEVICES = {"gnoi": GnoiDevice, "netconf": NetconfDevice}


# ---------------------------------------------------------------------------
# gNMI server of a target
# ---------------------------------------------------------------------------
class Target(gnmi_pb2_grpc.gNMIServicer):
    def __init__(self, name, protocol, device, port):
        self.name, self.protocol, self.device, self.port = name, protocol, device, port
        self.lock = threading.Lock()  # One request at a time, for both protocols
        self.lost = threading.Event()
        self.last = 0

    def run(self):
        """Keeps the session open, and the server with it."""
        reported = None
        while True:
            try:
                self.device.open()
                self.device.get_state()
            except Exception as e:
                if str(e) != reported:
                    reported = str(e)
                    log.warning("%s: no %s session: %s %s", self.name, self.protocol,
                                type(e).__name__, e)
                self._close()
                time.sleep(RECONNECT_INTERVAL)
                continue
            reported = None
            self.lost.clear()
            self.last = time.monotonic()
            server = grpc.server(futures.ThreadPoolExecutor(max_workers=4))
            gnmi_pb2_grpc.add_gNMIServicer_to_server(self, server)
            server.add_insecure_port("[::]:%d" % self.port)
            server.start()
            log.info("%s: %s session open, gNMI on port %d", self.name, self.protocol, self.port)
            while not self.lost.wait(KEEPALIVE_INTERVAL):
                if time.monotonic() - self.last < KEEPALIVE_INTERVAL:
                    continue
                try:
                    self._call(self.device.get_state)
                except Exception:
                    break
            log.warning("%s: %s session lost", self.name, self.protocol)
            server.stop(0.1).wait()
            self._close()

    def _close(self):
        try:
            self.device.close()
        except Exception:
            pass

    def _call(self, function, *args):
        with self.lock:
            try:
                return function(*args)
            except Rejected:
                raise
            except Exception:
                self.lost.set()
                raise
            finally:
                self.last = time.monotonic()

    def _request(self, context, function, *args):
        try:
            return self._call(function, *args)
        except Rejected as e:
            context.abort(grpc.StatusCode.INVALID_ARGUMENT, str(e))
        except Exception as e:
            context.abort(grpc.StatusCode.UNAVAILABLE, "%s device: %s %s" % (
                self.protocol, type(e).__name__, e))

    def Capabilities(self, request, context):
        return gnmi_pb2.CapabilityResponse(
            supported_models=[gnmi_pb2.ModelData(
                name="controller-quantum-switching", organization="Quantum SDN Project",
                version=MODEL_VERSION)],
            supported_encodings=[gnmi_pb2.JSON, gnmi_pb2.JSON_IETF, gnmi_pb2.PROTO],
            gNMI_version="0.9.0")

    def Get(self, request, context):
        updates = []
        for path in request.path:
            leaf = path.elem[-1].name if path.elem else ""
            if leaf == "state":
                connected = self._request(context, self.device.get_state)
                val = gnmi_pb2.TypedValue(string_val="enabled" if connected else "disabled")
            elif leaf in ("rate-pattern", "rate-pattern-status"):
                pattern, status = self._request(context, self.device.get_pattern)
                val = (gnmi_pb2.TypedValue(string_val=pattern) if leaf == "rate-pattern" else
                       gnmi_pb2.TypedValue(json_ietf_val=json.dumps(status).encode()))
            else:
                context.abort(grpc.StatusCode.NOT_FOUND, "unknown path")
            updates.append(gnmi_pb2.Update(path=path, val=val))
        return gnmi_pb2.GetResponse(notification=[gnmi_pb2.Notification(
            prefix=request.prefix, timestamp=time.time_ns(), update=updates)])

    def Set(self, request, context):
        """Same rules as the gNMI server of the node."""
        values = {p.elem[-1].name: {"state": "disabled", "rate-pattern": "none"}.get(p.elem[-1].name)
                  for p in request.delete if p.elem}
        for u in list(request.replace) + list(request.update):
            values[u.path.elem[-1].name if u.path.elem else ""] = u.val.string_val.strip()
        log.info("%s: Set %s", self.name, values)
        state, pattern = values.pop("state", None), values.pop("rate-pattern", None)
        if values or state not in (None, "enabled", "disabled"):
            context.abort(grpc.StatusCode.INVALID_ARGUMENT, "unknown path or value")
        if pattern not in (None, "none") or (pattern and state is None):
            try:
                slots, start = parse_pattern(pattern)
            except ValueError as e:
                context.abort(grpc.StatusCode.INVALID_ARGUMENT, str(e))
            self._request(context, self.device.set_pattern, slots, start)
        elif state:
            self._request(context, self.device.set_state, state == "enabled", pattern is None)
        return gnmi_pb2.SetResponse(
            prefix=request.prefix, timestamp=time.time_ns(),
            response=[gnmi_pb2.UpdateResult(op=gnmi_pb2.UpdateResult.DELETE, path=p)
                      for p in request.delete] +
                     [gnmi_pb2.UpdateResult(op=gnmi_pb2.UpdateResult.UPDATE, path=u.path)
                      for u in list(request.replace) + list(request.update)])


def main():
    threads = []
    for item in filter(None, (t.strip() for t in TARGETS.split(";"))):
        name, _, rest = item.partition("=")
        protocol, address, port = rest.split(",")
        host, _, device_port = address.rpartition(":")
        target = Target(name, protocol, DEVICES[protocol](host, int(device_port)), int(port))
        threads.append(threading.Thread(target=target.run, name=name))
        threads[-1].start()
    if not threads:
        sys.exit("TARGETS is empty")
    log.info("%d targets", len(threads))
    for thread in threads:
        thread.join()


if __name__ == "__main__":
    main()
