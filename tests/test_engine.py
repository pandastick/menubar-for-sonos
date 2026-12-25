"""What the engine does, against pretend speakers. Run: python3 -m unittest discover -s tests"""
import json
import os
import subprocess
import sys
import threading
import unittest

from fake_sonos import ENGINE, Home, Speaker, connect, load_engine, workspace


class Case(unittest.TestCase):
    rooms = ("Kitchen", "Bedroom*", "Office")

    def setUp(self):
        self.box = workspace()
        self.addCleanup(self.box.cleanup)
        self.e = load_engine(self.box.name)
        self.home = Home(*self.rooms)
        self.addCleanup(self.home.close)
        connect(self.e, self.home)

    def ask(self, cmd, **args):
        return self.e.handle(dict(args, cmd=cmd))


class Levels(Case):
    def test_shows_rooms_and_pairs(self):
        d = self.ask("levels")
        rooms = {r["name"]: r for g in d["groups"] for r in g["rooms"]}
        self.assertEqual(sorted(rooms), ["Bedroom", "Kitchen", "Office"])
        self.assertTrue(rooms["Bedroom"]["pair"])
        self.assertEqual(rooms["Kitchen"]["volume"], 31)
        self.assertEqual([t["label"] for t in d["targets"]], ["All", "Bedroom", "Kitchen", "Office"])

    def test_volume_and_limits(self):
        self.ask("volume", room="Kitchen", value=7)
        self.assertEqual(self.home["Kitchen"].volume, 7)
        for bad in (-1, 101):
            with self.assertRaises(self.e.SendError):
                self.ask("volume", room="Kitchen", value=bad)
        with self.assertRaises(self.e.SendError):
            self.ask("volume", room="Cellar", value=5)

    def test_saved_levels(self):
        self.ask("profile-save", name="Quiet", rooms=["Kitchen", "Office"])
        self.home["Kitchen"].volume = 90
        self.ask("profile-apply", name="Quiet", rooms=["Office", "Kitchen"])
        self.assertEqual(self.home["Kitchen"].volume, 31)
        self.assertEqual(len(self.ask("levels")["profiles"]), 1)
        self.ask("profile-delete", name="Quiet", rooms=["Kitchen", "Office"])
        self.assertEqual(self.ask("levels")["profiles"], [])

    def test_damaged_file_is_never_overwritten(self):
        for name in ("levels.json", "groups.json", "houses.json"):
            with open(self.e.path(name), "w") as f:
                f.write("{broken")
        self.assertIn("cannot be read", self.ask("levels")["files_error"])
        for cmd, args in (("profile-save", {"name": "x", "rooms": ["Kitchen"]}),
                          ("group-save", {"rooms": ["Kitchen", "Office"]}), ("house-name", {"name": "x"})):
            with self.assertRaises(self.e.SendError):
                self.ask(cmd, **args)
        with open(self.e.path("levels.json")) as f:
            self.assertEqual(f.read(), "{broken")

    def test_groups(self):
        self.ask("group-save", rooms=["Office", "Kitchen"])
        self.ask("group-save", rooms=["Kitchen", "Office"])         # the same one again
        made = [t for t in self.ask("levels")["targets"] if t["kind"] == "group"]
        self.assertEqual([t["label"] for t in made], ["Kitchen + Office"])
        for bad in (["Kitchen"], ["Kitchen", "Cellar"]):
            with self.assertRaises(self.e.SendError):
                self.ask("group-save", rooms=bad)
        self.ask("group-delete", rooms=["Kitchen", "Office"])
        self.assertFalse([t for t in self.ask("levels")["targets"] if t["kind"] == "group"])

    def test_house_name(self):
        self.assertEqual(self.ask("levels")["house"], "")
        self.ask("house-name", name="Lake\n")
        self.assertEqual(self.ask("levels")["house"], "Lake")


class Send(Case):
    def test_group_when_nothing_plays(self):
        self.ask("send", rooms=["Kitchen", "Bedroom"])
        self.assertEqual(self.home.rooms_of("Kitchen"), ["Bedroom", "Kitchen"])

    def test_music_moves_along(self):
        self.home["Kitchen"].state, self.home["Kitchen"].uri = "PLAYING", "x-sonos-vli:1,spotify:x"
        self.ask("send", rooms=["Bedroom"])
        self.assertEqual(self.home.rooms_of("Bedroom"), ["Bedroom"])
        self.assertEqual(self.home["Bedroom"].lead.state, "PLAYING")
        self.assertIn(",spotify:", self.home["Bedroom"].uri)

    def test_add_a_room_to_what_plays(self):
        self.home["Office"].state, self.home["Office"].uri = "PLAYING", "x-sonos-vli:1,spotify:x"
        self.ask("send", rooms=["Office", "Bedroom"])
        self.assertEqual(self.home.rooms_of("Office"), ["Bedroom", "Office"])
        self.assertEqual(self.home["Office"].state, "PLAYING")

    def test_unknown_room_is_said_and_cleared(self):
        with self.assertRaisesRegex(self.e.SendError, "Cellar is not on the network"):
            self.ask("send", rooms=["Cellar"])
        self.ask("send", rooms=["Office"])

    def tv(self):
        self.home["Office"].state = "PLAYING"
        self.home["Office"].uri = "x-sonos-htastream:%s:spdif" % self.home["Office"].uuid

    def test_the_tv_keeps_its_sound(self):
        """25 Dec: a room was picked while only the TV played. The engine tried to move the TV's sound and silenced it."""
        self.tv()
        self.ask("send", rooms=["Kitchen"])
        self.assertEqual(self.home["Office"].state, "PLAYING")
        self.assertEqual(self.home.rooms_of("Office"), ["Office"])
        self.assertNotEqual(self.home["Kitchen"].state, "PLAYING")

    def test_a_room_can_join_the_tv(self):
        self.tv()
        self.ask("send", rooms=["Kitchen", "Office"])
        self.assertEqual(self.home.rooms_of("Office"), ["Kitchen", "Office"])
        self.assertEqual((self.home["Kitchen"].lead, self.home["Office"].state), (self.home["Office"], "PLAYING"))

    def test_a_room_can_leave_the_tv(self):
        self.tv()
        self.ask("send", rooms=["Kitchen", "Office"])
        self.ask("send", rooms=["Kitchen"])
        self.assertEqual((self.home.rooms_of("Kitchen"), self.home["Office"].state), (["Kitchen"], "PLAYING"))

    def test_music_goes_before_the_tv(self):
        self.tv()
        self.home["Bedroom"].state, self.home["Bedroom"].uri = "PLAYING", "x-sonosapi-stream:radio"
        self.ask("send", rooms=["Kitchen", "Office"])
        self.assertEqual(self.home.rooms_of("Kitchen"), ["Kitchen", "Office"])
        self.assertIn("radio", self.home["Kitchen"].lead.uri)

    def test_stop_only_known_speakers(self):
        self.ask("health")
        self.home["Kitchen"].state = "PLAYING"
        self.ask("stop", ip=self.home["Kitchen"].ip)
        self.assertEqual(self.home["Kitchen"].state, "STOPPED")
        with self.assertRaises(self.e.SendError):
            self.ask("stop", ip="192.168.77.200")


class Homes(unittest.TestCase):
    def setUp(self):
        self.box = workspace()
        self.addCleanup(self.box.cleanup)
        self.e = load_engine(self.box.name)

    def home(self, *rooms, first=11):
        h = Home(*rooms, first=first)
        self.addCleanup(h.close)
        return h

    def test_no_speakers(self):
        with self.assertRaisesRegex(self.e.SendError, "no speaker answers"):
            self.e.handle({"cmd": "levels"})
        self.assertEqual(self.e.handle({"cmd": "health"})["level"], "red")

    def test_one_speaker(self):
        connect(self.e, self.home("Kitchen"))
        d = self.e.handle({"cmd": "levels"})
        self.assertEqual([t["label"] for t in d["targets"]], ["Kitchen"])     # no "All" for one room

    def test_two_rooms_with_one_name(self):
        connect(self.e, self.home("Kitchen", "Kitchen"))
        d = self.e.handle({"cmd": "levels"})
        self.assertEqual(sorted(r["name"] for g in d["groups"] for r in g["rooms"]), ["Kitchen", "Kitchen 2"])

    def test_names_that_could_confuse(self):
        names = ("Mum & Dad", 'A "<b>" + C', "all", "Küche 🎧")
        h = self.home(*names)
        connect(self.e, h)
        self.assertEqual(sorted(t["label"] for t in self.e.handle({"cmd": "levels"})["targets"] if t["kind"] == "room"), sorted(names))
        self.e.handle({"cmd": "send", "rooms": ['A "<b>" + C', "all"]})
        self.assertEqual(h.rooms_of("all"), ['A "<b>" + C', "all"])

    def test_order_of_numbered_rooms(self):
        connect(self.e, self.home("Room 10", "Room 2", "room 1", "7", "Büro"))
        self.assertEqual([t["label"] for t in self.e.handle({"cmd": "levels"})["targets"]], ["All", "7", "Büro", "room 1", "Room 2", "Room 10"])

    def test_a_boost_is_not_a_room(self):
        h = self.home("Kitchen")
        h.add(Speaker(h, 30, "BOOST", hidden=True, bridge=True))
        connect(self.e, h)
        self.assertEqual(self.e.handle({"cmd": "health"})["members"], 1)

    def test_two_systems_on_one_network(self):
        mine, other = self.home("Kitchen", "Office"), self.home("Attic", first=40)
        connect(self.e, mine, other)
        self.e.speakers_seen = lambda: {s.mac for h in (mine, other) for s in h.speakers}
        self.e.resolve = lambda mac: next(s.ip for h in (mine, other) for s in h.speakers if s.mac == mac)
        for _ in range(3):
            self.assertEqual(self.e.handle({"cmd": "health"})["members"], 2)
            self.assertEqual(len(self.e.handle({"cmd": "levels"})["targets"]), 3)

    def test_another_house(self):
        connect(self.e, self.home("Kitchen", "Office"))
        self.e.handle({"cmd": "health"})
        there = self.home("Salon", "Chambre", first=60)
        where = {s.ip: s.http.server_address for s in there.speakers}
        self.e.endpoint = lambda ip: where.get(ip, ("127.0.0.1", 9))
        self.e.speakers_seen = lambda: {s.mac for s in there.speakers}
        self.e.resolve = lambda mac: next(s.ip for s in there.speakers if s.mac == mac)
        d = self.e.handle({"cmd": "health"})
        self.assertEqual((d["level"], d["problems"]), ("ok", []))
        self.assertEqual(self.e.handle({"cmd": "levels"})["targets"][1]["label"], "Chambre")

    def test_a_speaker_that_drops_out(self):
        h = self.home("Kitchen", "Office")
        connect(self.e, h)
        self.e.handle({"cmd": "health"})
        h.speakers.pop().http.shutdown()
        self.assertIn("Office has dropped out", " ".join(self.e.handle({"cmd": "health"})["problems"]))

    def test_spotify_counts_only_while_it_is_open(self):
        h = self.home("Kitchen")
        connect(self.e, h)
        self.e.speakers_seen = lambda: {h.speakers[0].mac}
        h.speakers[0].spotify = b'{"status": 203}'
        self.assertEqual(self.e.handle({"cmd": "health"})["level"], "ok")
        self.e.mac_spotify = lambda: (True, False)
        self.assertEqual(self.e.handle({"cmd": "health"})["level"], "red")


class Program(unittest.TestCase):
    """The engine as the app starts it: source on stdin, then JSON lines."""

    def test_serve(self):
        with workspace() as box:
            with open(ENGINE, "rb") as f:
                src = f.read()
            code = "import sys; exec(compile(sys.stdin.buffer.read(%d), 'engine', 'exec'))" % len(src)
            p = subprocess.Popen([sys.executable, "-I", "-B", "-X", "utf8", "-c", code, "serve"], stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, env={"HOME": box, "PATH": "/usr/bin:/bin"})
            with p:
                p.stdin.write(src + b'nonsense\n[1]\n{"cmd":"audio"}\n{"cmd":"audio","data":"%"}\n'
                              b'{"id":1,"cmd":"stream-start","group":"x"}\n{"id":2,"cmd":"stream-stop"}\n')
                p.stdin.flush()
                answers = {a["id"]: a for a in (json.loads(p.stdout.readline()) for _ in range(2))}
                p.stdin.close()
                self.assertEqual(p.wait(20), 0)
            self.assertTrue(answers[2]["ok"])
            self.assertFalse(answers[1]["ok"])


if __name__ == "__main__":
    unittest.main()
