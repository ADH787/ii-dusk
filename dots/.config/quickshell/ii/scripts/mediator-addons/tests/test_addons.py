"""The bundled add-ons against stand-ins for the sites: python3 -m unittest discover -s tests"""
import base64
import http.server
import importlib.machinery
import json
import os
import subprocess
import sys
import tempfile
import threading
import types
import unittest
import urllib.parse

ADDONS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True


def module(name):
    loader = importlib.machinery.SourceFileLoader(name.replace("-", "_"), os.path.join(ADDONS, name))
    loaded = types.ModuleType(loader.name)
    loader.exec_module(loaded)
    return loaded


def ask(name, verb, request, **env):
    done = subprocess.run([os.path.join(ADDONS, name), verb], input=json.dumps(request), capture_output=True,
                          text=True, timeout=60, env=dict(os.environ, **env))
    return done.returncode, json.loads(done.stdout)


vidy = module("vidy")


def encrypt(body, seed, media_id):
    raw = vidy.MAGIC + json.dumps(body).encode()
    return base64.urlsafe_b64encode(bytes(a ^ b for a, b in zip(raw, vidy.keystream(seed, media_id, len(raw))))).decode().rstrip("=")


def playlist(name):
    """What a link serves, going by its name: `dash…`, `junk…`, `master-720-360`, `p360`
    (one quality, read from its segment) or anything else (quality unreadable)."""
    kind, _, rest = name.partition("-")
    if kind == "junk":
        return "<html>no</html>"
    if kind in ("dash", "locked"):
        return manifest(locked=kind == "locked")
    if kind == "master":
        return "#EXTM3U\n" + "".join(
            f"#EXT-X-STREAM-INF:BANDWIDTH={int(h) * 4000},RESOLUTION={int(h) * 16 // 9}x{h}\n{h}.m3u8\n"
            for h in rest.split("-"))
    if kind[:1] == "p" and kind[1:].isdigit():
        height = int(kind[1:])
        return f"#EXTM3U\n#EXTINF:4,\n/segment/{height * 16 // 9}x{height}\n"
    return "#EXTM3U\n"


def manifest(locked=False):
    def track(name, extra=""):
        return (f'<Representation id="{name}" bandwidth="96000" {extra}><SegmentTemplate timescale="1000" '
                f'initialization="{name}/init.webm?t=1&amp;u=2" media="{name}/$Number%03d$.webm" startNumber="1">'
                '<SegmentTimeline><S t="0" d="6000" r="1"/><S d="2500"/></SegmentTimeline></SegmentTemplate></Representation>')
    video = "".join(track(f"v{h}", f'width="{w}" height="{h}"') for w, h in ((1920, 1080), (1280, 720), (864, 486)))
    sound = "".join(f'<AdaptationSet contentType="audio" lang="{lang}">{track("a-" + lang)}</AdaptationSet>'
                    for lang in ("ru", "en", "fr"))
    lock = '<ContentProtection schemeIdUri="urn:x"/>' if locked else ""
    return ('<?xml version="1.0"?><MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" '
            'mediaPresentationDuration="PT14.5S"><Period>'
            f'<AdaptationSet contentType="video">{lock}{video}</AdaptationSet>{sound}'
            '<AdaptationSet contentType="text"><Representation id="t"/></AdaptationSet></Period></MPD>')


class Site(http.server.BaseHTTPRequestHandler):
    """Cinemeta, the seed and the city mirrors in one."""
    status = 200
    sources = []
    asked = []
    down = ()
    by_city = {}
    base = ""

    def do_GET(self):
        Site.asked.append(self.path)
        path = urllib.parse.urlsplit(self.path).path
        if path.startswith("/meta/"):
            return self.reply(200, json.dumps({"meta": {"moviedb_id": 1396, "name": "A Show: Part 2", "releaseInfo": "2008-2013"}}))
        if Site.status != 200:
            return self.reply(Site.status, "no")
        if path == "/seed":
            return self.reply(200, '{"seed": "s33d"}')
        if path.startswith("/links/"):
            kind = path.rsplit("/", 1)[1]
            if kind == "gone":
                return self.reply(404, "no")
            return self.reply(200, playlist(kind))
        if path.startswith("/segment/"):
            return self.reply(200, path.rsplit("/", 1)[1].replace("x", ",") + "\n")
        city = path.split("/")[1]
        if city in Site.down:
            return self.reply(500, "no")
        if city in Site.by_city:
            listed = [{"url": f"{Site.base}/links/{name}", "quality": "Auto"} for name in Site.by_city[city]]
            return self.reply(200, encrypt({"sources": listed}, "s33d", 1396))
        return self.reply(200, encrypt({"sources": Site.sources}, "s33d", 1396))

    def reply(self, status, body):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


class Vidy(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{cls.server.server_port}"
        Site.base = base
        cls.tools = tempfile.TemporaryDirectory()
        probe = os.path.join(cls.tools.name, "ffprobe")
        with open(probe, "w") as f:
            f.write("#!/bin/sh\nhead -n 1\n")     # the fake segment says its own size
        os.chmod(probe, 0o755)
        cls.env = {"MEDIATOR_VIDY_API": base, "MEDIATOR_VIDY_SITE": base, "MEDIATOR_CINEMETA": base,
                   "MEDIATOR_FFPROBE": probe, "no_proxy": "127.0.0.1"}

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.tools.cleanup()

    def setUp(self):
        Site.status, Site.asked, Site.down, Site.by_city = 200, [], (), {}
        Site.sources = [{"url": f"{Site.base}/links/live", "quality": "1080p"}, {"url": "ftp://x/no"},
                        {"url": f"{Site.base}/links/other", "quality": "auto"}]

    def resolve(self, **request):
        with tempfile.TemporaryDirectory() as cache:
            request = {"kind": "series", "imdb": "tt1", "season": 2, "episode": 5, "cache_dir": cache, "deadline": 30, **request}
            return ask("vidy", "resolve", request, **self.env)

    def test_cipher_matches_the_site(self):
        # taken from the earlier Rust port, which was checked against the live client
        self.assertEqual(vidy.keystream("a-rotating-seed", 27205, 32).hex(),
                         "b200f2670518f5877d27261e62eb7817172c8ff557a8a5a711ec305c798506d9")

    def test_streams_and_request(self):
        Site.sources = [{"url": f"{Site.base}/links/p480"}, {"url": "ftp://x/no"}, {"url": f"{Site.base}/links/p1080"}]
        code, reply = self.resolve()
        self.assertEqual(code, 0, reply)
        self.assertEqual([s["quality"] for s in reply["streams"]], ["1080p", "480p"])
        self.assertTrue(reply["streams"][0]["referer"].endswith("/") and reply["streams"][0]["hls"])
        sources = next(p for p in Site.asked if "/sources?" in p)
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(sources).query)
        self.assertEqual((query["seasonId"], query["episodeId"], query["tmdbId"], query["title"]),
                         (["2"], ["5"], ["1396"], ["A Show: Part 2"]))

    def test_specials_stay_in_season_zero(self):
        self.resolve(season=0, episode=1)
        self.assertTrue(any("seasonId=0&episodeId=1&" in p for p in Site.asked), Site.asked)

    def test_rate_limit_stops_at_once(self):
        Site.status = 429
        code, reply = self.resolve()
        self.assertEqual(code, 1)
        self.assertIn("429", reply["error"])
        self.assertEqual(len([p for p in Site.asked if not p.startswith("/meta/")]), 1)

    def test_a_refused_seed_stops_at_once(self):
        Site.status = 403
        code, reply = self.resolve()
        self.assertEqual(code, 1)
        self.assertIn("HTTP 403", reply["error"])
        self.assertEqual(len([p for p in Site.asked if not p.startswith("/meta/")]), 1)

    def mirrors_asked(self):
        return [p.split("/")[1] for p in Site.asked if "/sources?" in p]

    def test_the_seed_is_asked_for_once(self):
        self.only(miami="junk", boise="p1080")
        code, reply = self.resolve()
        self.assertEqual(code, 0, reply)
        self.assertEqual(len([p for p in Site.asked if p.startswith("/seed")]), 1)

    def test_a_failing_backend_is_tried_on_every_mirror(self):
        Site.status = 500
        code, reply = self.resolve()
        self.assertEqual(code, 1)
        self.assertEqual(len([p for p in Site.asked if p.startswith("/seed")]), 18)
        self.assertIn("HTTP 500 x18", reply["error"])

    def test_nothing_listed(self):
        Site.sources = []
        code, reply = self.resolve(kind="movie")
        self.assertIn("no source for this title", reply["error"])
        self.assertEqual(len(self.mirrors_asked()), 18)

    def test_carries_on_until_a_link_plays(self):
        Site.sources = []
        Site.down = ("miami", "boise", "nashville", "chicago", "vegas")
        Site.by_city = {"reno": ["junk", "gone"], "oakland": [], "seattle": ["junk-2", "p1080", "also"]}
        code, reply = self.resolve()
        self.assertEqual(code, 0, reply)
        self.assertEqual([s["server"] for s in reply["streams"]], ["seattle#2"])
        self.assertEqual(self.mirrors_asked()[-1], "seattle")

    def test_skipped_links_are_passed_over(self):
        Site.sources = []
        Site.by_city = {"miami": ["p1080"], "chicago": ["p1080", "p1080"], "reno": ["p1080"]}
        reply = self.resolve(skip=["miami"])[1]
        self.assertEqual([s["server"] for s in reply["streams"]], ["chicago"])
        self.assertNotIn("miami", self.mirrors_asked())
        Site.asked = []
        reply = self.resolve(skip=["miami", "chicago", "chicago#2"])[1]
        self.assertEqual([s["server"] for s in reply["streams"]], ["reno"])
        self.assertEqual(self.mirrors_asked()[0], "vegas")

    def test_the_mirror_that_worked_is_asked_first(self):
        Site.sources = []
        Site.down = ("miami", "boise")
        Site.by_city = {"nashville": ["p1080"]}
        with tempfile.TemporaryDirectory() as cache:
            self.assertEqual(self.resolve(cache_dir=cache)[0], 0)
            Site.asked = []
            self.assertEqual(self.resolve(cache_dir=cache, episode=6)[0], 0)
            self.assertEqual(self.mirrors_asked(), ["nashville"])
            # when it stops working the others are all still there
            Site.asked, Site.by_city, Site.down = [], {"miami": ["p1080"]}, ()
            self.assertEqual(self.resolve(cache_dir=cache, episode=7)[0], 0)
            self.assertEqual(self.mirrors_asked(), ["nashville", "miami"])

    def test_only_unplayable_links(self):
        Site.sources = [{"url": f"{Site.base}/links/junk"}]
        code, reply = self.resolve()
        self.assertEqual(code, 1)
        self.assertIn("link is not a playlist x18", reply["error"])
        Site.sources = [{"url": f"{Site.base}/links/locked"}]
        self.assertIn("link is encrypted x18", self.resolve()[1]["error"])

    def only(self, **by_city):
        Site.sources, Site.by_city = [], {city: [name] for city, name in by_city.items()}

    def test_stops_at_the_wanted_quality(self):
        self.only(miami="p360", nashville="p720", reno="p1080")
        stream = self.resolve(quality="720")[1]["streams"][0]
        self.assertEqual((stream["server"], stream["height"], stream["quality"]), ("nashville", 720, "720p"))
        self.assertEqual(self.mirrors_asked()[-1], "nashville")

    def test_links_that_name_the_asked_quality_are_tried_first(self):
        video = module("vidy")
        links = [{"url": "https://h/v/index-s1080p-v1-a1.m3u8"}, {"url": "https://h/v/master.m3u8"},
                 {"url": "https://h/v/index-s480p-v1-a1.m3u8"}, {"url": "https://h/v/index-s720p-v1-a1.m3u8"}]
        self.assertEqual([video.named_height(s) for s in links], [1080, 0, 480, 720])
        self.assertEqual([video.named_height(s) for s in video.nearest_first(links, video.Want("480"))],
                         [480, 720, 1080, 0])
        self.assertEqual([video.named_height(s) for s in video.nearest_first(links, video.Want("720"))],
                         [720, 480, 1080, 0])
        self.assertEqual([video.named_height(s) for s in video.nearest_first(links, video.Want("lowest"))],
                         [480, 720, 1080, 0])

    def test_otherwise_takes_the_closest_of_a_few(self):
        self.only(miami="p360", boise="p720", nashville="p480", reno="p1080")
        reply = self.resolve(quality="best")[1]
        # three working mirrors are compared, so reno is never reached
        self.assertEqual([s["height"] for s in reply["streams"]], [720, 480, 360])
        self.assertEqual(self.mirrors_asked(), ["miami", "boise", "nashville"])
        self.only(miami="p1080", boise="p480")
        self.assertEqual(self.resolve(quality="720")[1]["streams"][0]["height"], 480)

    def test_looks_only_so_far_past_a_working_link(self):
        self.only(miami="p360")
        reply = self.resolve()[1]
        self.assertEqual(reply["streams"][0]["height"], 360)
        self.assertEqual(len(self.mirrors_asked()), 1 + vidy.EXTRA_MIRRORS)

    def test_a_playlist_with_several_qualities(self):
        self.only(miami="master-1080-720-360")
        stream = self.resolve(quality="720")[1]["streams"][0]
        self.assertEqual((stream["height"], stream["heights"], stream["bandwidth"]), (720, [1080, 720, 360], 2880000))
        self.assertNotIn("format", stream)

    def test_unreadable_quality_is_still_played(self):
        self.only(miami="good")
        stream = self.resolve()[1]["streams"][0]
        self.assertEqual((stream["height"], stream["quality"]), (0, "hls"))

    def test_a_manifest_becomes_a_list_of_pieces_for_the_player(self):
        self.only(miami="dash")
        with tempfile.TemporaryDirectory() as cache:
            stream = self.resolve(cache_dir=cache, quality="720")[1]["streams"][0]
            self.assertEqual((stream["format"], stream["height"], stream["heights"]), ("edl", 720, [1080, 720, 480]))
            self.assertTrue(stream["url"].startswith(cache) and stream["url"].endswith(".edl"), stream["url"])
            self.assertNotIn("hls", stream)
            with open(stream["url"]) as f:
                lines = f.read().splitlines()

        def part(name):
            link = f"{Site.base}/links/{name}"
            return f"%{len(link)}%{link}"
        self.assertEqual(lines, [
            "# mpv EDL v0",
            "!no_clip", "!mp4_dash,init=" + part("v720/init.webm?t=1&u=2"),
            part("v720/001.webm") + ",length=6.000000", part("v720/002.webm") + ",length=6.000000",
            part("v720/003.webm") + ",length=2.500000",
            "!new_stream", "!no_clip", "!mp4_dash,init=" + part("a-en/init.webm?t=1&u=2"),
            part("a-en/001.webm") + ",length=6.000000", part("a-en/002.webm") + ",length=6.000000",
            part("a-en/003.webm") + ",length=2.500000"])
        # a link another machine has to open cannot be a file here
        self.assertIn("needs a local file", self.resolve(quality="720", remote_only=True)[1]["error"])

    def test_a_downloader_gets_the_manifest_and_which_tracks_to_take(self):
        self.only(miami="dash")
        with tempfile.TemporaryDirectory() as cache:
            self.assertEqual(self.resolve(cache_dir=cache, quality="720")[1]["streams"][0]["format"], "edl")
            Site.asked = []
            stream = self.resolve(cache_dir=cache, quality="480", original=True)[1]["streams"][0]
        self.assertEqual((stream["format"], stream["url"], stream["height"]), ("dash", f"{Site.base}/links/dash", 480))
        # the English sound, although another language is listed first
        self.assertEqual(stream["tracks"], ["v486", "a-en"])
        self.assertFalse([a for a in Site.asked if "sources" in a], "a link found a moment ago is used again")

    def test_a_manifest_cannot_name_files_on_this_machine(self):
        for bad in ('<BaseURL>file:///etc/</BaseURL>', ""):
            text = manifest().replace("<Period>", bad + "<Period>")
            if not bad:
                text = text.replace('media="v1080/', 'media="/dev/null#')
                text = text.replace('media="/dev/null#', 'media="file:///etc/passwd#')
            with self.assertRaises(vidy.Failed):
                vidy.edl_from_manifest(text.encode(), "https://host/a/index.mpd", 1080)

    def test_a_manifest_that_gives_only_a_piece_length(self):
        text = ('<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" mediaPresentationDuration="PT10S"><Period><AdaptationSet contentType="video">'
                '<SegmentTemplate duration="4" initialization="$RepresentationID$.init" media="$RepresentationID$-$Time$.m4s"/>'
                '<Representation id="hd" width="1280" height="720"/></AdaptationSet></Period></MPD>')
        edl = vidy.edl_from_manifest(text.encode(), "https://host/a/index.mpd", 720)
        self.assertEqual([line.split("%", 2)[2] for line in edl.splitlines()[3:]],
                         ["https://host/a/hd-0.m4s,length=4.000000", "https://host/a/hd-4.m4s,length=4.000000",
                          "https://host/a/hd-8.m4s,length=2.000000"])

    def test_changing_quality_reuses_a_found_link(self):
        self.only(miami="dash")
        with tempfile.TemporaryDirectory() as cache:
            self.assertEqual(self.resolve(cache_dir=cache)[1]["streams"][0]["height"], 1080)
            Site.asked = []
            stream = self.resolve(cache_dir=cache, quality="480")[1]["streams"][0]
            self.assertEqual(stream["height"], 480)
            self.assertEqual(Site.asked, ["/links/dash"], "the site's API was not asked again")
            # one that would not play is not reused, and another episode is looked up
            Site.asked = []
            self.resolve(cache_dir=cache, skip=["miami"])
            self.assertTrue(self.mirrors_asked())
            Site.asked = []
            self.resolve(cache_dir=cache, episode=6)
            self.assertTrue(self.mirrors_asked())

    def test_picture_sizes_have_their_usual_names(self):
        self.assertEqual([vidy.rung(*s) for s in ((1920, 800), (1280, 720), (864, 486), (854, 480), (640, 360), (0, 0))],
                         [1080, 720, 480, 480, 360, 0])


# Miruro stand-in: the search payload, a watch page (hoisted episode vars plus inline ones),
# two track kinds with per-server origins, and HLS masters.
SEARCH = ('items:[{id:"tok1",external_ids:{mal:["52991"],anilist:["154587"]},'
          'title:{romaji:"Sousou no Frieren",english:"Frieren: Beyond Journeys End"},'
          'format:"TV",episode_counts:{raw:28,sub:28,dub:26},description:"An elf mage."},'
          '{id:"tok2",title:{romaji:"Other",english:"Other Show"},format:"TV"}],entityItems:[]')

def watch_page(base, ep):
    subs = ('subtitles:[{language:"en",label:"English",file:"%s/subs.vtt",format:"vtt",default:false},'
            '{language:"ar",label:"Arabic",file:"%s/subs-ar.vtt",format:"vtt",default:true}]' % (base, base))
    return (
        f"a.id=\"1\";a.number=1;a.title=\"The Journey\\'s End\";"
        'a.image="https://image.tmdb.org/t/p/original/one.jpg";'
        f"b.id=\"2\";b.number=2;b.title=\"It Didn\\'t Have to Be Magic...\";"
        f"return [{{episodes:[a,b,{{id:\"3\",number:3,title:\"Killing Magic\",image:\"{base}/three.jpg\"}}],"
        f'anilistId:154587,'
        f'tracks:['
        f'{{track:"ssub",providers:[{{provider:"sun",servers:['
        f'{{server:"icarus",headers:{{Origin:"{base}/o",Referer:"{base}/o/"}},streams:[{{url:"{base}/m/icarus.m3u8",format:"hls"}}]}},'
        f'{{server:"cloud",headers:{{Origin:"{base}/o2",Referer:"{base}/o2/"}},streams:[{{url:"{base}/m/cloud.m3u8",format:"hls"}}]}}]}}],'
        + (subs if ep == 1 else 'subtitles:x') + '},'
        f'{{track:"dub",providers:[{{provider:"sun",servers:['
        f'{{server:"dubsrv",headers:{{Origin:"{base}/d",Referer:"{base}/d/"}},streams:[{{url:"{base}/m/dub.m3u8",format:"hls"}}]}}]}}],subtitles:[]}}'
        f']}}]')


MASTER = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=12210742,RESOLUTION=1920x1080\n/v1080.m3u8\n" \
         "#EXT-X-STREAM-INF:BANDWIDTH=674987,RESOLUTION=854x480\n/v480.m3u8\n"

class MiruroSite(http.server.BaseHTTPRequestHandler):
    """Search, watch pages and playlist hosts in one."""
    base = ""

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        if url.path == "/search":
            return self.reply(200, SEARCH)
        if url.path.startswith("/watch/") and url.path.endswith("/x"):
            ep = int(urllib.parse.parse_qs(url.query).get("ep", ["1"])[0])
            if ep == 99:
                return self.reply(500, "no")
            return self.reply(200, watch_page(MiruroSite.base, ep))
        name = url.path.rsplit("/", 1)[-1]
        if name.startswith("gone"):
            return self.reply(404, "no")
        return self.reply(200, MASTER)

    def reply(self, status, body):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


class Miruro(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MiruroSite)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        MiruroSite.base = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def ask(self, verb, **request):
        env = {"MEDIATOR_MIRURO_URL": MiruroSite.base, "no_proxy": "127.0.0.1"}
        return ask("miruro", verb, dict(request, deadline=30), **env)[1]

    def test_search_untangles_the_entries(self):
        reply = self.ask("search", query="frieren")
        self.assertEqual([(r["id"], r["title"]) for r in reply["results"]],
                         [("tok1", "Frieren: Beyond Journeys End"), ("tok2", "Other Show")])
        self.assertEqual(reply["results"][0]["description"], "An elf mage.")

    def test_episodes_read_hoisted_and_inline_variables(self):
        reply = self.ask("episodes", id="tok1")
        self.assertEqual([(e["id"], e["number"]) for e in reply["episodes"]],
                         [("1", "1"), ("2", "2"), ("3", "3")])
        self.assertEqual(reply["episodes"][0]["title"], "The Journey's End")
        self.assertEqual(reply["episodes"][0]["thumbnail"], "https://image.tmdb.org/t/p/w300/one.jpg")
        self.assertNotIn("thumbnail", reply["episodes"][1])
        self.assertEqual(reply["episodes"][2]["thumbnail"], f"{MiruroSite.base}/three.jpg")

    def test_resolve_best_is_the_master_itself(self):
        reply = self.ask("resolve", id="tok1", episode="1", quality="best")
        best = reply["streams"][0]
        self.assertEqual((best["server"], best["url"], best["height"], best["hls"]),
                         ("icarus", f"{MiruroSite.base}/m/icarus.m3u8", 1080, True))
        self.assertEqual(best["bandwidth"], 12210742)
        self.assertTrue(best["subtitles"].endswith("/subs-ar.vtt"), best["subtitles"])  # the default one
        self.assertEqual(reply["anilist_id"], 154587)
        # the other server is offered behind it, with its own origin
        self.assertEqual(reply["streams"][1]["server"], "cloud")
        self.assertEqual(reply["streams"][1]["origin"], f"{MiruroSite.base}/o2")

    def test_resolve_fixed_quality_takes_a_variant(self):
        reply = self.ask("resolve", id="tok1", episode="2", quality="720")
        best = reply["streams"][0]
        # no 720 exists: the largest below (480) is answered, as its own address
        self.assertEqual((best["height"], best["bandwidth"]), (480, 674987))
        self.assertTrue(best["url"].endswith("/v480.m3u8") and best["quality"] == "480p")

    def test_the_last_server_is_tried_first_and_skip_leaves_it_out(self):
        reply = self.ask("resolve", id="tok1", episode="3", quality="best", server="cloud")
        self.assertEqual(reply["streams"][0]["server"], "cloud")
        reply = self.ask("resolve", id="tok1", episode="3", quality="best", skip=["cloud"])
        self.assertFalse(any(s["server"] == "cloud" for s in reply["streams"]))

    def test_dub_asks_the_dub_track(self):
        reply = self.ask("resolve", id="tok1", episode="1", dub=True, quality="best")
        self.assertEqual({s["server"] for s in reply["streams"]}, {"dubsrv"})

    def test_a_dead_site_is_explained(self):
        # episode 99 answers 500: the sentence names the host, not a traceback
        reply = self.ask("resolve", id="tok1", episode="99")
        self.assertIn("error", reply)
        self.assertIn("127.0.0.1", reply["error"])

    def test_the_saved_anilist_id_is_checked(self):
        reply = self.ask("resolve", id="tok1", episode="1", quality="best", anilist_id=999)
        self.assertIn("error", reply)
        self.assertIn("search for it again", reply["error"])


kisskh = module("kisskh")


class KissKHSite(http.server.BaseHTTPRequestHandler):
    """Cinemeta and the KissKH JSON API in one, told apart by path."""
    base = ""

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        if url.path.startswith("/meta/"):
            return self.reply(200, json.dumps({"meta": {"name": "A Drama", "releaseInfo": "2024"}}))
        if url.path == "/api/DramaList/Search":
            query = urllib.parse.unquote_plus(urllib.parse.parse_qs(url.query).get("q", [""])[0]).lower()
            shows = []
            if "drama" in query:
                shows = [{"id": 501, "title": "A Drama"}]
            if "a drama season 2" in query:
                shows = [{"id": 502, "title": "A Drama Season 2"}]
            return self.reply(200, json.dumps(shows))
        if url.path == "/api/DramaList/Drama/501":
            return self.reply(200, json.dumps({"episodes": [{"id": 9001, "number": 1},
                                                            {"id": 9002, "number": 2}]}))
        if url.path == "/api/DramaList/Drama/502":
            return self.reply(200, json.dumps({"episodes": [{"id": 9101, "number": 1}]}))
        if url.path.startswith("/api/DramaList/Episode/"):
            ep_id = url.path.rsplit("/", 1)[1].split(".")[0]
            # only a correct kkey opens the episode: check it the way the site does
            want = kisskh.kkey(ep_id, kisskh.VI_GUID)
            if f"kkey={want}" in self.path:
                return self.reply(200, json.dumps({"Video": f"{KissKHSite.base}/v/ep{ep_id}.m3u8"}))
            return self.reply(200, "{}")
        if url.path.startswith("/api/Sub/"):
            return self.reply(200, json.dumps(
                [{"src": f"{KissKHSite.base}/s/ep.srt", "label": "English", "land": "en", "default": False},
                 {"src": f"{KissKHSite.base}/s/ep-ar.srt", "label": "Arabic", "land": "ar", "default": False}]))
        return self.reply(404, "no")

    def reply(self, status, body):
        data = (body if isinstance(body, (str, bytes)) else json.dumps(body)).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


class KissKH(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), KissKHSite)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        KissKHSite.base = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def ask(self, **request):
        env = {"MEDIATOR_KISSKH_URL": KissKHSite.base,
               "MEDIATOR_CINEMETA": KissKHSite.base, "no_proxy": "127.0.0.1"}
        return ask("kisskh", "resolve", dict(request, deadline=30), **env)[1]

    def resolve(self, **request):
        base = dict(kind="series", imdb="tt1234567", season=1, episode=2)
        base.update(request)
        return self.ask(cache_dir=tempfile.mkdtemp(), **base)

    def test_resolves_an_episode_with_subtitles(self):
        reply = self.resolve()
        self.assertEqual(reply["streams"][0]["url"], f"{KissKHSite.base}/v/ep9002.m3u8")
        self.assertTrue(reply["streams"][0]["hls"])
        self.assertTrue(reply["streams"][0]["subtitles"].endswith("ep.srt"))  # English (no default tag)

    def test_season_2_searches_for_the_season_title(self):
        reply = self.ask(kind="series", imdb="tt1234567", season=2, episode=1,
                         cache_dir=tempfile.mkdtemp(), deadline=30)
        self.assertEqual(reply["streams"][0]["url"], f"{KissKHSite.base}/v/ep9101.m3u8")

    def test_a_wrong_kkey_gets_nothing(self):
        # the stand-in only answers with a Video when the kkey matches: proves our port
        reply = self.resolve()
        self.assertNotIn("error", reply)

    def test_an_unrelated_search_hit_is_not_played(self):
        match = kisskh.matches_title
        self.assertFalse(match("Heart Signal (China Version) Season 9", "Rick and Morty", 9, "2013"))
        self.assertFalse(match("A Drama", "A Drama", 9, "2024"))  # that is season 1
        self.assertFalse(match("A Drama Season 12", "A Drama", 2, "2024"))
        self.assertFalse(match("The Return of A Drama Season 2", "A Drama", 2, "2024"))
        self.assertFalse(match("A Drama (1999)", "A Drama", 1, "2024"))
        self.assertTrue(match("A Drama (2024)", "A Drama", 1, "2024"))
        self.assertTrue(match("A Drama - Season 1", "A Drama", 1, "2024"))
        self.assertTrue(match("9-1-1: Lone Star - Season 2", "9-1-1: Lone Star", 2, "2020"))
        self.assertTrue(match("A Drama 2", "A Drama", 2, "2024"))
        self.assertTrue(match("A Drama", "A Drama", 0, "2024"))  # a film
        reply = self.resolve(season=9)
        self.assertIn("not on KissKH", reply["error"])

    def test_a_namesake_from_another_year_or_kind_is_not_played(self):
        same = kisskh.same_work
        self.assertFalse(same({"type": "TVSeries", "year": "2019"}, "movie", 0, "2019"))
        self.assertFalse(same({"type": "Movie", "year": "2019"}, "series", 1, "2019"))
        self.assertFalse(same({"type": "TVSeries", "year": "2019"}, "series", 1, "2014"))
        self.assertTrue(same({"type": "TVSeries", "year": "2025"}, "series", 1, "2024"))
        self.assertTrue(same({"type": "TVSeries", "year": "2027"}, "series", 3, "2024"))
        self.assertTrue(same({"type": "", "year": ""}, "series", 1, "2024"))
        # "A Drama" is a series on the stand-in, so a film of that name is someone else's
        cache = tempfile.mkdtemp()
        os.makedirs(os.path.join(cache, "kisskh"))
        with open(os.path.join(cache, "kisskh", "show-501.json"), "w") as f:
            json.dump({"type": "TVSeries", "year": "2024"}, f)
        reply = self.ask(kind="movie", imdb="tt1234567", cache_dir=cache)
        self.assertIn("not on KissKH", reply["error"])

    def test_missing_episode_is_explained(self):
        reply = self.resolve(episode=9)
        self.assertIn("error", reply)
        self.assertIn("not in", reply["error"])


class Lowest(unittest.TestCase):
    def test_vidy_takes_the_smallest_there_is(self):
        want = module("vidy").Want("lowest")
        self.assertEqual((want.name, want.pick([1080, 360, 720]), want.pick([0])), ("lowest", 360, 0))
        self.assertEqual(want.pick([1080, 720]), 720)  # no 480: still the smallest
        self.assertTrue(want.met(480) and want.met(360))
        self.assertFalse(want.met(720) or want.met(0))
        self.assertEqual(max([1080, 0, 360, 720], key=want.score), 360)

    def test_miruro_takes_the_smallest_variant(self):
        variants = [{"height": 1080, "bandwidth": 5}, {"height": 360, "bandwidth": 2},
                    {"height": 360, "bandwidth": 1}, {"height": 0, "bandwidth": 0}]
        self.assertEqual(module("miruro").choose(variants, "lowest"), variants[2])


if __name__ == "__main__":
    unittest.main()
