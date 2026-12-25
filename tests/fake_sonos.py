"""A pretend Sonos system on 127.0.0.1: every speaker is a small web server that keeps the state the engine asks for.
Its speakers claim addresses in 192.168.77.0/24; engine.endpoint() is pointed here, so no test touches a real network."""
import html
import http.server
import importlib.util
import os
import re
import tempfile
import threading
import urllib.request

ENGINE = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "engine", "engine.py")


def load_engine(data):
    """A fresh engine that keeps its files in data and sees no speaker by name."""
    spec = importlib.util.spec_from_file_location("engine", ENGINE)
    e = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(e)
    e.DATA, e.LOG = os.path.join(data, "data"), os.path.join(data, "log", "engine.log")
    e.speakers_seen, e.spotify_seen, e.resolve = set, set, lambda mac: None
    e.mac_spotify = lambda: (False, False)
    e.real_own_address, e.own_address = e.own_address, lambda ip: "127.0.0.1"
    return e


class Speaker:
    def __init__(self, home, number, name, hidden=False, bridge=False):
        self.home, self.name, self.hidden, self.bridge = home, name, hidden, bridge
        self.mac = "5CAAFD%06X" % number
        self.uuid, self.ip = "RINCON_%s01400" % self.mac, "192.168.77.%d" % number
        self.state, self.uri, self.volume, self.muted = "STOPPED", "", 20 + number, False
        self.spotify = b'{"status": 101, "spotifyError": 0, "remoteName": "x"}'
        self.answer = None                                 # a test's own answer: f(handler) -> None
        self.calls = []
        me = self

        class Door(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def reply(self, body, code=200):
                self.send_response(code)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                me.calls.append(self.path)
                if me.answer:
                    return me.answer(self)
                self.reply(me.spotify)

            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"])).decode()
                action = self.headers["SOAPACTION"].strip('"').split("#")[1]
                me.calls.append(action)
                if me.answer:
                    return me.answer(self)
                with me.home.lock:
                    out = me.do(action, body)
                if out is None:
                    return self.reply(b"", 500)
                self.reply(('<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:%sResponse '
                            'xmlns:u="urn:x">%s</u:%sResponse></s:Body></s:Envelope>' % (action, out, action)).encode())

        self.http = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Door)
        self.http.daemon_threads = True
        threading.Thread(target=self.http.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()

    @property
    def lead(self):
        return self.home.lead[self]

    def do(self, action, body):
        def arg(tag):
            m = re.search("<%s>(.*?)</%s>" % (tag, tag), body, re.S)
            return html.unescape(m.group(1)) if m else ""
        members = [s for s in self.home.speakers if self.home.lead[s] is self]
        if action == "GetZoneGroupState":
            return "<ZoneGroupState>%s</ZoneGroupState>" % html.escape(self.home.topology())
        if action == "GetTransportInfo":
            return "<CurrentTransportState>%s</CurrentTransportState>" % self.lead.state
        if action == "GetMediaInfo":
            return "<CurrentURI>%s</CurrentURI>" % html.escape(self.uri)
        if action == "Stop":
            self.state = "STOPPED"
            return ""
        if action == "Play":
            self.state = "PLAYING"
            if self.uri.startswith("http://"):             # like a speaker: fetch the stream before saying so
                try:
                    with urllib.request.urlopen(self.uri, timeout=3) as r:
                        self.home.heard = r.read(4)
                except OSError:
                    self.state = "TRANSITIONING"           # it keeps trying an address where nobody answers
            return ""
        if action == "SetAVTransportURI":
            uri = arg("CurrentURI")
            if uri.startswith("x-rincon:"):
                other = next(s for s in self.home.speakers if s.uuid == uri[9:])
                for s in self.home.speakers:
                    if s is self or (s.hidden and s.name == self.name):
                        self.home.lead[s] = other.lead
            self.uri = uri
            return ""
        if action == "BecomeCoordinatorOfStandaloneGroup":
            for s in self.home.speakers:
                if s is self or (s.hidden and s.name == self.name):
                    self.home.lead[s] = self
            self.state, self.uri = "STOPPED", ""
            return ""
        if action == "DelegateGroupCoordinationTo":
            new = next(s for s in self.home.speakers if s.uuid == arg("NewCoordinator"))
            new.state, new.uri = self.state, self.uri
            if self.uri.startswith("x-sonos-htastream"):   # the sound of a TV stays with its soundbar
                new.state = self.state = "STOPPED"
            for s in members:
                self.home.lead[s] = new
            return ""
        if action == "GetVolume":
            return "<CurrentVolume>%d</CurrentVolume>" % self.volume
        if action == "GetMute":
            return "<CurrentMute>%d</CurrentMute>" % self.muted
        if action == "SetVolume":
            self.volume = int(arg("DesiredVolume"))
            return ""
        if action == "SetMute":
            self.muted = arg("DesiredMute") == "1"
            return ""
        if action == "GetGroupVolume":
            return "<CurrentVolume>%d</CurrentVolume>" % (sum(s.volume for s in members) // max(1, len(members)))
        if action == "SnapshotGroupVolume":
            return ""
        if action == "SetGroupVolume":
            for s in members:
                s.volume = int(arg("DesiredVolume"))
            return ""
        return None


class Home:
    """Home("Kitchen", "Bedroom*") : one speaker per name, a star makes it a stereo pair."""

    def __init__(self, *rooms, first=11):
        self.lock, self.speakers, self.heard, self.xml = threading.RLock(), [], b"", None
        for r in rooms:
            for hidden in ([False, True] if r.endswith("*") else [False]):
                self.speakers.append(Speaker(self, first + len(self.speakers), r.rstrip("*"), hidden))
        self.lead = {}
        for s in self.speakers:
            self.lead[s] = next(v for v in self.speakers if v.name == s.name and not v.hidden) if s.hidden else s

    def __getitem__(self, name):
        return next(s for s in self.speakers if s.name == name and not s.hidden)

    def add(self, speaker):
        self.speakers.append(speaker)
        self.lead[speaker] = speaker
        return speaker

    def topology(self):
        if self.xml is not None:
            return self.xml
        out = "<ZoneGroupState><ZoneGroups>"
        for c in self.speakers:
            mine = [s for s in self.speakers if self.lead[s] is c]
            if mine:
                out += '<ZoneGroup Coordinator="%s" ID="%s:1">' % (c.uuid, c.uuid)
                out += "".join('<ZoneGroupMember UUID="%s" Location="http://%s:1400/xml/device_description.xml" ZoneName="%s"%s%s/>'
                               % (s.uuid, s.ip, html.escape(s.name), ' Invisible="1"' if s.hidden else "",
                                  ' IsZoneBridge="1"' if s.bridge else "") for s in mine)
                out += "</ZoneGroup>"
        return out + "</ZoneGroups><VanishedDevices/></ZoneGroupState>"

    def rooms_of(self, name):
        return sorted(s.name for s in self.speakers if self.lead[s] is self[name].lead and not s.hidden)

    def close(self):
        for s in self.speakers:
            s.http.shutdown()
            s.http.server_close()


def connect(engine, *homes):
    """Send the engine's calls to these homes and let it know the first speaker's address."""
    where = {s.ip: s.http.server_address for h in homes for s in h.speakers}
    engine.endpoint = lambda ip: where.get(ip, ("127.0.0.1", 9))      # port 9: nobody there
    first = homes[0].speakers[0]
    engine.store("speakers.json", {"members": {first.uuid: {"name": first.name, "ip": first.ip}}, "summary": "ok"})


def workspace():
    return tempfile.TemporaryDirectory(prefix="mbs-")
