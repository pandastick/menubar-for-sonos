"""Engine of Menu Bar for Sonos: everything that talks to the speakers. The app only draws.

build.sh puts this file inside the app's binary; the app hands it to Python and speaks JSON lines over stdin/stdout
("serve"). Python's standard library only, no accounts, no passwords, nothing leaves the home network.

It can also be used from a terminal, with the speakers of the network this Mac is on:
  engine.py json                 what the connection check sees
  engine.py plan ROOM [ROOM...]  the steps "send" would take, changes nothing
  engine.py send ROOM [ROOM...]  move what is playing to these rooms, or group them when nothing plays

What a speaker says is not trusted: Sonos speakers do not prove who they are, so any device on the network can claim to
be one. Hence: private addresses only, no redirects, no proxy, short answers, strict XML, a deadline on every request.
"""
import base64
import ctypes
import fcntl
import html
import http.client
import http.server
import ipaddress
import itertools
import json
import os
import queue
import re
import secrets
import socket
import subprocess
import sys
import threading
import time
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor

HOME = os.path.expanduser("~")
DATA = os.path.join(HOME, "Library", "Application Support", "Menu Bar for Sonos")
LOG = os.path.join(HOME, "Library", "Logs", "Menu Bar for Sonos.log")
LOG_LIMIT = 500000                                          # bytes, then the log starts again; one older file is kept
PORT = 1400
MAX_SPEAKERS = 64                                           # in one system
MAX_ANSWER = 300000                                         # bytes; the longest real answer is far below this
AVT = ("/MediaRenderer/AVTransport/Control", "urn:schemas-upnp-org:service:AVTransport:1")
RC = ("/MediaRenderer/RenderingControl/Control", "urn:schemas-upnp-org:service:RenderingControl:1")
GRC = ("/MediaRenderer/GroupRenderingControl/Control", "urn:schemas-upnp-org:service:GroupRenderingControl:1")
ZGT = ("/ZoneGroupTopology/Control", "urn:schemas-upnp-org:service:ZoneGroupTopology:1")
HOME_NETS = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16")]


def path(name):
    """A file of this app: speakers.json (last seen), levels.json, groups.json, houses.json, send.lock."""
    return os.path.join(DATA, name)


def run(cmd, timeout=5):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout).stdout
    except Exception:
        return ""


def log(msg):
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        if os.path.exists(LOG) and os.path.getsize(LOG) > LOG_LIMIT:
            os.replace(LOG, LOG + ".old")
        with open(LOG, "a") as f:
            f.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), clean(msg)))
    except OSError:
        pass


WRITING = threading.Lock()


def store(name, d):
    """Whole or not at all: a crash never leaves half a file."""
    os.makedirs(DATA, mode=0o700, exist_ok=True)
    with WRITING:
        tmp = path(name + ".tmp")
        with open(tmp, "w") as f:
            json.dump(d, f, indent=1, ensure_ascii=False)
        os.replace(tmp, path(name))


def load_last():
    """What the last connection check saw: {"members": {uuid: {name, ip}}, ...}. A cache, so a damaged file is empty."""
    try:
        with open(path("speakers.json")) as f:
            d = json.load(f)
        d["members"] = {u: {"name": str(m["name"]), "ip": m["ip"]} for u, m in d["members"].items()
                        if can_be_speaker(m["ip"])}
        return d
    except Exception:
        return {}


def clean(s):
    """Names come from the network: no line breaks or control characters, and not endless."""
    return "".join(c if c.isprintable() else " " for c in str(s))[:400].strip()


def at_home(ip):
    """A private IPv4 address. Speakers are never anywhere else, whatever an answer claims."""
    try:
        a = ipaddress.IPv4Address(ip)
    except ValueError:
        return False
    return any(a in n for n in HOME_NETS)


def own_address(ip):
    """The address this Mac uses towards ip. Asks nobody: a UDP socket only looks up the route."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect((ip, PORT))
            return s.getsockname()[0]
    except OSError:
        return ""


def can_be_speaker(ip):
    """This Mac is no speaker. Without this check another program here could pose as one and be sent the Mac's sound,
    which macOS lets no program hear without asking the user."""
    return at_home(ip) and own_address(ip) != ip


def endpoint(ip):
    """Where a speaker listens. The tests point this at simulated speakers."""
    return ip, PORT


BUDGET = threading.local()      # .end: when the request this thread works for must be done, see handle()


def fetch(ip, where, data=None, headers=None, timeout=3):
    """The body of a 200 answer, else "". http.client on purpose: it follows no redirect and knows no proxy."""
    late = threading.Event()
    timeout = min(timeout, getattr(BUDGET, "end", time.time() + 60) - time.time())
    if timeout <= 0 or not can_be_speaker(ip):
        return ""
    c = http.client.HTTPConnection(*endpoint(ip), timeout=timeout)
    cut = None
    try:
        c.connect()
        line = c.sock

        def hang_up():                                      # an answer that drips in byte by byte never times out
            late.set()
            try:
                line.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        cut = threading.Timer(timeout * 2, hang_up)
        cut.daemon = True
        cut.start()
        c.request("POST" if data is not None else "GET", where, data, headers or {})
        r = c.getresponse()
        body = r.read(MAX_ANSWER + 1) if r.status == 200 else b""
        return "" if late.is_set() or len(body) > MAX_ANSWER else body.decode("utf-8", "replace")
    except (OSError, ValueError, http.client.HTTPException):
        return ""
    finally:
        if cut:
            cut.cancel()
        c.close()


def parse(text):
    """An XML tree, or None. No document types: that is where entity bombs live, and Sonos sends none."""
    if not text or "<!DOCTYPE" in text or "<!ENTITY" in text:
        return None
    try:
        return ET.fromstring(text)
    except (ET.ParseError, ValueError):
        return None


def value(xml, tag):
    """The text of the first <tag>, whatever its namespace; "" when it is not there."""
    root = parse(xml)
    if root is None:
        return ""
    return next((e.text or "" for e in root.iter() if e.tag.rsplit("}", 1)[-1] == tag), "")


def browse(service, pattern, seconds=2.0):
    """What pattern finds in the names this Mac sees for a Bonjour service."""
    try:
        p = subprocess.Popen(["/usr/bin/dns-sd", "-B", service, "local."],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace")
    except OSError:
        return set()
    time.sleep(seconds)
    p.terminate()
    try:
        out = p.communicate(timeout=2)[0]
    except Exception:
        p.kill()
        out = ""
    return set(re.findall(r"\bAdd\b.*\s" + pattern, out))


def speakers_seen():
    """The 12-digit ids of the Sonos speakers this Mac sees by name."""
    return browse("_sonos._tcp", r"RINCON_([0-9A-F]{12})\d{5}@")


def spotify_seen():
    """The same ids, of the speakers that offer themselves to Spotify Connect."""
    return browse("_spotify-connect._tcp", r"sonosRINCON_([0-9A-F]{12})\d{5}")


def resolve(mac):
    out = run(["/usr/bin/dscacheutil", "-q", "host", "-a", "name", "Sonos-%s.local" % mac], timeout=4)
    m = re.search(r"^ip_address:\s*(\d+\.\d+\.\d+\.\d+)", out, re.M)
    return m.group(1) if m else None


def reachable(ip):
    if not can_be_speaker(ip):
        return False
    try:
        with socket.create_connection(endpoint(ip), timeout=1.5):
            return True
    except OSError:
        return False


def first_reachable(ips):
    """The first of these that answers, all tried at once: in another house every saved address times out."""
    ips = list(ips)[:MAX_SPEAKERS]
    if not ips:
        return None
    with ThreadPoolExecutor(len(ips)) as pool:
        return next((ip for ip, ok in zip(ips, pool.map(reachable, ips)) if ok), None)


def find_speaker(seen=None):
    """The address of one speaker that answers. The ones known from before come first, so with two Sonos systems on one
    network the app stays with the same one."""
    known = first_reachable(m["ip"] for m in load_last().get("members", {}).values())
    if known:
        return known
    seen = sorted(speakers_seen() if seen is None else seen)[:MAX_SPEAKERS]
    with ThreadPoolExecutor(8) as pool:
        return first_reachable([ip for ip in pool.map(resolve, seen) if ip])


def soap(ip, svc, action, args="", timeout=3):
    where, urn = svc
    body = ('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
            's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
            '<u:%s xmlns:u="%s">%s</u:%s></s:Body></s:Envelope>' % (action, urn, args, action))
    return fetch(ip, where, body.encode(), {"Content-Type": 'text/xml; charset="utf-8"',
                                            "SOAPACTION": '"%s#%s"' % (urn, action)}, timeout)


SPEAKERS = set()         # addresses in the system seen last: only these may fetch this Mac's sound


def topology(ip):
    """[{coord: uuid, members: [{uuid, name, ip, hidden}]}] as the speakers themselves report it."""
    global SPEAKERS
    root = parse(value(soap(ip, ZGT, "GetZoneGroupState"), "ZoneGroupState"))
    groups = []
    for g in itertools.islice(root.iter("ZoneGroup"), MAX_SPEAKERS) if root is not None else ():
        members = []
        for m in g.iter():
            if m.tag not in ("ZoneGroupMember", "Satellite") or m.get("IsZoneBridge") == "1":   # a Boost plays nothing
                continue
            loc = re.match(r"http://(\d+\.\d+\.\d+\.\d+):", m.get("Location", ""))
            if re.fullmatch(r"RINCON_[0-9A-Za-z]{1,40}", m.get("UUID", "")) and loc and can_be_speaker(loc.group(1)):
                members.append({"uuid": m.get("UUID"), "name": clean(m.get("ZoneName", "?"))[:80], "ip": loc.group(1),
                                "hidden": m.get("Invisible") == "1"})   # second half of a stereo pair, or a surround
        if g.get("Coordinator") in {m["uuid"] for m in members}:
            groups.append({"coord": g.get("Coordinator"), "members": members})
    if sum(len(g["members"]) for g in groups) > MAX_SPEAKERS:
        log("ERROR %s lists more speakers than a Sonos system can have" % ip)
        return []
    if groups:
        SPEAKERS = {m["ip"] for g in groups for m in g["members"]}
    return groups


def spotify_info(ip):
    try:
        d = json.loads(fetch(ip, "/spotifyzc?action=getInfo"), parse_int=lambda n: int(n[:9]))
    except (ValueError, RecursionError):
        return None
    return d if isinstance(d, dict) else None


def transport(ip):
    t = soap(ip, AVT, "GetTransportInfo", "<InstanceID>0</InstanceID>")
    m = soap(ip, AVT, "GetMediaInfo", "<InstanceID>0</InstanceID>")
    return value(t, "CurrentTransportState") or "?", value(m, "CurrentURI")


def source_of(uri):
    if "/mac-sound-" in uri:
        return "from this Mac"
    if ",spotify:" in uri:
        return "Spotify"
    if ",airplay:" in uri:
        return "AirPlay"
    if uri.startswith("x-sonos-htastream"):
        return "TV"
    if uri.startswith("x-rincon-stream"):
        return "line-in"
    return "other" if uri else ""


def mac_spotify():
    """(running, playing_on_this_mac). Local playback = coreaudiod holds an audio-out
    power assertion created for the Spotify pid."""
    pid = run(["/usr/bin/pgrep", "-x", "Spotify"]).split()
    if not pid:
        return False, False
    out = run(["/usr/bin/pmset", "-g", "assertions"])
    local = False
    for block in re.split(r"\n(?=\s+pid \d+\()", out):
        if "coreaudiod" in block and "audio-out" in block and re.search(r"Created for PID: (%s)\." % "|".join(pid), block):
            local = True
    return True, local


def collect():
    """The connection check. Spotify counts only while it is open on this Mac: not everyone uses it."""
    last = load_last()
    known = last.get("members", {})
    seen = speakers_seen()
    entry = find_speaker(seen)
    groups = topology(entry) if entry else []
    problems, warnings, rows, stoppable = [], [], [], []

    if not seen and groups:
        problems.append("This Mac sees no speaker by name, yet they answer by address. Something on the network drops "
                        "multicast (mDNS) between the Mac and the speakers")
    elif not seen:
        problems.append("No speaker found: none visible by name and none answering by address")
    elif not groups:
        problems.append("The speakers are visible, but none lets this app connect")

    members = {}
    for g in groups:
        for m in g["members"]:
            members[m["uuid"]] = {"name": m["name"], "ip": m["ip"]}
    with ThreadPoolExecutor(8) as pool:
        for m, ok in zip(members.values(), pool.map(reachable, [m["ip"] for m in members.values()])):
            if not ok:
                problems.append("%s (%s) does not answer on the network" % (m["name"], m["ip"]))
    same_house = bool(set(known) & set(members))          # none in common: another house, nothing dropped out
    for uuid, m in known.items():
        if same_house and uuid not in members:
            problems.append("%s has dropped out of the Sonos system (was at %s)" % (m["name"], m["ip"]))

    running, local = mac_spotify()
    offered = spotify_seen() if running and groups else set()
    for g in groups:
        coord = next(m for m in g["members"] if m["uuid"] == g["coord"])
        rooms = sorted({m["name"] for m in g["members"] if not m["hidden"]})
        if not rooms:                                      # half of a stereo pair on its own, see strays()
            continue
        label = " + ".join(rooms)
        state, uri = transport(coord["ip"])
        src = source_of(uri)
        live = state in ("PLAYING", "TRANSITIONING")
        if running:
            info = spotify_info(coord["ip"])
            if offered and coord["uuid"].replace("RINCON_", "")[:12] not in offered:
                problems.append("%s does not offer itself to Spotify on this network" % label)
            if info is None:
                problems.append("%s: the speaker's Spotify part does not answer" % label)
            elif info.get("status") != 101 or info.get("spotifyError") not in (0, None):
                problems.append(clean("%s: the speaker reports Spotify status %s, error %s"
                                      % (label, info.get("status"), info.get("spotifyError"))))
        if state == "TRANSITIONING":
            warnings.append("%s is still connecting" % label)
        if live and src == "Spotify" and local:
            warnings.append("%s holds a Spotify session while this Mac plays on its own output: "
                            "possible stuck session" % label)
        if live and src == "Spotify":
            stoppable.append((label, coord["ip"]))
        human = {"PLAYING": "playing", "PAUSED_PLAYBACK": "paused", "STOPPED": "stopped",
                 "TRANSITIONING": "connecting"}.get(state, "not known")
        rows.append("%s · %s%s" % (label, human, (" " + src) if src and live else
                                        (" (last: %s)" % src if src else "")))

    level = "red" if problems else ("amber" if warnings else "ok")
    summary = "; ".join(problems + warnings) or "ok"
    if summary != last.get("summary"):
        log("%s | %s | Spotify on this Mac: open=%s playing here=%s | %s"
            % (level.upper(), summary, running, local, " / ".join(rows)))
    try:
        store("speakers.json", {"members": members or known, "summary": summary})
    except OSError:
        pass
    return {"level": level, "problems": problems, "warnings": warnings, "rows": rows,
            "stoppable": stoppable, "running": running, "local": local,
            "seen": len(seen), "members": len(members)}


HALVES = {}   # visible uuid -> {hidden uuid: ip}, the second speaker of a stereo pair; filled by live_system()


class SendError(Exception):
    pass


def act(ip, action, args="", timeout=6):
    return (action + "Response") in soap(ip, AVT, action, "<InstanceID>0</InstanceID>" + args, timeout=timeout)


def live_system():
    """(rooms: name -> uuid, ips: uuid -> ip, groups: coord uuid -> set of visible uuids), read fresh."""
    entry = find_speaker()
    rooms, addr, groups = {}, {}, {}
    found = topology(entry) if entry else []
    for m in sorted((m for g in found for m in g["members"] if not m["hidden"]), key=lambda m: m["uuid"]):
        name, n = m["name"], 2
        while name in rooms:                               # two rooms can carry one name
            name, n = "%s %d" % (m["name"], n), n + 1
        rooms[name], addr[m["uuid"]] = m["uuid"], m["ip"]
    for g in found:
        vis = {m["uuid"] for m in g["members"] if not m["hidden"]}
        if vis:
            groups[g["coord"]] = vis
            addr.setdefault(g["coord"], next(m["ip"] for m in g["members"] if m["uuid"] == g["coord"]))
    if not groups:
        log("ERROR no rooms: asked %s" % entry)
        raise SendError("no speaker answers" if not entry else "the speaker at %s did not list the rooms" % entry)
    halves = {}
    for g in found:
        for m in g["members"]:
            if m["hidden"] and m["name"] in rooms:
                halves.setdefault(rooms[m["name"]], {})[m["uuid"]] = m["ip"]
    global HALVES
    HALVES = halves                                        # swapped whole: another thread may be reading it
    return rooms, addr, groups


def strays():
    """[(hidden uuid, ip, its visible uuid)] for pair halves sitting in another group than their own room.
    Seen 2026-12-15: handing over from a stereo pair left its right speaker playing in the new group."""
    _, addr, _ = live_system()
    entry = next(iter(addr.values()))
    home = {m["uuid"]: g["coord"] for g in topology(entry) for m in g["members"]}
    return [(h, ip, v) for v, hs in HALVES.items() for h, ip in hs.items()
            if home.get(h) and home.get(v) and home[h] != home[v]]


def wait_for(test, seconds=8):
    end = time.time() + seconds
    while True:
        try:
            if test():
                return True
        except SendError:
            pass
        if time.time() > end:
            return False
        time.sleep(0.4)


def choose(names):
    """Resolve room names against the live system. None = every room."""
    rooms, addr, groups = live_system()
    names = sorted(rooms) if names is None else list(dict.fromkeys(names))
    missing = [n for n in names if n not in rooms]
    if missing or not names:
        raise SendError("%s is not on the network" % (", ".join(missing) or "that room"))
    label, want = " + ".join(names), [rooms[n] for n in names]
    live = []
    for c in groups:
        state, uri = transport(addr[c])
        src = source_of(uri)
        # the sound of a TV cannot leave its soundbar: other rooms can join it there, it never moves to them
        if state == "PLAYING" and (src != "TV" or c in want):
            # several playing at once: this Mac first, then Spotify, the TV last, then the larger group, then a stable order
            live.append((src != "from this Mac", src != "Spotify", src == "TV", -len(groups[c]), c))
    return label, want, (min(live)[4] if live else None), rooms, addr, groups


def plan(names):
    label, want, src, rooms, addr, groups = choose(names)
    name = {u: n for n, u in rooms.items()}
    anchor, steps = anchor_for(want, src, groups), []
    mine = set(groups.get(src or anchor, {anchor}))
    if src and src != anchor:
        if anchor not in mine:
            steps.append("join %s to %s" % (name[anchor], name[src]))
        steps.append("hand the music from %s to %s" % (name[src], name[anchor]))
        mine.discard(src)
    elif not src and anchor not in groups:
        steps.append("take %s out of its group" % name[anchor])
        mine = {anchor}
    steps += ["join %s to %s" % (name[u], name[anchor]) for u in want if u != anchor and u not in mine]
    steps += ["take %s out" % name[u] for u in sorted(mine) if u not in want]
    print("%s | source: %s" % (label, name.get(src, "nothing playing")))
    print("\n".join("  " + x for x in steps) or "  already so")
    return 0


def anchor_for(want, src, groups):
    if src in want:
        return src
    if src:
        return next((u for u in want if u in groups[src]), want[0])
    return next((u for u in want if u in groups), want[0])


def join(addr, uuid, coord):
    return act(addr[uuid], "SetAVTransportURI",
               "<CurrentURI>x-rincon:%s</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>" % coord)


def forget_stream(ip):
    """Points a speaker that is done with this Mac's stream at its own queue. Else its play button would look for a
    stream that is gone."""
    uuid = next((m["uuid"] for g in topology(ip) for m in g["members"] if m["ip"] == ip), None)
    if uuid and source_of(transport(ip)[1]) == "from this Mac":
        act(ip, "SetAVTransportURI", "<CurrentURI>x-rincon-queue:%s#0</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>" % uuid)


def leave(addr, uuid):
    return act(addr[uuid], "BecomeCoordinatorOfStandaloneGroup")


def send(names):
    label, want, src, rooms, addr, groups = choose(names)
    name = {u: n for n, u in rooms.items()}
    if src:
        log("send: the music comes from %s (%s)" % (name.get(src, "?"), source_of(transport(addr[src])[1])))
    anchor = anchor_for(want, src, groups)
    stream = STREAM if src and STREAM and STREAM.on(addr[src]) else None
    if stream and src != anchor:                           # our own stream needs no handover: stop, regroup, start there
        act(addr[src], "Stop")
        forget_stream(addr[src])
        src, anchor = None, anchor_for(want, None, groups)
    if src and src != anchor:
        joined = anchor not in groups[src]
        if joined:
            join(addr, anchor, src)
            if not wait_for(lambda: anchor in live_system()[2].get(src, ())):
                raise SendError("%s did not join %s" % (name[anchor], name[src]))
        # The speaker does it but never replies (measured 2026-12-15): do not wait, watch the topology instead
        act(addr[src], "DelegateGroupCoordinationTo",
            "<NewCoordinator>%s</NewCoordinator><RejoinGroup>1</RejoinGroup>" % anchor, timeout=1)
        # RejoinGroup 1: the old room stays a member and leaves below as a whole room, both pair halves together
        if not wait_for(lambda: anchor in live_system()[2], 20):   # normally 6-9 s, Sonos' own pace
            if joined:
                leave(addr, anchor)                        # put it back: the music stays where it was
            raise SendError("%s would not hand the music over" % name[src])
    elif not src and anchor not in groups:
        leave(addr, anchor)
        wait_for(lambda: anchor in live_system()[2])

    # Converge: look, fix whatever is off, look again. A command is repeated only after 3 s without effect.
    sent, end, calm = {}, time.time() + 20, 0
    while time.time() < end:
        mine, lost = live_system()[2].get(anchor, set()), strays()
        todo = [(u, "join") for u in want if u != anchor and u not in mine]
        todo += [(u, "leave") for u in mine - set(want)]
        calm = 0 if (todo or lost) else calm + 1
        if calm == 2:                                      # right twice in a row: a pair half can lag behind
            break
        for u, what in todo:
            if time.time() - sent.get(u, 0) > 3:
                sent[u] = time.time()
                join(addr, u, anchor) if what == "join" else leave(addr, u)
        if not todo:
            for half, ip, room in lost:                    # bring a lost pair half back to its own room
                if time.time() - sent.get(half, 0) > 3:
                    sent[half] = time.time()
                    act(ip, "SetAVTransportURI", "<CurrentURI>x-rincon:%s</CurrentURI>"
                        "<CurrentURIMetaData></CurrentURIMetaData>" % room)
        time.sleep(0.4)
    else:
        have = live_system()[2].get(anchor, set())
        if have == set(want):
            raise SendError("one speaker of a stereo pair is in the wrong group")
        raise SendError("ended up on %s" % (" + ".join(sorted(name.get(u, "?") for u in have)) or "no group"))
    if stream and not src:
        stream.play(addr[anchor])
        return "Now on %s" % label
    if not src:
        return ("%s is ready" if len(want) == 1 else "%s grouped") % label
    if not wait_for(lambda: transport(addr[anchor])[0] == "PLAYING", 5):
        act(addr[anchor], "Play", "<Speed>1</Speed>")
        if not wait_for(lambda: transport(addr[anchor])[0] == "PLAYING", 5):
            raise SendError("the rooms are right, but the music stopped on the way. Start it again in the app it came from")
    return "Now on %s" % label


SEND_ERROR = ""          # why the last send failed; the next one clears it


def do_send(names):
    global SEND_ERROR
    os.makedirs(DATA, mode=0o700, exist_ok=True)
    with open(path("send.lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)                   # a second press waits its turn, then runs
        start, stream, SEND_ERROR = time.time(), STREAM, ""
        label = "every room" if names is None else " + ".join(names)
        if stream:
            stream.moving = True
        try:
            msg = send(names)
        except SendError as e:
            msg = SEND_ERROR = "Could not send to %s: %s" % (label, e)
        except Exception as e:
            msg = SEND_ERROR = "Could not send to %s: %s" % (label, type(e).__name__)
        finally:
            if stream:
                stream.moving = False
        log("ACTION send %s -> %s (%.1fs) %s" % (label, "FAILED" if SEND_ERROR else "ok", time.time() - start, msg))
    return msg


def do_stop(ip):
    known = {m["ip"] for m in load_last().get("members", {}).values()}
    if ip not in known:
        log("REFUSED stop %s: not a known speaker" % ip)
        return False
    ok = "StopResponse" in soap(ip, AVT, "Stop", "<InstanceID>0</InstanceID>")
    log("ACTION stop %s -> %s" % (ip, "ok" if ok else "FAILED"))
    return ok


def do_restart_spotify():
    run(["/usr/bin/killall", "Spotify"])
    for _ in range(20):
        if not run(["/usr/bin/pgrep", "-x", "Spotify"]).strip():
            break
        time.sleep(0.5)
    run(["/usr/bin/open", "-g", "-a", "Spotify"])
    log("ACTION restart-spotify")


TELL = lambda d: None    # sends the app a line it did not ask for; set by serve()
STREAM = None            # the MacStream that is open now
STREAM_NOTE = ("", 0)    # why the last one ended when nobody pressed stop, and when
LISTENERS = 12           # connections at once; a big system needs two per speaker at most while it regroups


class MacStream:
    """This Mac's sound as a live FLAC file the speakers fetch. FLAC over plain http measured 2026-12-17: lossless,
    0.8 s behind by the speakers' own clock (the app sends it uncompressed, see FlacEncoder). WAV made the speakers stop answering, AAC radio was 3.5 s behind.
    Open only while streaming, on the LAN address only, behind a random name, for known speakers only."""

    def __init__(self):
        self.name = "/mac-sound-%s.flac" % secrets.token_hex(8)
        self.header, self.clients, self.gate = None, set(), threading.Lock()
        self.ready, self.moving, self.closed, self.fetched = threading.Event(), False, False, False
        self.http, self.url, self.ip = None, "", None

    def push(self, data):
        """The FLAC header first, then one frame at a time, as the app captures them."""
        if self.header is None:
            self.header = data
            self.ready.set()
            return
        with self.gate:
            for q in list(self.clients):
                try:
                    q.put_nowait(data)
                except queue.Full:                         # a speaker that stopped reading
                    self.clients.discard(q)

    def serve_to(self, speaker):
        """Listen on the address this Mac uses towards that speaker."""
        mine = own_address(speaker)
        if not mine or not can_be_speaker(speaker):
            raise SendError("the speaker is not on this network")
        if self.http and self.http.server_address[0] == mine:
            return
        stream = self

        class Door(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            server_version, sys_version = "MenuBarForSonos", ""    # do not tell which Python this is
            timeout = 20

            def log_message(self, *a):
                pass

            def do_HEAD(self):
                self.answer(False)

            def do_GET(self):
                self.answer(True)

            def answer(self, body):
                self.close_connection = True
                if self.path != stream.name:
                    self.send_error(404)
                    return
                if not stream.ready.wait(5) or stream.closed:
                    self.send_error(503)
                    return
                self.send_response(200)
                self.send_header("Content-Type", "audio/flac")
                self.send_header("Connection", "close")
                self.end_headers()
                if not body:
                    return
                stream.fetched = True
                q = queue.Queue(120)                       # about 10 s
                with stream.gate:
                    stream.clients.add(q)
                try:
                    self.wfile.write(stream.header)
                    while not stream.closed and (q in stream.clients or not q.empty()):
                        try:
                            self.wfile.write(q.get(timeout=2))
                        except queue.Empty:
                            pass
                except OSError:
                    pass                                   # the speaker hung up
                finally:
                    with stream.gate:
                        stream.clients.discard(q)

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True
            places = threading.BoundedSemaphore(LISTENERS)

            def verify_request(self, request, client):
                """Hang up on everyone but the speakers of this system, before a word is read."""
                return client[0] in SPEAKERS | {stream.ip} and can_be_speaker(client[0]) and self.places.acquire(blocking=False)

            def process_request_thread(self, request, client):
                try:
                    super().process_request_thread(request, client)
                finally:
                    self.places.release()

            def handle_error(self, *a):
                pass

        old, self.http = self.http, Server((mine, 0), Door)
        self.url = "http://%s:%d%s" % (mine, self.http.server_port, self.name)
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        if old:
            old.shutdown()
            old.server_close()

    def on(self, ip):
        return self.name in transport(ip)[1]

    def play(self, ip):
        self.ip, self.fetched = ip, False
        self.serve_to(ip)
        meta = ('<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" '
                'xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/"><item id="1" parentID="0" restricted="1">'
                '<dc:title>Sound from this Mac</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class>'
                '<res protocolInfo="http-get:*:audio/flac:*">%s</res></item></DIDL-Lite>' % self.url)
        if not act(ip, "SetAVTransportURI", "<CurrentURI>%s</CurrentURI><CurrentURIMetaData>%s</CurrentURIMetaData>"
                   % (self.url, html.escape(meta)), timeout=10):
            raise SendError("the speakers did not accept the stream")
        act(ip, "Play", "<Speed>1</Speed>", timeout=10)
        if not wait_for(lambda: transport(ip)[0] == "PLAYING", 15):
            act(ip, "Stop")
            raise SendError("the speakers did not start the stream" if self.fetched else
                            "the speakers cannot reach this Mac. Check the firewall in System Settings, Network")

    def watch(self):
        """Someone paused it on the phone, or another source took over: end the stream, so the Mac gets its sound back."""
        off = lost = 0
        while not self.closed:
            time.sleep(2)
            if self.moving:
                off = lost = 0
                continue
            state, uri = transport(self.ip)
            if state == "?":
                lost, off = lost + 1, 0
            elif self.name in uri and state in ("PLAYING", "TRANSITIONING"):
                off = lost = 0
            else:
                off, lost = off + 1, 0
                try:                                       # regrouped on the phone: another speaker may lead now
                    _, addr, groups = live_system()
                    lead = next((addr[c] for c in groups if addr[c] != self.ip and self.on(addr[c])), None)
                    if lead:
                        self.ip, off = lead, 0
                except SendError:
                    pass
            if self.moving or self.closed:
                continue
            if off >= 2:
                self.close("Stopped on the speakers. Sound is back on this Mac.")
            elif lost >= 5:
                self.close("The speakers stopped answering. Sound is back on this Mac.")

    def close(self, note):
        global STREAM, STREAM_NOTE
        with self.gate:
            if self.closed:
                return
            self.closed = True
        if STREAM is self:
            STREAM, STREAM_NOTE = None, (note, time.time())
        TELL({"event": "stream-ended", "stream": self.name})   # first: the app then gives the Mac its sound back
        if self.ip and self.on(self.ip):
            act(self.ip, "Stop")
            forget_stream(self.ip)
        if self.http:
            self.http.shutdown()
            self.http.server_close()
        log("ACTION stream ended %s" % (note or "by the app"))


def do_stream(cmd, q):
    global STREAM, STREAM_NOTE
    if cmd == "stream-open":
        if STREAM:
            STREAM.close("")
        STREAM, STREAM_NOTE = MacStream(), ("", 0)
        return {"stream": STREAM.name}
    stream = STREAM
    if cmd == "stream-stop":
        if stream:
            stream.close("")
        STREAM_NOTE = ("", 0)
        return {}
    if not stream:
        raise SendError("the stream is not open")
    rooms, addr, groups = live_system()
    if q["group"] not in groups:
        raise SendError("the group just changed, try again")
    try:
        stream.play(addr[q["group"]])
    except SendError as e:
        log("ACTION stream start -> FAILED %s" % e)
        stream.close("")
        raise
    threading.Thread(target=stream.watch, daemon=True).start()
    log("ACTION stream start -> ok")
    return {}


CH = "<InstanceID>0</InstanceID><Channel>Master</Channel>"
PROFILE_LOCK = threading.Lock()


def number(xml, tag):
    v = value(xml, tag)
    return min(int(v), 100) if re.fullmatch(r"[0-9]{1,3}", v) else None


def level_of(ip):
    """(volume, muted). The two halves of a stereo pair follow each other, so one address is enough."""
    return (number(soap(ip, RC, "GetVolume", CH), "CurrentVolume"),
            number(soap(ip, RC, "GetMute", CH), "CurrentMute") == 1)


def set_level(ip, value, unmute=False):
    if not 0 <= int(value) <= 100:
        raise SendError("volume must be 0 to 100")
    ok = "SetVolumeResponse" in soap(ip, RC, "SetVolume", CH + "<DesiredVolume>%d</DesiredVolume>" % int(value))
    if ok and unmute:
        soap(ip, RC, "SetMute", CH + "<DesiredMute>0</DesiredMute>")
    return ok


def load_list(name, what, right):
    """The user's own lists. Missing file = none yet. A damaged file is an error, so a save can never overwrite it."""
    try:
        with open(path(name)) as f:
            items = json.load(f)["items"]
        if not isinstance(items, list) or not all(right(i) for i in items):
            raise ValueError
        return items
    except FileNotFoundError:
        return []
    except Exception:
        raise SendError("the file with your %s cannot be read: %s" % (what, path(name)))


def strings(x):
    return isinstance(x, list) and all(isinstance(i, str) for i in x)


def load_profiles():
    """[{name, levels: {room: volume}}]"""
    return load_list("levels.json", "saved levels", lambda p: isinstance(p["name"], str) and p["levels"]
                     and all(type(v) is int and 0 <= v <= 100 for v in p["levels"].values()))


def load_groups():
    """[{rooms: [name]}], the room groups the user made."""
    return load_list("groups.json", "groups", lambda g: strings(g["rooms"]) and len(g["rooms"]) > 1)


def load_houses():
    """[{name, speakers: [uuid]}]"""
    return load_list("houses.json", "house names", lambda h: isinstance(h["name"], str) and strings(h["speakers"]))


def house_of(uuids):
    """The house these speakers stand in: the one sharing most of them, None when it has no name yet."""
    best = max(load_houses(), key=lambda h: len(set(h["speakers"]) & set(uuids)), default=None)
    return best if best and set(best["speakers"]) & set(uuids) else None


def name_house(name, uuids):
    with PROFILE_LOCK:
        items, now = load_houses(), house_of(uuids)
        if any(h["name"] == name and h != now for h in items):
            raise SendError("another house is already called %s" % name)
        old = next((h for h in items if h == now), None)
        if old:
            old["name"], old["speakers"] = name, sorted(set(old["speakers"]) | set(uuids))
        else:
            items.append({"name": name, "speakers": sorted(uuids)})
        store("houses.json", {"items": items})


def by_name(name):
    """Sorts "Room 2" before "Room 10"."""
    return [(0, int(p), "") if p.isdecimal() else (1, 0, p.casefold()) for p in re.split(r"([0-9]+)", name)]


def targets_for(rooms):
    """The "Send to" buttons for the house this Mac is in now: every room, the user's groups, then single rooms."""
    out = [{"kind": "all", "label": "All", "rooms": rooms}] if len(rooms) > 1 else []
    for g in load_groups():
        if set(g["rooms"]) <= set(rooms):
            out.append({"kind": "group", "label": " + ".join(g["rooms"]), "rooms": g["rooms"]})
    return out + [{"kind": "room", "label": n, "rooms": [n]} for n in rooms]


def live_levels():
    """What the app draws: every group with its state, master level and room levels."""
    rooms, addr, groups = live_system()
    name = {u: n for n, u in rooms.items()}
    out = []
    for c, members in groups.items():
        state, uri = transport(addr[c])
        levels = []
        for u in sorted(members, key=lambda u: by_name(name[u])):
            vol, muted = level_of(addr[u])
            levels.append({"name": name[u], "volume": vol, "muted": muted, "pair": bool(HALVES.get(u))})
        master = number(soap(addr[c], GRC, "GetGroupVolume", "<InstanceID>0</InstanceID>"), "CurrentVolume")
        out.append({"id": c, "lead": name.get(c, ""), "state": state, "source": source_of(uri), "volume": master, "rooms": levels})
    out.sort(key=lambda g: (g["state"] != "PLAYING", g["source"] != "Spotify", -len(g["rooms"]), g["id"]))
    trouble = ""
    try:
        targets = targets_for(sorted(rooms, key=by_name))
    except SendError as e:
        targets, trouble = [{"kind": "room", "label": n, "rooms": [n]} for n in sorted(rooms, key=by_name)], str(e)
    try:
        saved = load_profiles()
    except SendError as e:
        saved, trouble = [], trouble or str(e)
    try:
        house = (house_of(rooms.values()) or {}).get("name", "")
    except SendError as e:
        house, trouble = "", trouble or str(e)
    return {"house": house, "groups": out, "targets": targets, "profiles": saved, "files_error": trouble,
            "stream_note": STREAM_NOTE[0] if time.time() - STREAM_NOTE[1] < 600 else ""}


def handle(q):
    cmd = q.get("cmd")
    BUDGET.end = time.time() + {"levels": 12, "health": 22}.get(cmd, 90)   # whatever the speakers do, a thread ends
    if cmd == "levels":
        return live_levels()
    if cmd == "health":
        d = collect()
        return {k: d[k] for k in ("level", "problems", "warnings", "rows", "running", "local", "seen", "members",
                                  "stoppable")}
    if cmd == "send":
        do_send([str(n) for n in q["rooms"]])
        if SEND_ERROR:
            raise SendError(SEND_ERROR)
        return {}
    if cmd in ("stream-open", "stream-start", "stream-stop"):
        return do_stream(cmd, q)
    if cmd == "stop":
        if not do_stop(q["ip"]):
            raise SendError("The speaker did not stop")
        return {}
    if cmd == "restart-spotify":
        do_restart_spotify()
        return {}
    if cmd in ("profile-save", "profile-delete"):
        name, names = clean(q["name"]), sorted(q["rooms"])
        if not name:
            raise SendError("a profile needs a name")
        with PROFILE_LOCK:
            items = load_profiles()
            keep = [p for p in items if not (p["name"] == name and sorted(p["levels"]) == names)]
            if cmd == "profile-save":                      # same name, same rooms = updated with the levels now
                rooms, addr, _ = live_system()
                levels = {n: level_of(addr[rooms[n]])[0] for n in names if n in rooms}
                if len(levels) != len(names) or None in levels.values():
                    raise SendError("a speaker did not report its level, nothing saved")
                at = next((i for i, p in enumerate(items) if p not in keep), len(keep))
                keep.insert(at, {"name": name, "levels": levels})
            store("levels.json", {"items": keep})
        log("ACTION %s %s (%s)" % (cmd, name, ", ".join(names)))
        return {}
    rooms, addr, groups = live_system()
    if cmd in ("group-save", "group-delete"):
        names = sorted({str(n) for n in q["rooms"]})
        if cmd == "group-save" and (len(names) < 2 or not set(names) <= set(rooms)):
            raise SendError("a group needs two or more of the rooms here")
        with PROFILE_LOCK:
            items = [g for g in load_groups() if sorted(g["rooms"]) != names]
            store("groups.json", {"items": items + ([{"rooms": names}] if cmd == "group-save" else [])})
        log("ACTION %s %s" % (cmd, " + ".join(names)))
        return {}
    if cmd == "house-name":
        name = clean(q["name"])[:30]
        if not name:
            raise SendError("a house needs a name")
        name_house(name, list(rooms.values()))
        log("ACTION house-name %s" % name)
        return {}
    if cmd == "profile-apply":
        names = sorted(q["rooms"])
        p = next((p for p in load_profiles() if p["name"] == q["name"] and sorted(p["levels"]) == names), None)
        if not p:
            raise SendError("that profile no longer exists")
        bad = [n for n, v in p["levels"].items() if n not in rooms or not set_level(addr[rooms[n]], v, True)]
        log("ACTION profile-apply %s -> %s" % (p["name"], "FAILED " + ", ".join(bad) if bad else "ok"))
        if bad:
            raise SendError("%s did not take the level" % ", ".join(bad))
        return {}
    if cmd == "volume":
        if q["room"] not in rooms or not set_level(addr[rooms[q["room"]]], q["value"], q.get("unmute", False)):
            raise SendError("%s did not take the level" % q["room"])
        return {}
    if cmd in ("group-snapshot", "group-volume"):
        c, inst = q["group"], "<InstanceID>0</InstanceID>"
        if c not in groups:
            raise SendError("the group just changed, try again")
        if cmd == "group-snapshot":                        # Sonos keeps the balance as of this moment
            ok = "SnapshotGroupVolumeResponse" in soap(addr[c], GRC, "SnapshotGroupVolume", inst)
        else:
            value = int(q["value"])
            if not 0 <= value <= 100:
                raise SendError("volume must be 0 to 100")
            ok = "SetGroupVolumeResponse" in soap(addr[c], GRC, "SetGroupVolume",
                                                  inst + "<DesiredVolume>%d</DesiredVolume>" % value)
        if not ok:
            raise SendError("the group did not take the level")
        return {}
    raise SendError("unknown command: %s" % cmd)


def serve():
    """One JSON request per line, one JSON answer per line with the same id. Each runs in its own thread, so a
    14 s send never blocks a slider; the app keeps slider writes in order by having one under way at a time."""
    global TELL
    try:                                                   # no debugger may look into this process: it handles the sound
        ctypes.CDLL(None).ptrace(31, 0, None, 0)           # PT_DENY_ATTACH
    except (OSError, AttributeError):
        pass
    out, gate = sys.stdout, threading.Lock()

    def tell(d):
        with gate:
            try:
                out.write(json.dumps(d) + "\n")
                out.flush()
            except (OSError, ValueError):
                pass                                       # the app is gone
    TELL = tell

    def work(q):
        try:
            ans = {"id": q.get("id"), "ok": True, "data": handle(q)}
        except SendError as e:
            ans = {"id": q.get("id"), "ok": False, "error": str(e)}
        except Exception as e:
            log("ERROR serve %s: %r" % (q.get("cmd"), e))
            ans = {"id": q.get("id"), "ok": False, "error": "%s (%s)" % (type(e).__name__, q.get("cmd"))}
        tell(ans)

    for line in sys.stdin:                                 # ends when the app goes away
        try:
            q = json.loads(line)
        except ValueError:
            continue
        if not isinstance(q, dict):
            continue
        if q.get("cmd") == "audio":                        # here and not in a thread: the order matters
            try:
                if STREAM:
                    STREAM.push(base64.b64decode(q["data"]))
            except (KeyError, TypeError, ValueError) as e:
                log("ERROR audio: %r" % e)
            continue
        # not a daemon: quitting the app mid-send lets the move finish
        threading.Thread(target=work, args=(q,), daemon=q.get("cmd") != "send").start()
    if STREAM:
        STREAM.close("")                                   # the app quit: no speaker keeps a dead stream
    return 0


def main(argv):
    os.umask(0o077)                                        # what this writes is for this user only
    cmd, rooms = (argv + [""])[1], argv[2:]
    try:
        if cmd == "serve":
            return serve()
        if cmd == "json":
            print(json.dumps(collect(), indent=1, ensure_ascii=False))
            return 0
        if cmd == "plan" and rooms:
            return plan(rooms)
        if cmd == "send" and rooms:
            print(do_send(rooms))
            return 1 if SEND_ERROR else 0
    except SendError as e:
        sys.stderr.write("%s\n" % e)
        return 1
    sys.stderr.write(__doc__ or "")
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))
