"""What a hostile device on the network can try, and what must come of it: nothing."""
import http.client
import io
import os
import socket
import stat
import sys
import threading
import time
import unittest

from fake_sonos import Home, connect, load_engine, workspace


class Attack(unittest.TestCase):
    def setUp(self):
        self.box = workspace()
        self.addCleanup(self.box.cleanup)
        self.e = load_engine(self.box.name)
        self.home = Home("Kitchen", "Office")
        self.addCleanup(self.home.close)
        connect(self.e, self.home)
        self.ip = self.home["Kitchen"].ip


class Answers(Attack):
    """A device that claims to be a speaker and answers with something else."""

    def raw(self, *parts, wait=0.0):
        def answer(h):
            try:
                for p in parts:
                    h.wfile.write(p)
                    h.wfile.flush()
                    time.sleep(wait)
            except OSError:
                pass
            h.close_connection = True
        self.home["Kitchen"].answer = answer

    def test_redirect_is_not_followed(self):
        self.raw(b"HTTP/1.1 302 Found\r\nLocation: http://192.168.77.12:1400/secret\r\nContent-Length: 0\r\n\r\n")
        self.assertIsNone(self.e.spotify_info(self.ip))
        self.assertEqual(self.home["Office"].calls, [])

    def test_endless_answer(self):
        self.raw(b"HTTP/1.1 200 OK\r\n\r\n", *[b"x" * 100000] * 30)
        self.assertEqual(self.e.fetch(self.ip, "/"), "")

    def test_answer_that_drips(self):
        self.raw(b"HTTP/1.1 200 OK\r\n\r\n", *[b"x"] * 60, wait=0.2)
        t = time.time()
        self.assertEqual(self.e.fetch(self.ip, "/", timeout=1), "")
        self.assertLess(time.time() - t, 3)

    def test_headers_that_drip(self):
        self.raw(b"HTTP/1.1 200 OK\r\n", *[b"X-A: b\r\n"] * 60, wait=0.2)
        t = time.time()
        self.assertEqual(self.e.fetch(self.ip, "/", timeout=1), "")
        self.assertLess(time.time() - t, 3)

    def test_not_http_at_all(self):
        for junk in (b"", b"\x00" * 500, b"HTTP/9 zzz\r\n\r\n", b"HTTP/1.1 200 OK\r\nContent-Length: -5\r\n\r\nabc"):
            self.raw(junk)
            self.e.fetch(self.ip, "/", timeout=1)          # no exception is the test
            self.assertEqual(self.e.topology(self.ip), [])

    def test_strange_json(self):
        for body in (b"[]", b"null", b"[" * 100000, b'{"status": {"a": 1}}', b"\xff\xfe"):
            self.home["Kitchen"].spotify = body
            d = self.e.spotify_info(self.ip)
            self.assertTrue(d is None or isinstance(d, dict))
        self.e.mac_spotify = lambda: (True, False)
        self.home["Kitchen"].spotify = b'{"status": "x\\n\\u001b[31m", "spotifyError": []}'
        self.assertFalse([c for p in self.e.collect()["problems"] for c in p if not c.isprintable()])


class Topology(Attack):
    """Lies about which speakers there are."""

    def told(self, xml):
        self.home.xml = xml
        return self.e.topology(self.ip)

    def member(self, uuid="RINCON_A", location="http://192.168.77.11:1400/x", name="N", lead=None):
        return self.told('<Z><ZoneGroup Coordinator="%s"><ZoneGroupMember UUID="%s" Location="%s" ZoneName="%s"/></ZoneGroup></Z>'
                         % (lead or uuid, uuid, location, name))

    def test_entity_bomb(self):
        self.assertEqual(self.told('<!DOCTYPE z [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;">]><z>&b;</z>'), [])
        self.assertIsNone(self.e.parse('<!DOCTYPE z SYSTEM "file:///etc/passwd"><z/>'))

    def test_addresses_outside_the_home(self):
        self.assertEqual(len(self.member()), 1)
        for host in ("8.8.8.8", "127.0.0.1", "0.0.0.0", "224.0.0.1", "999.1.1.1", "100.64.0.1", "example.com", "192.168.77.11@8.8.8.8"):
            self.assertEqual(self.member(location="http://%s:1400/x" % host), [], host)
            self.assertEqual(self.e.fetch(host, "/"), "")
            self.assertFalse(self.e.reachable(host))

    def test_ids_that_carry_xml(self):
        self.assertEqual(self.member(uuid="RINCON_A&lt;/CurrentURI&gt;"), [])
        self.assertEqual(self.member(uuid="RINCON_A", lead="RINCON_B"), [])

    def test_too_many(self):
        many = "".join('<ZoneGroupMember UUID="RINCON_%d" Location="http://192.168.77.11:1400/" ZoneName="N"/>' % i for i in range(3000))
        self.assertEqual(self.told('<Z><ZoneGroup Coordinator="RINCON_0">%s</ZoneGroup></Z>' % many), [])

    def test_names_are_cleaned(self):
        g = self.member(name="A&#10;B&#x202E;" + "x" * 5000)
        name = g[0]["members"][0]["name"]
        self.assertTrue(name.isprintable())
        self.assertLessEqual(len(name), 80)

    def test_deep_and_slow_xml(self):
        t = time.time()
        self.told("<a>" * 100000)
        self.told("<ZoneGroup " * 80000)
        self.told("<Z>" + "<ZoneGroup><ZoneGroupMember>" * 10000 + "</ZoneGroupMember></ZoneGroup>" * 10000 + "</Z>")
        self.assertLess(time.time() - t, 15)

    def test_this_mac_is_no_speaker(self):
        """Another program here could change the cache, answer on port 1400 and be sent the Mac's sound."""
        self.e.own_address = lambda ip: "192.168.77.11"    # this Mac has the address the answer claims for a speaker
        self.assertEqual(self.member(), [])
        self.assertFalse(self.e.reachable("192.168.77.11"))
        self.assertEqual(self.e.fetch("192.168.77.11", "/"), "")
        self.assertEqual(self.e.load_last()["members"], {})
        self.assertIsNone(self.e.find_speaker())

    def test_own_address_is_seen_as_own(self):
        engine = load_engine(self.box.name)
        mine = engine.real_own_address("192.168.77.11")
        if not mine:
            self.skipTest("no network")
        engine.own_address = engine.real_own_address
        self.assertEqual(engine.own_address(mine), mine)
        self.assertFalse(engine.can_be_speaker(mine))

    def test_slow_speakers_do_not_pile_up_work(self):
        self.home.xml = "<Z>%s</Z>" % "".join(
            '<ZoneGroup Coordinator="RINCON_%d"><ZoneGroupMember UUID="RINCON_%d" Location="http://192.168.77.11:1400/" '
            'ZoneName="R%d"/></ZoneGroup>' % (i, i, i) for i in range(64))
        real, clock = self.e.soap, [0.0]

        def slow(ip, svc, action, args="", timeout=3):     # every answer but the list takes 3 pretend seconds
            if action != "GetZoneGroupState":
                clock[0] += 3
            return real(ip, svc, action, args, timeout)
        self.e.soap = slow
        now = time.time
        self.e.time = type("T", (), dict(vars(time), time=staticmethod(lambda: now() + clock[0])))
        calls = self.home["Kitchen"].calls
        del calls[:]
        self.e.handle({"cmd": "levels"})
        self.assertLess(len(calls), 10)

    def test_a_damaged_cache_names_no_strange_address(self):
        self.e.store("speakers.json", {"members": {"RINCON_A": {"name": "x", "ip": "8.8.8.8"}}})
        self.assertEqual(self.e.load_last()["members"], {})


class Stream(Attack):
    """The web server that is open while the Mac's sound plays on the speakers."""

    def setUp(self):
        super().setUp()
        self.e.SPEAKERS = {"127.0.0.1"}                    # the pretend speakers call from here
        real = self.e.socket.socket

        class Local(real):                                 # "the address this Mac uses towards that speaker"
            def connect(me, to):
                return super().connect(("127.0.0.1", 9) if to[0].startswith("192.168.77.") else to)
        self.e.socket = type("S", (), dict(vars(socket), socket=Local))
        self.addCleanup(setattr, self.e, "socket", socket)
        self.e.topology(self.ip)
        self.e.SPEAKERS = self.e.SPEAKERS | {"127.0.0.1"}
        keep = self.e.topology

        def topology(ip):
            try:
                return keep(ip)
            finally:
                self.e.SPEAKERS = self.e.SPEAKERS | {"127.0.0.1"}
        self.e.topology = topology
        self.e.can_be_speaker = lambda ip: True
        self.told = []
        self.e.TELL = self.told.append
        self.name = self.e.handle({"cmd": "stream-open"})["stream"]
        self.e.STREAM.push(b"fLaC-header")
        self.addCleanup(lambda: self.e.STREAM and self.e.STREAM.close(""))
        self.e.handle({"cmd": "stream-start", "group": self.home["Kitchen"].uuid})
        self.where = self.e.STREAM.http.server_address

    def get(self, path, method="GET"):
        c = http.client.HTTPConnection(*self.where, timeout=5)
        self.addCleanup(c.close)
        c.request(method, path)
        return c.getresponse()

    def test_plays(self):
        self.assertEqual(self.home.heard, b"fLaC")
        self.assertEqual(self.home["Kitchen"].state, "PLAYING")

    def test_wrong_names(self):
        for p in ("/", "/mac-sound-0000000000000000.flac", "/../../etc/passwd", self.e.STREAM.name + "?x", "/%2e%2e/"):
            r = self.get(p)
            self.assertEqual(r.status, 404, p)
            self.assertNotIn("Python", r.getheader("Server"))
        for method in ("POST", "PUT", "DELETE", "OPTIONS"):
            self.assertEqual(self.get(self.e.STREAM.name, method).status, 501)

    def test_a_device_that_is_no_speaker_gets_nothing(self):
        self.e.SPEAKERS = set()
        s = socket.create_connection(self.where, timeout=5)
        self.addCleanup(s.close)
        try:
            s.sendall(b"GET %s HTTP/1.1\r\n\r\n" % self.e.STREAM.name.encode())
            self.assertEqual(s.recv(100), b"")
        except ConnectionError:
            pass

    def test_a_program_on_this_mac_gets_nothing(self):
        self.e.can_be_speaker = lambda ip: ip != "127.0.0.1"          # even when its address is on the list
        s = socket.create_connection(self.where, timeout=5)
        self.addCleanup(s.close)
        try:
            s.sendall(b"GET %s HTTP/1.1\r\n\r\n" % self.name.encode())
            self.assertEqual(s.recv(100), b"")
        except ConnectionError:
            pass

    def test_no_door_for_the_sound_on_disk(self):
        self.assertEqual(sorted(os.listdir(self.e.DATA)), ["speakers.json"])

    def test_many_connections(self):
        before = threading.active_count()
        held = [socket.create_connection(self.where, timeout=5) for _ in range(100)]
        time.sleep(1)
        self.assertLessEqual(threading.active_count() - before, self.e.LISTENERS)
        for s in held:
            s.close()
        time.sleep(1)
        self.assertEqual(self.get("/").status, 404)        # and it answers again

    def test_closing_leaves_nothing_open(self):
        self.e.handle({"cmd": "stream-stop"})
        self.assertEqual(self.told, [{"event": "stream-ended", "stream": self.name}])
        with self.assertRaises(OSError):
            socket.create_connection(self.where, timeout=1)
        self.assertEqual(self.home["Kitchen"].state, "STOPPED")

    def test_play_on_the_speaker_afterwards(self):
        """25 Dec: the speaker still had the ended stream, and its own play button made it search for it."""
        self.e.handle({"cmd": "stream-stop"})
        self.assertNotIn("mac-sound", self.home["Kitchen"].uri)
        self.home["Kitchen"].do("Play", "")
        self.assertNotEqual(self.home["Kitchen"].state, "TRANSITIONING")

    def test_a_room_that_is_left_forgets_the_stream(self):
        self.e.handle({"cmd": "send", "rooms": ["Office"]})
        self.assertNotIn("mac-sound", self.home["Kitchen"].uri)
        self.assertEqual((self.home["Office"].state, "mac-sound" in self.home["Office"].uri), ("PLAYING", True))


class Files(Attack):
    def test_only_this_user_can_read_them(self):
        old = os.umask(0o022)
        self.addCleanup(os.umask, old)
        self.e.main(["engine", "json-is-not-a-command"])   # main sets the umask
        self.e.store("levels.json", {"items": []})
        self.e.log("x")
        for p in (self.e.DATA, self.e.path("levels.json"), self.e.LOG):
            self.assertEqual(stat.S_IMODE(os.stat(p).st_mode) & 0o077, 0, p)

    def test_the_engine_locks_debuggers_out_first(self):
        asked = []
        lib = type("Lib", (), {"ptrace": staticmethod(lambda *a: asked.append(a))})
        self.e.ctypes = type("C", (), {"CDLL": staticmethod(lambda name: lib)})
        self.e.sys = type("S", (), {"stdin": iter(()), "stdout": io.StringIO(), "stderr": sys.stderr})
        self.assertEqual(self.e.serve(), 0)
        self.assertEqual(asked[0][0], 31)                  # PT_DENY_ATTACH

    def test_log_is_one_line_and_stays_small(self):
        self.e.LOG_LIMIT = 2000
        for _ in range(200):
            self.e.log("a\nFAKE LINE")
        with open(self.e.LOG) as f:
            self.assertFalse([l for l in f if l.startswith("FAKE")])
        self.assertLess(os.path.getsize(self.e.LOG), 3000)


if __name__ == "__main__":
    unittest.main()
