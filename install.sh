#!/bin/bash
# Hörbuch-Station einrichten. Auf einem frisch installierten Debian (ohne
# Desktop) als root ausführen:  bash install.sh
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "Bitte als root starten (su -  oder  sudo bash install.sh)."; exit 1
fi
if ! grep -q '^ID=debian' /etc/os-release; then
  echo "Dieses Skript ist nur für Debian gedacht."; exit 1
fi

NUTZER=hoerbuch
export DEBIAN_FRONTEND=noninteractive

echo "== 1/4 Programme laden (braucht Internet)"
apt-get update
apt-get install -y --no-install-recommends \
  xserver-xorg-core xserver-xorg-input-libinput xserver-xorg-video-all \
  xinit x11-xserver-utils openbox python3 python3-tk python3-mutagen python3-pil python3-pil.imagetk fonts-dejavu-core \
  cdparanoia lame alsa-utils ca-certificates sudo procps kbd wget \
  fuse3 android-file-transfer jmtpfs ifuse usbmuxd libimobiledevice-utils \
  libpam-systemd dbus console-setup keyboard-configuration unattended-upgrades

echo "== 2/4 Nutzer und Rechte"
id "$NUTZER" >/dev/null 2>&1 || useradd -m -s /bin/bash "$NUTZER"
usermod -aG cdrom,plugdev,video,input,audio "$NUTZER"
# Ohne Passwort erlaubt: ausschalten und die neue Version holen, sonst nichts
echo "$NUTZER ALL=(root) NOPASSWD: /usr/bin/systemctl poweroff, /usr/local/sbin/hoerbuch-update \"\"" \
  > /etc/sudoers.d/hoerbuch
chmod 440 /etc/sudoers.d/hoerbuch
# Das Handy darf ohne root angesprochen werden
echo 'SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", GROUP="plugdev", MODE="0660"' \
  > /etc/udev/rules.d/99-hoerbuch.rules

# MP3-CDs darf der Nutzer einhängen
mkdir -p /media/hoerbuch-cd
sed -i '\#/media/hoerbuch-cd#d' /etc/fstab
echo '/dev/sr0 /media/hoerbuch-cd udf,iso9660 ro,user,noauto,nosuid,nodev,noexec,iocharset=utf8 0 0' >> /etc/fstab

echo "== 3/4 Programm ablegen"
mkdir -p /opt/hoerbuch
# Bisherige Version aufheben: startet die neue nicht, läuft diese weiter
if [ -f /opt/hoerbuch/hoerbuch.py ]; then cp /opt/hoerbuch/hoerbuch.py /opt/hoerbuch/hoerbuch.vorher.py; fi
cat > /opt/hoerbuch/hoerbuch.neu.py <<'ENDE_DES_PROGRAMMS'
#!/usr/bin/python3
"""Hörbuch-Station: CD einlegen, Handy anstecken, fertig.

Ein Arbeits-Thread kümmert sich um CD, Handy und Kopieren, das Fenster zeigt
nur den aktuellen Zustand an. So friert die Anzeige nie ein.
"""
import base64
import contextlib
import fcntl
import glob
import hashlib
import json
import os
import queue
import re
import shutil
import struct
import subprocess
import sys
import threading
import time
import traceback
import unicodedata
import urllib.parse
import urllib.request
import wave

VERSION = 2
REPO = "https://raw.githubusercontent.com/jbj48ybqsf-oss/Hoerbuch-/main/"
HOME = os.environ.get("HOERBUCH_HOME", os.path.expanduser("~/hoerbuch"))
LIB = os.path.join(HOME, "cds")
COVERS = os.path.join(HOME, "cover")
STATE = os.path.join(HOME, "state.json")
MNT = os.path.join(HOME, "handy")
CDDEV = os.environ.get("HOERBUCH_CD", "/dev/sr0")
CDMNT = "/media/hoerbuch-cd"
IOS_APP = "com.tortugapower.audiobookplayer"  # BookPlayer
ANDROID_DIR = "Audiobooks"
AUDIO_EXT = (".mp3", ".m4a", ".m4b", ".aac", ".ogg", ".opus", ".flac", ".wav")
MIN_FREE = 4 * 1024 ** 3
IDLE_OFF = 45 * 60
LOW_BATTERY = 30         # darunter beginnt ohne Ladekabel keine neue CD
# Hersteller-Kennungen, um ein Handy zu erkennen, das nur lädt
PHONE_VENDORS = {"04e8", "18d1", "2717", "12d1", "22b8", "0fce", "2a70", "22d9", "2e04",
                 "0421", "1004", "0bb4", "2ae5", "339b", "2d95", "1bbb", "0e8d"}


FUSE_TOOLS = "aft-mtp-mount|jmtpfs|ifuse"


class Problem(Exception):
    """Fehler mit einem Text, den man auch ohne Computerwissen versteht."""


def log(*a):
    print(time.strftime("%d.%m. %H:%M:%S"), *a, file=sys.stderr, flush=True)


def run(cmd, timeout=30):
    try:
        p = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=timeout)
        return p.returncode, p.stdout.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return 124, "Zeit abgelaufen"
    except FileNotFoundError:
        return 127, "Programm fehlt: " + cmd[0]


def clean(name):
    """Titel so säubern, dass er auf jedem Handy als Dateiname geht."""
    name = re.sub(r'[\\/:*?"<>|\x00-\x1f]', " ", name or "")
    name = re.sub(r"\s+", " ", name).strip(" .")
    return name[:80].strip(" .")


def natural(s):
    return [int(x) if x.isdigit() else x.lower() for x in re.split(r"(\d+)", s)]


def size_text(n):
    if n >= 10 ** 9:
        return ("%.1f GB" % (n / 10 ** 9)).replace(".", ",")
    return "%d MB" % max(1, round(n / 10 ** 6))


def time_text(secs):
    h, m = divmod(int(secs // 60), 60)
    return "%d Std. %d Min." % (h, m) if h else "%d Min." % max(1, m)


def cds_text(nums):
    """{1,2,3,5} -> 'CD 1–3, 5'"""
    out, nums = [], sorted(nums)
    for n in nums:
        if out and n == out[-1][1] + 1:
            out[-1][1] = n
        else:
            out.append([n, n])
    return "CD " + ", ".join(str(a) if a == b else "%d–%d" % (a, b) if b > a + 1 else "%d, %d" % (a, b)
                             for a, b in out) if out else ""


def missing(nums, total=0):
    """CD-Nummern, die in der Reihe fehlen."""
    return set(range(1, max([total or 0] + list(nums)) + 1)) - set(nums) if nums else set()


def discid_of(key):
    return re.sub(r"[^A-Za-z0-9]", "_", key)


# ---------------------------------------------------------------- CD-Laufwerk

class CD:
    NONE, LOADING, READY = "none", "loading", "ready"

    def _open(self):
        return os.open(CDDEV, os.O_RDONLY | os.O_NONBLOCK)

    def status(self):
        try:
            fd = self._open()
        except OSError:
            return self.NONE
        try:
            s = fcntl.ioctl(fd, 0x5326, 0x7FFFFFFF)  # CDROM_DRIVE_STATUS
            return {4: self.READY, 3: self.LOADING}.get(s, self.NONE)
        except OSError:
            return self.NONE
        finally:
            os.close(fd)

    def eject(self):
        try:
            fd = self._open()
        except OSError:
            return
        try:
            for req in (0x5329, 0x5309):  # entriegeln, auswerfen
                try:
                    fcntl.ioctl(fd, req, 0)
                except OSError as e:
                    log("eject", e)
        finally:
            os.close(fd)

    def toc(self):
        """Liste (Titelnummer, Startsektor, ist_Daten) und Ende der CD."""
        fd = self._open()
        try:
            first, last = struct.unpack("BB", fcntl.ioctl(fd, 0x5305, b"\0\0"))
            out = []
            for t in list(range(first, last + 1)) + [0xAA]:
                req = struct.pack("BBB x i B 3x", t, 0, 1, 0, 0)
                r = struct.unpack("BBB x i B 3x", fcntl.ioctl(fd, 0x5306, req))
                out.append((t, r[3], bool((r[1] >> 4) & 4)))
            return out[:-1], out[-1][1]
        finally:
            os.close(fd)

    def read(self):
        """Erkennt die eingelegte CD: dict mit id, kind und Titelliste."""
        # Direkt nach dem Einlegen meldet das Laufwerk oft zu früh „bereit“
        for attempt in range(6):
            try:
                tracks, leadout = self.toc()
                break
            except OSError as e:
                log("toc", e)
                time.sleep(3)
        else:
            raise Problem("Diese CD kann ich nicht lesen.\nBitte abwischen und nochmal einlegen.")
        audio = [t for t in tracks if not t[2]]
        if audio:
            ends = [t[1] for t in tracks[1:]] + [leadout]
            return {"kind": "audio", "id": mb_discid(tracks, leadout),
                    "tracks": [t[0] for t in audio],
                    "units": [max(1, e - t[1]) for t, e in zip(tracks, ends) if not t[2]]}
        for attempt in range(6):
            files = self.list_files()
            if files or self.status() == self.NONE:
                break
            time.sleep(3)
        if not files:
            raise Problem("Auf dieser CD ist kein Hörbuch,\ndas ich lesen kann.")
        h = hashlib.sha1("\n".join("%s|%s" % f for f in files).encode()).hexdigest()
        return {"kind": "mp3", "id": "mp3_" + h[:24], "tracks": [f[0] for f in files],
                "units": [max(1, f[1]) for f in files]}

    def list_files(self):
        """Hörbuch-Dateien einer MP3-CD, als (Pfad, Größe)."""
        files = []
        try:
            with mounted() as root:
                for d, _, names in os.walk(root):
                    for n in names:
                        if n.lower().endswith(AUDIO_EXT) and not n.startswith("."):
                            path = os.path.join(d, n)
                            files.append((os.path.relpath(path, root), os.path.getsize(path)))
        except OSError as e:
            log("mp3-cd", e)
            return []
        return sorted(files, key=lambda f: natural(f[0]))


@contextlib.contextmanager
def mounted():
    """Daten-CD einhängen (Eintrag in /etc/fstab) und sicher wieder lösen."""
    run(["umount", CDMNT], 20)
    rc, out = run(["mount", CDMNT], 90)
    if rc:
        raise OSError("CD lässt sich nicht öffnen: " + out.strip()[-300:])
    try:
        yield CDMNT
    finally:
        for _ in range(5):
            if run(["umount", CDMNT], 20)[0] == 0:
                break
            time.sleep(1)


def mb_discid(tracks, leadout):
    """Kennung der CD nach dem MusicBrainz-Verfahren (nur aus der Titelliste)."""
    tr = list(tracks)
    while len(tr) > 1 and tr[-1][2]:       # Datenspur am Ende zählt nicht mit
        leadout = tr[-1][1] - 11400
        tr.pop()
    offs = [0] * 100
    offs[0] = leadout + 150
    for num, start, _ in tr:
        offs[num] = start + 150
    s = "%02X%02X" % (tr[0][0], tr[-1][0]) + "".join("%08X" % o for o in offs)
    b = base64.b64encode(hashlib.sha1(s.encode()).digest()).decode()
    return b.replace("+", ".").replace("/", "_").replace("=", "-")


def lookup(discid):
    """Titel im Internet nachschlagen. Ohne Treffer oder ohne Netz: None."""
    url = "https://musicbrainz.org/ws/2/discid/%s?fmt=json&cdstubs=no" % discid
    req = urllib.request.Request(url, headers={"User-Agent": "HoerbuchStation/1.0 (privat)"})
    try:
        with urllib.request.urlopen(req, timeout=8) as r:
            data = json.load(r)
    except Exception as e:
        log("lookup", e)
        return None
    return parse_lookup(data, discid)


def fetch_url(url, timeout=12, limit=6 * 1024 ** 2):
    req = urllib.request.Request(url, headers={"User-Agent": "HoerbuchStation/2.0 (privat)"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read(limit)


def words(text):
    text = unicodedata.normalize("NFKD", text.lower().replace("ß", "ss"))
    return re.findall(r"[a-z0-9]+", "".join(c for c in text if not unicodedata.combining(c)))


def fits(title, found):
    """Gehört der Treffer wirklich zu diesem Titel? Lieber kein Bild als ein falsches."""
    want, main, full = words(title), words(re.split(r"[:(\[–]| - ", found)[0]), words(found)
    if not want:
        return False
    if want == main or want == full:
        return True
    return len(want) >= 3 and " %s " % " ".join(want) in " %s " % " ".join(full)


def cover_search(title):
    """(Bilddaten, Autor) aus dem Internet oder None. Gesendet wird nur der Titel."""
    q = urllib.parse.quote_plus(title)
    try:
        data = json.loads(fetch_url("https://itunes.apple.com/search?media=audiobook&country=DE&limit=10&term=" + q))
        for x in data.get("results", []):
            if fits(title, x.get("collectionName") or "") and x.get("artworkUrl100"):
                url = x["artworkUrl100"].replace("100x100", "600x600")
                return fetch_url(url), x.get("artistName") or ""
    except Exception as e:
        log("cover itunes", e)
    try:
        data = json.loads(fetch_url("https://openlibrary.org/search.json?limit=10&fields=title,author_name,cover_i&title=" + q))
        for x in data.get("docs", []):
            if fits(title, x.get("title") or "") and x.get("cover_i"):
                img = fetch_url("https://covers.openlibrary.org/b/id/%d-L.jpg" % x["cover_i"])
                return img, (x.get("author_name") or [""])[0]
    except Exception as e:
        log("cover openlibrary", e)
    return None


def cover_embedded(path):
    """Bild, das in der Hörbuch-Datei selbst steckt."""
    import mutagen
    t = mutagen.File(path)
    if not t or not t.tags:
        return None
    for k, v in t.tags.items():
        if k.startswith("APIC"):
            return v.data
        if k == "covr" and v:
            return bytes(v[0])
    return None

def parse_lookup(data, discid):
    for rel in data.get("releases", []):
        for m in rel.get("media", []):
            if any(d.get("id") == discid for d in m.get("discs", [])):
                title = clean(rel.get("title"))
                if title:
                    return title, int(m.get("position") or 1)
    return None


# ----------------------------------------------------------------------- Handy

def usb_devices():
    def rd(d, f):
        try:
            with open(os.path.join(d, f)) as fh:
                return fh.read().strip()
        except OSError:
            return ""
    for d in glob.glob("/sys/bus/usb/devices/*"):
        if ":" in os.path.basename(d) or not os.path.exists(os.path.join(d, "idVendor")):
            continue
        ifs = []
        for i in glob.glob(d + ":*") + glob.glob(os.path.join(d, os.path.basename(d) + ":*")):
            ifs.append((rd(i, "bInterfaceClass") + rd(i, "bInterfaceSubClass"), rd(i, "interface")))
        yield {"vendor": rd(d, "idVendor"), "product": rd(d, "idProduct"),
               "serial": rd(d, "serial"), "bus": rd(d, "busnum"), "dev": rd(d, "devnum"), "ifs": ifs}


def copy_file(src, dst, progress, sync=False):
    """Kopieren in Stücken, damit der Balken auch bei großen Dateien läuft."""
    n = 0
    with open(src, "rb") as a, open(dst, "wb", buffering=0) as b:
        while True:
            buf = a.read(1 << 20)
            if not buf:
                break
            view = memoryview(buf)
            while view:
                view = view[b.write(view):]
            n += len(buf)
            progress(n)
        if sync:
            os.fsync(b.fileno())


class Phone:
    """Hält die Verbindung zum Handy. poll() liefert (verbunden, Hinweistext)."""

    def __init__(self):
        self.key = None      # welches USB-Gerät gerade eingebunden ist
        self.kind = None
        self.id = None
        self.root = None
        self.ready = False
        self.next_try = 0
        self.hint = ""
        self.deadline = None
        self.tool = None     # Treiber, der gerade eingebunden ist
        self.seen = None     # zuletzt gesehenes Gerät
        self.tries = 0
        self.sizes = {}      # {Ordner: {Datei: Größe}}, spart langsame Rückfragen
        self.space = None    # (frei, gesamt)
        os.makedirs(MNT, exist_ok=True)
        self.unmount()
        threading.Thread(target=self.watchdog, daemon=True).start()

    def limit(self, seconds):
        """Bis wann der nächste Handy-Zugriff fertig sein muss (None: egal)."""
        self.deadline = time.time() + seconds if seconds else None

    def watchdog(self):
        """Antwortet das Handy nicht mehr, die Verbindung kappen statt ewig zu warten."""
        while True:
            time.sleep(2)
            d = self.deadline
            if d and time.time() > d:
                log("Handy antwortet nicht, Verbindung wird getrennt")
                self.deadline = None
                run(["pkill", "-9", "-u", str(os.getuid()), "-x", FUSE_TOOLS], 10)
                run(["fusermount3", "-u", "-z", MNT], 10)

    def unmount(self):
        run(["fusermount3", "-u", "-z", MNT], 10)
        # Zwei Treiber gleichzeitig am selben Handy stören sich, also auf das Ende warten
        for sig in ("-TERM", "-TERM", "-TERM", "-KILL"):
            if run(["pkill", sig, "-u", str(os.getuid()), "-x", FUSE_TOOLS], 10)[0]:
                break
            time.sleep(0.4)
        self.ready, self.root, self.key, self.tool = False, None, None, None

    def find(self):
        lazy = None
        for u in usb_devices():
            key = (u["bus"], u["dev"])
            if u["vendor"] == "05ac" and u["product"][:3] in ("129", "12a"):
                return "ios", key, u
            if any(c == "0601" or "MTP" in n.upper() for c, n in u["ifs"]):
                return "android", key, u
            if u["vendor"] in PHONE_VENDORS:
                lazy = ("laedt", key, u)
        return lazy or (None, None, None)

    def poll(self):
        kind, key, u = self.find()
        if key != self.seen:        # an-, ab- oder umgesteckt: sofort neu versuchen
            log("usb:", kind, key, u and (u["vendor"], u["product"], u["ifs"]))
            self.seen, self.tries, self.next_try = key, 0, 0
        if self.key and key != self.key:
            self.unmount()
        if kind is None:
            self.hint = ""
            return False, ""
        if kind == "laedt":
            return False, "Am Handy bitte „Dateiübertragung“ antippen"
        if self.ready:
            return True, ""
        if time.time() < self.next_try:
            return False, self.hint
        if not self.tool:
            self.unmount()
        self.key, self.kind = key, kind
        self.limit(60)
        try:
            self.hint = self.connect_ios() if kind == "ios" else self.connect_android(u)
        except OSError as e:
            log("handy", self.tool, e)
            self.unmount()
            self.tries += 1
            self.hint = "Handy bitte entsperrt lassen, es wird verbunden …" if self.tries < 6 \
                else "Bitte Handy ab- und wieder anstecken"
        self.limit(None)
        self.ready = not self.hint
        self.next_try = time.time() + (2 if self.tool else 5)
        if not self.ready:
            log("handy:", self.hint)
        return self.ready, self.hint

    def connect_ios(self):
        rc, out = run(["idevice_id", "-l"])
        ids = out.split()
        if rc or not ids:
            return "Bitte iPhone entsperren"
        self.id = ids[0]
        if run(["idevicepair", "-u", self.id, "validate"])[0]:
            rc, out = run(["idevicepair", "-u", self.id, "pair"])
            if rc:
                log(out)
                if "passcode" in out.lower():
                    return "Bitte iPhone entsperren"
                return "Am iPhone bitte „Vertrauen“ antippen"
        rc, out = run(["ifuse", "-u", self.id, "--documents", IOS_APP, MNT])
        if rc:
            log(out)
            if "LookupFailed" in out or "not present" in out:
                return "Auf dem iPhone fehlt die App „BookPlayer“"
            return "Bitte iPhone entsperren"
        os.listdir(MNT)
        self.root = MNT
        return ""

    def connect_android(self, u):
        self.id = u["serial"] or u["vendor"] + u["product"]
        if not self.tool:
            # aft setzt den USB-Anschluss nie zurück. jmtpfs tut das bei Problemen, und
            # Samsung-Handys springen dabei auf „nur Aufladen“. Deshalb nur als Reserve.
            tool = ["jmtpfs", MNT] if self.tries % 3 == 2 else ["aft-mtp-mount", MNT]
            rc, out = run(tool)
            log(" ".join(tool), rc, out[-400:])
            if rc:
                raise OSError("kein Zugriff")
            self.tool = tool[0]
            time.sleep(0.5)
        stores = [d for d in sorted(os.listdir(MNT)) if os.path.isdir(os.path.join(MNT, d))]
        if not stores:
            if self.tool == "jmtpfs":       # merkt nicht, wenn das Handy entsperrt wird
                self.unmount()
            return "Bitte Handy entsperren und „Dateiübertragung“ antippen"
        inner = [s for s in stores if re.search("intern", s, re.I)]
        store = os.path.join(MNT, (inner or stores)[0])
        have = [d for d in os.listdir(store) if d.lower() == ANDROID_DIR.lower()]
        self.root = os.path.join(store, have[0] if have else ANDROID_DIR)
        if not have:
            os.mkdir(self.root)
        return ""

    # -- Inhalte

    def folders(self):
        """Ordner, in denen Hörbücher liegen können."""
        if self.kind == "ios":
            return [self.root, os.path.join(self.root, "Processed")]
        return [self.root]

    def books(self):
        """{Titel: {cds: {Nr: {size, parts}}, size, parts, cover}}"""
        self.limit(240)
        try:
            self.space = self._space()
            return self._books()
        finally:
            self.limit(None)

    def _space(self):
        try:
            st = os.statvfs(self.root)
            if st.f_blocks:
                return st.f_bavail * st.f_frsize, st.f_blocks * st.f_frsize
        except OSError as e:
            log("platz", e)
        return None

    def _files(self, folder):
        """{Datei: Größe}. Bekannte Dateien werden nicht nochmal abgefragt."""
        old = self.sizes.get(folder, {})
        new = {f: old[f] if f in old else os.path.getsize(os.path.join(folder, f))
               for f in os.listdir(folder) if not f.startswith(".")}
        self.sizes[folder] = new
        return new

    def _books(self):
        out = {}
        skip = {"processed", "inbox", "backup", "backups"}

        def add(title, cd, size):
            b = out.setdefault(title, {"cds": {}, "size": 0, "parts": 0, "cover": False})
            b["size"] += size
            b["parts"] += 1
            if cd:
                c = b["cds"].setdefault(cd, {"size": 0, "parts": 0})
                c["size"] += size
                c["parts"] += 1

        for base in self.folders():
            if not os.path.isdir(base):
                continue
            for n in sorted(os.listdir(base)):
                p = os.path.join(base, n)
                if n.startswith(".") or n.lower() in skip:
                    continue
                if not os.path.isdir(p):
                    if n.lower().endswith(AUDIO_EXT):
                        add(os.path.splitext(n)[0], 0, os.path.getsize(p))
                    continue
                m = re.match(r"(.+) - CD (\d+)(-\d+)?$", n)
                title, cd = (m[1], int(m[2])) if m else (n, 0)
                for f, size in self._files(p).items():
                    if f.lower().endswith(AUDIO_EXT):
                        k = re.search(r" - CD (\d+) - ", f)
                        add(title, cd or (int(k[1]) if k else 0), size)
                    elif f == "cover.jpg" and title in out:
                        out[title]["cover"] = True
                if title in out and "cover.jpg" in self.sizes[p]:
                    out[title]["cover"] = True
        return out

    def delete(self, title, cd=None):
        """Ganzes Hörbuch oder nur eine CD davon löschen (nur Android)."""
        if not title.strip(". ") or "/" in title:
            return
        folder = os.path.join(self.root, title)
        self.sizes.pop(folder, None)
        self.limit(300)
        try:
            if os.path.isdir(folder):
                for f in os.listdir(folder):
                    if cd is None or f.startswith("%s - CD %02d - " % (title, cd)):
                        p = os.path.join(folder, f)
                        shutil.rmtree(p) if os.path.isdir(p) else os.remove(p)
                if not [f for f in os.listdir(folder) if f != "cover.jpg"]:
                    shutil.rmtree(folder)
            elif cd is None:
                for ext in AUDIO_EXT:
                    if os.path.isfile(folder + ext):
                        os.remove(folder + ext)
        finally:
            self.limit(None)

    def put_cover(self, title, src):
        folder = os.path.join(self.root, title)
        self.limit(60)
        try:
            if self.kind == "android" and os.path.isdir(folder):
                shutil.copyfile(src, os.path.join(folder, "cover.jpg"))
                self.sizes.setdefault(folder, {})["cover.jpg"] = 1
        finally:
            self.limit(None)

    def has(self, title, cd, files):
        """Sind alle Dateien dieser CD schon da? files: {Name: Größe}"""
        self.limit(180)
        try:
            return self._has(title, cd, files)
        finally:
            self.limit(None)

    def _has(self, title, cd, files):
        if self.kind == "ios":
            want = "%s - CD %02d" % (title, cd)
            for base in self.folders():
                for path, dirs, _ in os.walk(base):
                    if want in dirs:
                        have = os.listdir(os.path.join(path, want))
                        return len([f for f in have if f.lower().endswith(AUDIO_EXT)]) >= len(files)
            return False
        d = os.path.join(self.root, title)
        return os.path.isdir(d) and all(self._same(os.path.join(d, f), s) for f, s in files.items())

    @staticmethod
    def _same(path, size):
        try:
            return os.path.getsize(path) == size
        except OSError:
            return False

    def copy(self, title, cd, srcdir, files, progress):
        self.limit(60)
        try:
            self._copy(title, cd, srcdir, files, progress)
        finally:
            self.limit(None)

    def _copy(self, title, cd, srcdir, files, progress):
        need = sum(files.values())
        try:
            st = os.statvfs(self.root)
            if st.f_blocks and st.f_bavail * st.f_frsize < need + 50 * 1024 ** 2:
                raise Problem("Auf dem Handy ist kein Platz mehr.\nBitte alte Hörbücher löschen.")
        except OSError:
            pass
        if self.kind == "ios":
            # Erst versteckt hochladen, dann umbenennen: BookPlayer sieht nur fertige Ordner
            name = "%s - CD %02d" % (title, cd)
            dst = os.path.join(self.root, ".hoerbuch-tmp")
            shutil.rmtree(dst, ignore_errors=True)
        else:
            dst = os.path.join(self.root, title)
        if not os.path.isdir(dst):
            os.mkdir(dst)
        done = 0
        for f, size in files.items():
            progress(done)
            self.limit(60 + size / 300000)
            target = os.path.join(dst, f)
            if not self._same(target, size):
                if os.path.exists(target):
                    os.remove(target)
                copy_file(os.path.join(srcdir, f), target, lambda n: progress(done + n))
                if not self._same(target, size):
                    raise OSError("unvollständig: " + f)
            done += size
        if self.kind == "ios":
            final = os.path.join(self.root, name)
            if os.path.isdir(final):
                shutil.rmtree(final)
            os.rename(dst, final)
        self.sizes.pop(dst, None)
        progress(done)


# ----------------------------------------------------------------- Töne

class Sound:
    """Kurze Töne für fertig, Frage und Fehler."""
    TONES = {"done": [(523, .16), (659, .16), (784, .16), (1047, .45)],
             "ask": [(659, .2), (880, .35)],
             "error": [(440, .25), (330, .5)]}

    def __init__(self):
        self.card = None
        self.lock = threading.Lock()

    def file(self, name):
        path = os.path.join(HOME, "ton-%s.wav" % name)
        if not os.path.exists(path):
            import math
            rate, data = 44100, bytearray()
            for freq, length in self.TONES[name]:
                n = int(rate * length)
                for i in range(n):
                    env = min(1, i / 400) * (1 - i / n) ** 1.3
                    x = math.sin(2 * math.pi * freq * i / rate) + .25 * math.sin(4 * math.pi * freq * i / rate)
                    data += struct.pack("<hh", *[int(15000 * env * x)] * 2)
            with wave.open(path + ".neu", "wb") as w:
                w.setnchannels(2)
                w.setsampwidth(2)
                w.setframerate(rate)
                w.writeframes(bytes(data))
            os.replace(path + ".neu", path)
        return path

    def find(self):
        """Karte mit den Lautsprechern. Oft steht der Monitor-Ausgang (HDMI) an erster Stelle."""
        rc, out = run(["env", "LC_ALL=C", "aplay", "-l"], 10)
        cards = re.findall(r"^card (\d+): .*?device (\d+): (.*)$", out, re.M)
        good = [c for c in cards if "hdmi" not in c[2].lower() and "displayport" not in c[2].lower()]
        return (good or cards or [None])[0]

    def volume(self, percent):
        card = self.card = self.card or self.find()
        if card:
            for name in ("Master", "Speaker", "Headphone", "PCM"):
                level = percent if name == "Master" else 100
                run(["amixer", "-q", "-c", card[0], "sset", name, "%d%%" % level, "unmute"], 10)

    def play(self, name, percent):
        def go():
            with self.lock:
                try:
                    self.volume(percent)
                    if self.card:
                        rc, out = run(["aplay", "-q", "-D", "plughw:%s,%s" % self.card[:2], self.file(name)], 15)
                        if rc:
                            log("ton", out[-200:])
                            self.card = None
                except Exception as e:
                    log("ton", e)
        threading.Thread(target=go, daemon=True).start()


# ------------------------------------------------------------- Restzeit

class Meter:
    """Ein Balken über alle Schritte, geschätzt aus gemessenem Tempo."""
    DEFAULT = {"mp3": 2.5e6, "audio": 450, "send": 8e6}

    def __init__(self, station, title, num, plan):
        self.st, self.title, self.num, self.plan = station, title, num, plan  # [(Art, Text, Menge)]
        self.begin, self.i, self.frac, self.last = time.time(), -1, 0, 0

    def speed(self, kind):
        return self.st.db.setdefault("speed", {}).get(kind) or self.DEFAULT[kind]

    def start(self, offset=0):
        self.i += 1
        self.t0, self.offset = time.time(), offset
        self.set(offset)

    def set(self, done):
        self.st.last_active = now = time.time()
        kind, text, total = self.plan[self.i]
        if now - self.last < .4 and done < total and done > self.offset:
            return
        self.last = now
        took, got = now - self.t0, done - self.offset
        v = got / took if took > 8 and got > 0 else self.speed(kind)
        eta = max(0, total - done) / v + sum(t / self.speed(k) for k, _, t in self.plan[self.i + 1:])
        self.frac = max(self.frac, min(.995, (now - self.begin) / (now - self.begin + eta + .01)))
        if len(self.plan) > 1:
            text = "Schritt %d von %d: %s" % (self.i + 1, len(self.plan), text)
        self.st.show("work", title=self.title, num=self.num, step=text, frac=self.frac, eta=eta)

    def stop(self, done):
        took, got = time.time() - self.t0, done - self.offset
        if took > 15 and got > 0:
            kind = self.plan[self.i][0]
            self.st.db["speed"][kind] = got / took


# -------------------------------------------------------------------- Ablauf

class Station(threading.Thread):
    BUSY = ("work", "plug", "name", "again", "back")

    def __init__(self, cd=None, phone=None):
        super().__init__(daemon=True)
        os.makedirs(LIB, exist_ok=True)
        os.makedirs(COVERS, exist_ok=True)
        self.lock = threading.RLock()
        self.cd, self.phone = cd or CD(), phone or Phone()
        self.sound = Sound()
        self.inbox = queue.Queue()   # Antworten auf Fragen
        self.jobs = queue.Queue()    # Aufträge aus der Hörbuch-Ansicht
        self.wanted = queue.Queue()  # Titel, für die ein Bild gesucht wird
        self.db = self.load()
        self.total = 0
        self.handled = False     # aktuelle CD ist erledigt, warten bis sie raus ist
        self.view = {"screen": "wait", "phone": False, "hint": "", "cd": False}
        self.books, self.archive, self.rev = {}, {}, 0
        self.job, self.note = "", (0, "")
        self.newer = 0           # neuere Versionsnummer, falls es eine gibt
        self.last_active = time.time()
        self.books_stale = self.covers_stale = True
        self.refresh_archive()

    # -- Gedächtnis

    def load(self):
        try:
            with open(STATE) as f:
                db = json.load(f)
        except (OSError, ValueError):
            db = {}
        for k, v in (("discs", {}), ("phones", {}), ("last", None), ("meta", {}), ("pending", {}),
                     ("speed", {}), ("set", {})):
            db.setdefault(k, v)
        return db

    def save(self):
        with self.lock:
            tmp = STATE + ".neu"
            with open(tmp, "w") as f:
                json.dump(self.db, f, ensure_ascii=False, indent=1)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, STATE)

    def setting(self, name, value=None):
        if value is not None:
            with self.lock:
                self.db["set"][name] = value
            self.save()
        return self.db["set"].get(name, {"sound": True, "volume": 80, "big": False, "sort": "neu"}[name])

    def meta(self, title, **kw):
        with self.lock:
            m = self.db["meta"].setdefault(title, {})
            m.update(kw)
            return m

    # -- Anzeige

    def show(self, screen=None, **kw):
        v = dict(self.view)
        old = v["screen"]
        if screen:
            v = {k: v[k] for k in ("phone", "hint", "cd")}
            v["screen"] = screen
        v.update(kw)
        self.view = v
        if screen and screen != old:
            tone = {"done": "done", "name": "ask", "again": "ask", "plug": "ask", "back": "ask",
                    "error": "error"}.get(screen)
            if tone and self.setting("sound"):
                self.sound.play(tone, self.setting("volume"))

    def tell(self, text):
        self.note = (self.note[0] + 1, text)

    def refresh_archive(self):
        """Was liegt fertig eingelesen auf dem Laptop?"""
        out = {}
        for key, d in self.db["discs"].items():
            if d["files"] and self.cached(self.folder(key), d["files"]):
                b = out.setdefault(d["title"], {"cds": {}, "size": 0, "parts": 0, "secs": 0, "keys": []})
                size = sum(d["files"].values())
                b["cds"][d["cd"]] = {"size": size, "parts": len(d["files"])}
                b["size"] += size
                b["parts"] += len(d["files"])
                b["secs"] += d.get("secs") or 0
                b["keys"].append(key)
        self.archive = out
        self.rev += 1

    # -- Warten auf Antworten

    def same_disc(self, key):
        try:
            return self.cd.read()["id"] == key
        except Problem:
            return False

    def wait_answer(self, *kinds, keep=None):
        """Auf Knopfdruck warten. None, wenn die CD herausgenommen wird.
        Mit keep (Kennung der CD) darf sie zum Nachsehen raus; None dann erst
        bei einer anderen CD oder nach zehn Minuten ohne CD."""
        gone = 0
        while not self.inbox.empty():
            self.inbox.get()
        while True:
            try:
                msg = self.inbox.get(timeout=1)
                self.last_active = time.time()
                if msg[0] in kinds:
                    return msg
            except queue.Empty:
                self.check_phone()
                st = self.cd.status()
                if st == CD.NONE:
                    if not keep or (gone and time.time() - gone > 600):
                        return None
                    gone = gone or time.time()
                elif st == CD.READY and gone:
                    gone = 0
                    if not self.same_disc(keep):
                        return None
                self.check_idle()

    def check_idle(self):
        if time.time() - self.last_active > IDLE_OFF:
            log("lange nichts passiert, schalte aus")
            power_off()
            self.last_active = time.time()

    # -- Schleife

    def run(self):
        threading.Thread(target=self.helper, daemon=True).start()
        while True:
            try:
                self.step()
            except Problem as e:
                self.finish("error", str(e))
            except Exception:
                log(traceback.format_exc())
                self.finish("error", "Das hat leider nicht geklappt.\nBitte CD nochmal einlegen.")
            time.sleep(0.5)

    def check_phone(self):
        was = self.view["phone"]
        ok, hint = self.phone.poll()
        if ok and (not was or self.books_stale):
            try:
                self.books = self.phone.books()
                self.books_stale, self.covers_stale = False, True
                self.rev += 1
            except OSError as e:
                log("liste", e)
                self.phone.unmount()
                ok = False
        if ok != was or hint != self.view["hint"]:
            self.last_active = time.time()
            self.rev += 1
        self.show(phone=ok, hint=hint)
        return ok

    def finish(self, screen, text="", **kw):
        self.handled = True
        self.last_active = time.time()
        self.show(screen, text=text, **kw)
        self.cd.eject()

    def step(self):
        ok = self.check_phone()
        try:
            job = self.jobs.get_nowait()
        except queue.Empty:
            job = None
        if job:
            self.last_active = time.time()
            self.do_job(job)
            return
        if ok and self.covers_stale:
            self.covers_stale = False
            self.sync_covers()
        st = self.cd.status()
        self.show(cd=st == CD.READY and not self.handled, loading=st == CD.LOADING)
        if st == CD.NONE:
            self.handled = False
        if st != CD.READY or self.handled:
            self.check_idle()
            return
        self.last_active = time.time()
        if self.view["screen"] != "wait":
            self.show("wait", cd=True)
        level = battery()
        if ok and (level is None or level >= LOW_BATTERY):
            self.process()
        else:
            self.check_idle()

    # -- Eine CD von Anfang bis Ende

    def process(self):
        self.show("work", title="", num=0, step="CD wird erkannt …", frac=0, eta=None)
        info = self.cd.read()
        key = info["id"]
        disc = self.db["discs"].get(key)
        if disc is None:
            named = self.db["pending"].get(key) or self.name_disc(info)
            if named is None:
                self.show("wait")
                return
            disc = {"title": named[0], "cd": named[1], "files": {}}
            # Namen gleich merken: Geht der Strom weg, fragt er nicht nochmal
            self.db["pending"][key] = [disc["title"], disc["cd"]]
            self.meta(disc["title"], **({"total": self.total} if self.total else {}))
            self.save()
        phones = self.db["phones"]
        there = False
        if disc["files"]:
            self.wait_phone()
            there = self.phone.has(disc["title"], disc["cd"], disc["files"])
        if there or key in phones.get(self.phone.id, {}):
            self.show("again", title=disc["title"], num=disc["cd"], there=there)
            answer = (self.wait_answer("again", "skip", "edit") or ("skip",))[0]
            if answer == "edit":
                if not self.edit_disc(key, disc, info):
                    self.show("wait")
                    return
            elif answer == "skip":
                self.finish("done", "Gut, nichts kopiert.", title=disc["title"], num=disc["cd"])
                return
        title, num = disc["title"], disc["cd"]
        self.wanted.put(title)

        folder = self.folder(key)
        ready = bool(disc["files"]) and self.cached(folder, disc["files"])
        if ready:
            meter = Meter(self, title, num, [("send", "Aufs Handy kopieren", sum(disc["files"].values()))])
        else:
            units = info.get("units") or [20000] * len(info["tracks"])
            amount = sum(units)
            size = amount if info["kind"] == "mp3" else amount * 16000 // 75
            meter = Meter(self, title, num, [(info["kind"], "CD lesen", amount),
                                             ("send", "Aufs Handy kopieren", size)])
            disc["files"] = self.fetch(info, units, folder, title, num, meter)
            disc["secs"] = self.length(folder, disc["files"])
        with self.lock:
            self.db["discs"][key] = disc
            self.db["pending"].pop(key, None)
            self.db["last"] = title
        self.meta(title).setdefault("added", int(time.time()))
        self.save()
        self.refresh_archive()

        meter.plan[-1] = ("send", "Aufs Handy kopieren", sum(disc["files"].values()))
        self.send(key, disc, meter)
        self.books_stale = True
        self.check_phone()
        self.finish("done", "", title=title, num=num, gaps=self.gaps(title))

    def gaps(self, title):
        b = self.books.get(title) or {"cds": {}}
        return sorted(missing(b["cds"], self.db["meta"].get(title, {}).get("total")))

    @staticmethod
    def folder(key):
        return os.path.join(LIB, discid_of(key))

    @staticmethod
    def cached(folder, files):
        return all(Phone._same(os.path.join(folder, f), s) for f, s in files.items())

    @staticmethod
    def length(folder, files):
        try:
            import mutagen
            return int(sum(mutagen.File(os.path.join(folder, f)).info.length for f in files))
        except Exception as e:
            log("dauer", e)
            return 0

    def used(self, title, but=None):
        return {d["cd"] for k, d in self.db["discs"].items()
                if d["title"].lower() == title.lower() and k != but}

    def next_cd(self, title):
        return max(self.used(title) or {0}) + 1

    # -- Name

    def name_disc(self, info, now=None):
        """Titel und CD-Nummer herausfinden, notfalls fragen. now: (Titel, Nr) zum Ändern"""
        self.total = 0
        found = now or (lookup(info["id"]) if info["kind"] == "audio" else self.tags(info))
        if found and not now and found[1] not in self.used(found[0]):
            return found
        last = None if now else self.db.get("last")
        guess = found[0] if found else ""
        titles = sorted({d["title"] for d in self.db["discs"].values()}, key=str.lower)
        self.show("name", guess=guess, last=last, now=now[1] if now else 0,
                  next={t: self.next_cd(t) for t in titles}, err="")
        while True:
            msg = self.wait_answer("name", "cancel", keep=info["id"])
            if msg is None or msg[0] == "cancel":
                return None
            title, num = clean(msg[1]), max(1, min(99, int(msg[2])))
            for t in titles:                 # gleiche Schreibweise wie beim ersten Mal
                if t.lower() == title.lower() and not now:
                    title = t
            if not title:
                self.show(err="Bitte einen Titel eintippen.")
            elif num in self.used(title, info["id"]):
                self.show(err="CD %d von „%s“ gibt es schon." % (num, title))
            else:
                return (title, num) if self.disc_back(info["id"]) else None

    def disc_back(self, key):
        """Nach dem Eintippen: Liegt die CD (wieder) im Laufwerk?"""
        gone = time.time()
        if self.cd.status() == CD.READY:
            return True
        self.show("back")
        while time.time() - gone < 600:
            self.check_phone()
            if self.cd.status() == CD.READY:
                return self.same_disc(key)
            time.sleep(1)
        return False

    def edit_disc(self, key, disc, info):
        """Titel oder Nummer einer schon kopierten CD berichtigen."""
        named = self.name_disc(info, now=(disc["title"], disc["cd"]))
        if not named:
            return False
        old = (disc["title"], disc["cd"])
        if named != old:
            self.wait_phone()
            if self.phone.kind == "android":
                try:
                    self.phone.delete(*old)
                except OSError as e:
                    log("ändern", e)
            self.relabel(key, disc, *named)
            self.books_stale = True
        return True

    def relabel(self, key, disc, title, num):
        """CD im Gedächtnis und auf der Festplatte umbenennen."""
        folder, files = self.folder(key), {}
        for f, size in disc["files"].items():
            m = re.search(r" - (\d+\.\w+)$", f)
            new = "%s - CD %02d - %s" % (title, num, m[1] if m else f)
            if os.path.exists(os.path.join(folder, f)):
                os.replace(os.path.join(folder, f), os.path.join(folder, new))
            files[new] = size
        with self.lock:
            disc.update(title=title, cd=num, files=files)
            for sent in self.db["phones"].values():
                sent.pop(key, None)
        self.save()

    def tags(self, info):
        """Bei MP3-CDs steht der Titel oft schon in den Dateien."""
        try:
            import mutagen
            with mounted() as root:
                t = mutagen.File(os.path.join(root, info["tracks"][0]), easy=True)
            if not t or not t.tags:
                return None
            album = (t.tags.get("album") or [""])[0]
            num = re.match(r"(\d+)(?:/(\d+))?", (t.tags.get("discnumber") or [""])[0])
            m = re.search(r"[\s,(\[-]*(?:CD|Disc|Disk)\s*(\d+)[)\]]*\s*$", album, re.I)
            if m:
                album = album[:m.start()]
            album = clean(album)
            if len(album) < 3 or re.search(r"unknown|unbekannt|^audio ?cd$|^track", album, re.I):
                return None
            self.total = int(num[2]) if num and num[2] else 0
            return album, int(m[1]) if m else int(num[1]) if num else 1
        except Exception as e:
            log("tags", e)
            return None

    # -- Einlesen

    def fetch(self, info, units, folder, title, num, meter):
        """CD auf den Laptop lesen. Schon gelesene Teile von einem Abbruch bleiben."""
        self.make_room()
        os.makedirs(folder, exist_ok=True)
        tracks = info["tracks"]
        base = "%s - CD %02d - " % (title, num)
        width = max(2, len(str(len(tracks))))
        mp3 = info["kind"] == "mp3"
        names = [base + str(i).zfill(width) + (os.path.splitext(str(t))[1].lower() if mp3 else ".mp3")
                 for i, t in enumerate(tracks, 1)]
        for f in os.listdir(folder):
            if f not in names:
                os.remove(os.path.join(folder, f))

        def have(i):
            p = os.path.join(folder, names[i])
            return Phone._same(p, units[i]) if mp3 else os.path.exists(p)
        done = sum(u for i, u in enumerate(units) if have(i))
        meter.start(done)
        source = mounted() if mp3 else contextlib.nullcontext()
        try:
            with source as root:
                for i, t in enumerate(tracks):
                    if have(i):
                        continue
                    part = os.path.join(folder, "teil.tmp")
                    if mp3:
                        copy_file(os.path.join(root, t), part, lambda n: meter.set(done + n), sync=True)
                    else:
                        self.rip(t, part, title, num, i + 1, len(tracks), units[i],
                                 lambda n: meter.set(done + n))
                    os.replace(part, os.path.join(folder, names[i]))
                    done += units[i]
                    if i == 0 and not self.meta(title).get("cover"):
                        self.save_cover(title, os.path.join(folder, names[0]))
        except OSError as e:
            log("lesen", e)
            if self.cd.status() != CD.READY:
                raise Problem("Die CD wurde zu früh herausgenommen.\nBitte nochmal einlegen.")
            raise Problem("Die CD lässt sich nicht ganz lesen.\nBitte abwischen und nochmal einlegen.")
        meter.stop(done)
        return {n: os.path.getsize(os.path.join(folder, n)) for n in names}

    def rip(self, track, out, title, num, i, total, sectors, progress):
        wav = os.path.join(HOME, "spur.wav")
        # Erst gründlich. Hängt es an einem Kratzer, einmal ohne Fehlerkorrektur.
        for extra in ([], ["-Z"]):
            if self.cd.status() != CD.READY:
                raise Problem("Die CD wurde zu früh herausgenommen.\nBitte nochmal einlegen.")
            if os.path.exists(wav):
                os.remove(wav)
            p = subprocess.Popen(["cdparanoia", "-q", "-d", CDDEV] + extra + ["--", str(track), wav],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            end = time.time() + 900
            while p.poll() is None and time.time() < end:
                time.sleep(.3)
                with contextlib.suppress(OSError):
                    progress(min(sectors, os.path.getsize(wav) // 2352) * .95)
            if p.poll() is None:
                p.kill()
                p.wait()
            elif p.returncode == 0 and os.path.exists(wav) and os.path.getsize(wav) > 44:
                break
            log("cdparanoia", track, p.returncode)
        else:
            raise Problem("Die CD hat Kratzer oder ist schmutzig.\nBitte abwischen und nochmal einlegen.")
        rc, msg = run(["lame", "--quiet", "-b", "128", "--id3v2-only", "--tl", title,
                       "--tt", "CD %d, Teil %d" % (num, i), "--tn", "%d/%d" % (i, total),
                       "--tv", "TPOS=%d" % num, wav, out], 900)
        if os.path.exists(wav):
            os.remove(wav)
        if rc:
            log("lame", msg[-300:])
            raise Problem("Umwandeln hat nicht geklappt.\nBitte CD nochmal einlegen.")
        with open(out, "rb") as f:
            os.fsync(f.fileno())

    def make_room(self):
        """Alte, schon übertragene Kopien löschen, wenn die Festplatte voll wird."""
        done = {}
        for p in self.db["phones"].values():
            for k, ts in p.items():
                done[k] = max(ts, done.get(k, 0))
        for k in sorted(done, key=done.get):
            if shutil.disk_usage(HOME).free > MIN_FREE:
                return
            shutil.rmtree(self.folder(k), ignore_errors=True)
        if shutil.disk_usage(HOME).free < 1024 ** 3:
            raise Problem("Der Computer ist voll.\nBitte unter „Hörbücher ansehen“\nauf dem Laptop etwas löschen.")

    # -- Aufs Handy

    def wait_phone(self):
        self.last_active = time.time()
        while not self.check_phone():
            if self.view["screen"] != "plug":
                self.show("plug")
            self.check_idle()
            time.sleep(1)
        return True

    def send(self, key, disc, meter, offset=0, first=True):
        if first:
            meter.start()
        size = sum(disc["files"].values())
        for attempt in range(4):
            self.wait_phone()
            try:
                self.phone.copy(disc["title"], disc["cd"], self.folder(key), disc["files"],
                                lambda n: meter.set(offset + n))
                break
            except OSError as e:
                log("kopieren", e)
                self.phone.unmount()
                self.show(phone=False)
                time.sleep(2)
        else:
            raise Problem("Das Handy nimmt die Dateien nicht an.\nBitte entsperren, neu anstecken\n"
                          "und die CD nochmal einlegen.")
        with self.lock:
            self.db["phones"].setdefault(self.phone.id, {})[key] = int(time.time())
        if offset + size >= meter.plan[-1][2]:
            meter.stop(offset + size)
        self.save()

    # -- Aufträge aus der Hörbuch-Ansicht

    def do_job(self, job):
        kind, title = job[0], job[1] if len(job) > 1 else ""
        texts = {"delete_phone": "Wird vom Handy gelöscht …", "delete_laptop": "Wird vom Laptop gelöscht …",
                 "rename": "Wird umbenannt …"}
        self.job = texts.get(kind, "")
        try:
            if kind == "home":
                self.show("wait")
            elif kind == "send":
                self.job_send(title)
            elif kind == "delete_phone":
                self.need_phone()
                self.phone.delete(title)
                with self.lock:
                    sent = self.db["phones"].get(self.phone.id, {})
                    for k in [k for k in sent if self.db["discs"].get(k, {}).get("title") == title]:
                        del sent[k]
                self.save()
                self.tell("„%s“ ist vom Handy gelöscht." % title)
            elif kind == "delete_laptop":
                for k in self.archive.get(title, {}).get("keys", []):
                    shutil.rmtree(self.folder(k), ignore_errors=True)
                self.tell("„%s“ ist vom Laptop gelöscht." % title)
            elif kind == "rename":
                self.job_rename(title, job[2])
        except Problem as e:
            self.job = ""
            if kind == "send":
                self.show("error", text=str(e), nocd=True)
            else:
                self.tell(str(e).replace("\n", " "))
        except OSError as e:
            log("auftrag", job, e)
            self.phone.unmount()
            self.tell("Das hat nicht geklappt. Bitte Handy entsperren und nochmal versuchen.")
        finally:
            self.job = ""
            self.books_stale = True
            self.refresh_archive()

    def need_phone(self):
        if not self.check_phone():
            raise Problem("Bitte zuerst das Handy anstecken.")

    def job_send(self, title):
        """Hörbuch ohne CD vom Laptop aufs Handy kopieren."""
        self.need_phone()
        keys = sorted(self.archive.get(title, {}).get("keys", []), key=lambda k: self.db["discs"][k]["cd"])
        discs = [(k, self.db["discs"][k]) for k in keys]
        if not discs:
            raise Problem("Dieses Hörbuch liegt nicht mehr auf dem Laptop.")
        meter = Meter(self, title, 0, [("send", "Aufs Handy kopieren",
                                        sum(sum(d["files"].values()) for _, d in discs))])
        done = 0
        for i, (k, d) in enumerate(discs):
            self.send(k, d, meter, done, first=i == 0)
            done += sum(d["files"].values())
        self.books_stale = True
        self.check_phone()
        self.show("done", text="", title=title, num=0, nocd=True, gaps=self.gaps(title))

    def job_rename(self, old, new):
        new = clean(new)
        keys = [k for k, d in self.db["discs"].items() if d["title"] == old]
        if not new or new == old:
            return
        if old in self.books or not keys:
            self.need_phone()
        have = set(self.books.get(old, {}).get("cds", {})) - {self.db["discs"][k]["cd"] for k in keys}
        if not keys or have or any(not self.cached(self.folder(k), self.db["discs"][k]["files"]) for k in keys):
            raise Problem("Umbenennen geht nur, wenn alle CDs auch auf dem Laptop gespeichert sind.")
        if new.lower() != old.lower() and (self.used(new) or new in self.books):
            raise Problem("Den Titel „%s“ gibt es schon." % new)
        on_phone = old in self.books
        if on_phone and self.phone.kind != "android":
            raise Problem("Auf dem iPhone bitte in der App BookPlayer umbenennen.")
        for k in keys:
            self.relabel(k, self.db["discs"][k], new, self.db["discs"][k]["cd"])
        with self.lock:
            self.db["meta"][new] = self.db["meta"].pop(old, {})
            if self.db["last"] == old:
                self.db["last"] = new
        self.save()
        self.refresh_archive()
        if on_phone and new.lower() == old.lower():   # für das Handy derselbe Ordner
            self.phone.delete(old)
            self.job_send(new)
        elif on_phone:               # sicherster Weg: neu kopieren, dann das alte löschen
            self.job_send(new)
            self.phone.delete(old)
        self.tell("Heißt jetzt „%s“." % new)

    # -- Bilder und Update-Suche, im Hintergrund

    def cover_path(self, title):
        name = self.db["meta"].get(title, {}).get("cover")
        path = os.path.join(COVERS, name) if name else None
        return path if path and os.path.exists(path) else None

    def store_cover(self, title, data, author=""):
        import io
        from PIL import Image
        img = Image.open(io.BytesIO(data)).convert("RGB")
        if min(img.size) < 80:
            return False
        img.thumbnail((700, 700))
        name = hashlib.sha1(title.encode()).hexdigest()[:20] + ".jpg"
        img.save(os.path.join(COVERS, name), quality=88)
        self.meta(title, cover=name, **({"author": author} if author else {}))
        self.save()
        self.covers_stale = True
        self.rev += 1
        return True

    def save_cover(self, title, path):
        try:
            data = cover_embedded(path)
            if data:
                self.store_cover(title, data)
        except Exception as e:
            log("cover datei", e)

    def sync_covers(self):
        """Bilder in die Hörbuch-Ordner legen, die App auf dem Handy zeigt sie an."""
        for title, b in self.books.items():
            path = self.cover_path(title)
            if path and not b["cover"] and self.phone.kind == "android":
                try:
                    self.phone.put_cover(title, path)
                    b["cover"] = True
                except OSError as e:
                    log("cover handy", e)
                    return

    def helper(self):
        time.sleep(3)
        self.look_for_update()
        for key, d in list(self.db["discs"].items()):    # von Version 1 kopierte CDs nachtragen
            if d["files"] and "secs" not in d and self.cached(self.folder(key), d["files"]):
                d["secs"] = self.length(self.folder(key), d["files"])
        self.refresh_archive()
        asked = set()
        while True:
            try:
                title = self.wanted.get(timeout=20)
            except queue.Empty:
                known = set(self.books) | set(self.archive)
                title = next((t for t in sorted(known) if t not in asked), None)
            if not title or title in asked:
                continue
            asked.add(title)
            m = self.db["meta"].get(title, {})
            if m.get("cover") and "author" in m or time.time() - m.get("tried", 0) < 5 * 86400:
                continue
            try:
                hit = cover_search(title)
                if online():
                    self.meta(title, tried=int(time.time()))
                if hit:
                    if self.cover_path(title):
                        self.meta(title, author=hit[1])
                    else:
                        self.store_cover(title, *hit)
                self.save()
                self.rev += 1
            except Exception as e:
                log("cover", e)

    def look_for_update(self):
        try:
            self.newer = max(0, int(fetch_url(REPO + "VERSION?%d" % time.time()).split()[0]))
            if self.newer <= VERSION:
                self.newer = 0
            self.rev += 1
            return True
        except Exception as e:
            log("update-suche", e)
            return False


def online():
    try:
        fetch_url(REPO + "VERSION", 6)
        return True
    except Exception:
        return False


def battery():
    """Akkustand in Prozent, solange er leerer wird. None am Ladekabel oder ohne Akku."""
    def rd(d, f):
        try:
            with open(os.path.join(d, f)) as fh:
                return fh.read().strip()
        except OSError:
            return ""
    level = None
    for d in glob.glob("/sys/class/power_supply/*"):
        kind = rd(d, "type")
        if kind in ("Mains", "USB") and rd(d, "online") == "1":
            return None
        if kind == "Battery" and rd(d, "scope") != "Device" and rd(d, "status") == "Discharging":
            cap = rd(d, "capacity")
            level = max(level or 0, int(cap) if cap.isdigit() else 50)
    return level


def power_off():
    run(["sudo", "-n", "/usr/bin/systemctl", "poweroff"], 20)


# -------------------------------------------------------------------- Fenster

BG, CARD, INK, SOFT = "#F6F1E7", "#FFFFFF", "#23302B", "#66716B"
GREEN, GREEN_BG, AMBER, AMBER_BG, RED = "#1F7A4D", "#DDF0E4", "#8A5A00", "#FBEBC8", "#A8322A"
SAND, LINE = "#E6DFD0", "#CFC6B4"
COVER_COLORS = ("#35605A", "#7A4B3A", "#4A5A8A", "#6B4E71", "#8A6D2F", "#3F6B3F", "#8A3F4E")


def parts_text(n):
    return "1 Teil" if n == 1 else "%d Teile" % n


def eta_text(eta):
    if eta is None:
        return ""
    if eta < 20:
        return "Gleich fertig"
    m = round(eta / 60)
    return "Noch etwa %d Minuten" % m if m > 1 else "Noch etwa 1 Minute"


def ui(station):
    """Baut das Fenster auf. Liefert True, wenn es neu aufgebaut werden soll."""
    import tkinter as tk
    from PIL import Image, ImageDraw, ImageFont, ImageTk
    root = tk.Tk()
    root.title("Hörbuch-Station")
    root.configure(bg=BG)
    w, h = root.winfo_screenwidth(), root.winfo_screenheight()
    root.geometry("%dx%d+0+0" % (w, h))
    root.attributes("-fullscreen", True)
    root.protocol("WM_DELETE_WINDOW", lambda: None)
    big = station.setting("big")
    u = min(h / 768, w / 1200) * (1.17 if big else 1)
    again = {"build": False}

    def F(size, bold=False):
        return ("DejaVu Sans", -int(size * u), "bold" if bold else "normal")

    def px(n):
        return int(n * u)

    def label(parent, text, size, color=INK, bold=False, **kw):
        return tk.Label(parent, text=text, font=F(size, bold), fg=color,
                        bg=kw.pop("bg", parent["bg"]), **kw)

    def button(parent, text, cmd, main=True, size=26, color=None):
        # Farbwechsel beim Überfahren abschalten, das verwirrt nur
        c = dict(bg=color or GREEN, fg="white") if main else dict(bg=SAND, fg=INK)
        return tk.Button(parent, text=text, command=cmd, font=F(size, True), relief="flat", bd=0,
                         activebackground=c["bg"], activeforeground=c["fg"], padx=px(24), pady=px(10),
                         highlightthickness=px(3), highlightbackground=parent["bg"],
                         disabledforeground="#A49C8C", **c)

    def active(_=None):
        station.last_active = time.time()
    root.bind_all("<Key>", active, add="+")
    root.bind_all("<Button>", active, add="+")

    # -- Bilder

    images = {}

    def cover(title, size):
        path = station.cover_path(title)
        key = (title, size, path and os.path.getmtime(path))
        if key not in images:
            if len(images) > 300:
                images.clear()
            img = None
            if path:
                try:
                    img = Image.open(path).convert("RGB")
                    side = min(img.size)
                    if max(img.size) > side * 1.15:       # Buchformat: ganz zeigen
                        img.thumbnail((size, size), Image.LANCZOS)
                        box = Image.new("RGB", (size, size), CARD)
                        box.paste(img, ((size - img.width) // 2, (size - img.height) // 2))
                        img = box
                    else:
                        img = img.resize((size, size), Image.LANCZOS)
                except Exception as e:
                    log("bild", e)
                    img = None
            if img is None:                               # Ersatz: Farbfläche mit Anfangsbuchstaben
                n = int(hashlib.sha1(title.encode()).hexdigest(), 16)
                img = Image.new("RGB", (size, size), COVER_COLORS[n % len(COVER_COLORS)])
                letters = "".join(x[0] for x in re.findall(r"\w+", title)[:2]).upper() or "?"
                font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", int(size * .36))
                ImageDraw.Draw(img).text((size / 2, size / 2), letters, font=font, fill="white", anchor="mm")
            images[key] = ImageTk.PhotoImage(img)
        return images[key]

    # -- rechts: Liste, links: was gerade zu tun ist

    side = tk.Frame(root, bg=CARD, width=int(w * .32))
    side.pack(side="right", fill="y")
    side.pack_propagate(False)
    label(side, "Auf dem Handy", 26, bold=True).pack(anchor="w", padx=px(24), pady=(px(22), 0))
    count = label(side, "", 19, SOFT)
    count.pack(anchor="w", padx=px(24), pady=(0, px(6)))
    off = button(side, "Ausschalten", lambda: ask_off(), main=False, size=22)
    off.pack(side="bottom", fill="x", padx=px(24), pady=(px(4), px(18)))
    button(side, "Hörbücher ansehen", lambda: open_page(p_books), main=False, size=22).pack(
        side="bottom", fill="x", padx=px(24), pady=px(4))
    space_bar = tk.Canvas(side, height=px(10), bg=SAND, highlightthickness=0)
    space_text = label(side, "", 17, SOFT)
    lst = tk.Text(side, font=F(22), fg=INK, bg=CARD, bd=0, highlightthickness=0, wrap="word",
                  cursor="arrow", spacing1=px(5), takefocus=0, state="disabled")
    lst.tag_configure("soft", foreground=SOFT, font=F(17), spacing1=0, spacing3=px(6))
    lst.tag_configure("gap", foreground=RED, font=F(17, True), spacing1=0, spacing3=px(6))
    lst.pack(fill="both", expand=True, padx=px(24))

    main = tk.Frame(root, bg=BG)
    main.pack(side="left", fill="both", expand=True)
    warn = tk.Label(main, font=F(27, True), pady=px(14), padx=px(20))
    body = tk.Frame(main, bg=BG)
    body.place(relx=.5, rely=.5, anchor="center", relwidth=.88)
    wrap = int(w * .68 * .86)
    send = station.inbox.put

    def ask_off():
        busy = station.view["screen"] in ("work", "plug")
        box = tk.Frame(root, bg=BG)
        box.place(relx=0, rely=0, relwidth=1, relheight=1)
        inner = tk.Frame(box, bg=BG)
        inner.place(relx=.5, rely=.5, anchor="center")
        label(inner, "Computer ausschalten?", 44, bold=True).pack(pady=px(12))
        if busy:
            label(inner, "Es wird gerade noch kopiert.", 28, AMBER).pack()
        row = tk.Frame(inner, bg=BG)
        row.pack(pady=px(30))

        def go():
            for c in inner.winfo_children():
                c.destroy()
            label(inner, "Wird ausgeschaltet …", 44, bold=True).pack()
            threading.Thread(target=power_off, daemon=True).start()
        button(row, "Ja, ausschalten", go).pack(side="left", padx=px(12))
        button(row, "Nein, zurück", box.destroy, main=False).pack(side="left", padx=px(12))

    def tile(parent, num, done, title, text):
        c = GREEN_BG if done else CARD
        f = tk.Frame(parent, bg=c)
        f.pack(fill="x", pady=px(12))
        label(f, "✓" if done else num, 58, GREEN if done else AMBER, True, width=2).pack(
            side="left", padx=px(16), pady=px(22))
        t = tk.Frame(f, bg=c)
        t.pack(side="left", fill="x", expand=True)
        label(t, title, 34, GREEN if done else INK, True, anchor="w").pack(fill="x")
        if text:
            label(t, text, 23, SOFT, anchor="w", justify="left", wraplength=int(wrap * .74)).pack(fill="x")

    def cdname(v):
        return "%s, CD %d" % (v["title"], v["num"]) if v.get("num") else v["title"]

    # -- die einzelnen Bildschirme

    def s_wait(v):
        label(body, "Hörbuch aufs Handy", 46, bold=True).pack(anchor="w", pady=(0, px(18)))
        tile(body, "1", v["phone"], "Handy ist verbunden" if v["phone"] else "Handy anstecken",
             "" if v["phone"] else v["hint"] or "Mit dem Kabel an den Computer, dann entsperren")
        busy = v.get("loading") and not v["cd"]
        tile(body, "2", v["cd"], "CD ist eingelegt" if v["cd"] else "CD einlegen",
             "" if v["cd"] else "CD wird geladen …" if busy else "Bedruckte Seite nach oben")
        label(body, "Danach geht alles von allein.", 24, SOFT).pack(anchor="w", pady=px(14))

    def s_work(v):
        if v["title"]:
            row = tk.Frame(body, bg=BG)
            row.pack(fill="x", pady=(0, px(16)))
            tk.Label(row, image=cover(v["title"], px(150)), bg=BG, bd=0).pack(side="left", padx=(0, px(22)))
            label(row, cdname(v), 38, bold=True, wraplength=wrap - px(190), justify="left").pack(side="left")
        body.eta = label(body, "", 34, GREEN, True)
        body.eta.pack(anchor="w")
        body.bar = tk.Canvas(body, height=px(40), bg=SAND, highlightthickness=0)
        body.bar.pack(fill="x", pady=px(12))
        body.fill = body.bar.create_rectangle(0, 0, 0, px(40), fill=GREEN, width=0)
        body.step = label(body, "", 24, SOFT)
        body.step.pack(anchor="w")
        label(body, "Bitte CD und Handy so lassen." if v.get("num") or not v["title"] else
              "Bitte Handy angesteckt lassen.", 26, justify="left").pack(anchor="w", pady=px(16))
        update_work(v)

    def update_work(v):
        body.eta.configure(text=eta_text(v["eta"]))
        body.step.configure(text=v["step"])
        body.bar.coords(body.fill, 0, 0, int(w * .68 * .88 * v["frac"]), px(40))

    def s_plug(v):
        label(body, "Bitte Handy wieder anstecken", 42, bold=True, wraplength=wrap,
              justify="left").pack(anchor="w")
        label(body, v["hint"] or "Danach geht es von allein weiter.", 28, SOFT, wraplength=wrap,
              justify="left").pack(anchor="w", pady=px(16))

    def s_back(v):
        label(body, "Bitte die CD wieder einlegen", 42, bold=True, wraplength=wrap,
              justify="left").pack(anchor="w")
        label(body, "Danach geht es von allein weiter.", 28, SOFT).pack(anchor="w", pady=px(16))

    def s_done(v):
        label(body, "✓", 100, GREEN, True).pack()
        label(body, v["text"] or "Fertig!", 48, bold=True).pack()
        if not v["text"]:
            label(body, cdname(v) + "\nist jetzt auf dem Handy.", 28, wraplength=wrap).pack(pady=px(10))
        if v.get("gaps"):
            label(body, "Es fehlt noch: " + cds_text(v["gaps"]), 26, AMBER, True, wraplength=wrap).pack()
        if v.get("nocd"):
            button(body, "Zurück zum Start", lambda: station.jobs.put(("home",))).pack(pady=px(24))
        else:
            label(body, "CD herausnehmen.\nNächste CD einlegen oder ausschalten.", 28, SOFT).pack(pady=px(18))

    def s_again(v):
        label(body, "Diese CD hast du schon" if v["there"] else "Diese CD war schon mal dran", 42,
              bold=True, wraplength=wrap, justify="left").pack(anchor="w")
        label(body, cdname(v) + ("\nist schon auf dem Handy." if v["there"] else
              "\nwurde schon kopiert, ist aber nicht mehr\nauf dem Handy zu finden."), 28,
              wraplength=wrap, justify="left").pack(anchor="w", pady=px(18))
        a = button(body, "Nicht nochmal kopieren", lambda: send(("skip",)), main=v["there"])
        b = button(body, "Nochmal kopieren", lambda: send(("again",)), main=not v["there"])
        for x in ((a, b) if v["there"] else (b, a)):
            x.pack(fill="x", pady=px(8))
        button(body, "Titel oder CD-Nummer ist falsch", lambda: send(("edit",)), False, 20).pack(
            fill="x", pady=px(8))

    def s_name(v):
        num = tk.IntVar(value=v.get("now") or v["next"].get(v["guess"], 1))
        label(body, "Was ist richtig?" if v.get("now") else "Wie heißt das Hörbuch?", 42, bold=True).pack(anchor="w")
        if v["last"]:
            n = v["next"].get(v["last"], 1)
            b = button(body, "%s, CD %d" % (v["last"], n), lambda: send(("name", v["last"], n)))
            b.configure(wraplength=wrap - px(60))
            b.pack(fill="x", pady=(px(18), px(6)))
            label(body, "oder anderen Titel eintippen (steht auf der CD):", 23, SOFT).pack(anchor="w", pady=(px(12), 0))
        else:
            label(body, "Steht auf der CD. Du darfst sie kurz herausnehmen.", 23, SOFT).pack(
                anchor="w", pady=(px(12), 0))
        e = entry(body, v["guess"])
        e.pack(fill="x", ipady=px(8), pady=px(8))
        row = tk.Frame(body, bg=BG)
        row.pack(fill="x", pady=px(10))
        button(row, "−", lambda: num.set(max(1, num.get() - 1)), False).pack(side="left")
        shown = label(row, "", 32, bold=True, width=6)
        shown.pack(side="left", padx=px(6))
        button(row, "+", lambda: num.set(min(99, num.get() + 1)), False).pack(side="left")
        upd = lambda *_: shown.configure(text="CD %d" % num.get())
        num.trace_add("write", upd)
        upd()

        def ok(_=None):
            send(("name", e.get(), num.get()))
        button(row, "Weiter", ok).pack(side="right")
        if v.get("now"):
            button(row, "Abbrechen", lambda: send(("cancel",)), False).pack(side="right", padx=px(8))
        e.bind("<Return>", ok)
        body.err = label(body, v["err"], 24, RED, wraplength=wrap, justify="left")
        body.err.pack(anchor="w")
        e.focus_force()

    def entry(parent, text):
        e = tk.Entry(parent, font=F(32), bg=CARD, fg=INK, relief="flat", insertwidth=px(4),
                     highlightthickness=px(3), highlightcolor=GREEN, highlightbackground=LINE)
        e.insert(0, text)
        e.bind("<Control-a>", lambda _: (e.select_range(0, "end"), "break")[1])
        return e

    def s_error(v):
        label(body, "Das hat nicht geklappt", 42, RED, True).pack(anchor="w")
        label(body, v["text"], 30, wraplength=wrap, justify="left").pack(anchor="w", pady=px(18))
        if v.get("nocd"):
            button(body, "Zurück zum Start", lambda: station.jobs.put(("home",))).pack(anchor="w", pady=px(12))

    screens = dict(wait=s_wait, work=s_work, plug=s_plug, back=s_back, done=s_done, again=s_again,
                   name=s_name, error=s_error)

    # -- Hörbuch-Ansicht: liegt als Seite über dem Startbildschirm

    page = {"frame": None, "fn": None, "args": (), "tab": "phone", "scroll": 0, "canvas": None, "seen": None}

    def close_page():
        if page["frame"]:
            page["frame"].destroy()
        page.update(frame=None, fn=None, canvas=None)

    def open_page(fn, *args, scroll=0):
        old = page["frame"]
        f = tk.Frame(root, bg=BG)
        page.update(frame=f, fn=fn, args=args, canvas=None, seen=page_state())
        fn(f, *args)
        f.place(relx=0, rely=0, relwidth=1, relheight=1)
        if old:
            old.destroy()
        if page["canvas"] and scroll:
            root.update_idletasks()
            page["canvas"].yview_moveto(scroll)

    def page_state():
        return station.rev, station.note, station.job, station.view["phone"], \
            station.view["screen"] in station.BUSY

    def refresh_page():
        fn = page["fn"]
        if fn and page_state() != page["seen"] and not getattr(fn, "fixed", False):
            pos = page["canvas"].yview()[0] if page["canvas"] else 0
            open_page(fn, *page["args"], scroll=pos)

    def header(f, title, back):
        top = tk.Frame(f, bg=BG)
        top.pack(fill="x", padx=px(28), pady=(px(18), px(8)))
        button(top, "← Zurück", back, False, 22).pack(side="left")
        label(top, title, 34, bold=True).pack(side="left", padx=px(22))
        msg = station.job or (station.note[1] if station.note[0] != page.get("read") else "")
        if msg:
            label(f, msg, 22, AMBER if station.job else GREEN, True, bg=AMBER_BG if station.job else GREEN_BG,
                  wraplength=int(w * .9), pady=px(8)).pack(fill="x", padx=px(28), pady=px(4))
            if not station.job:
                n = station.note[0]
                root.after(6000, lambda: page.update(read=n, seen=None))
        return top

    def scroller(f):
        """Rollbare Fläche mit großen Pfeilen, Mausrad und Touchpad."""
        box = tk.Frame(f, bg=BG)
        box.pack(fill="both", expand=True, padx=px(28), pady=(px(6), px(16)))
        nav = tk.Frame(box, bg=BG)
        c = tk.Canvas(box, bg=BG, highlightthickness=0)
        c.pack(side="left", fill="both", expand=True)
        inner = tk.Frame(c, bg=BG)
        win = c.create_window(0, 0, window=inner, anchor="nw")
        c.bind("<Configure>", lambda e: c.itemconfigure(win, width=e.width))

        def sized(_=None):
            c.configure(scrollregion=(0, 0, 1, inner.winfo_reqheight()))
            if inner.winfo_reqheight() > c.winfo_height() > 1:
                nav.pack(side="right", fill="y", padx=(px(10), 0), before=c)
        inner.bind("<Configure>", sized)
        c.bind("<Configure>", sized, add="+")

        def move(n):
            if inner.winfo_reqheight() > c.winfo_height():
                c.yview_scroll(n, "units")
        c.configure(yscrollincrement=px(40))
        button(nav, "▲", lambda: move(-6), False).pack(side="top")
        button(nav, "▼", lambda: move(6), False).pack(side="bottom")
        for seq, n in (("<Button-4>", -2), ("<Button-5>", 2), ("<Up>", -2), ("<Down>", 2),
                       ("<Prior>", -10), ("<Next>", 10)):
            f.bind_all(seq, lambda e, n=n: page["canvas"] is c and move(n))
        page["canvas"] = c
        return inner

    def info(title):
        """Alles, was wir über ein Hörbuch wissen."""
        p = station.books.get(title) if station.view["phone"] else None
        a = station.archive.get(title)
        m = station.db["meta"].get(title, {})
        nums = set(p["cds"] if p else ()) | set(a["cds"] if a else ())
        return p, a, m, nums, missing(nums, m.get("total"))

    def p_books(f):
        header(f, "Hörbücher", close_page)
        row = tk.Frame(f, bg=BG)
        row.pack(fill="x", padx=px(28), pady=px(4))

        def tab(name):
            page["tab"] = name
            open_page(p_books)
        shelf = station.books if page["tab"] == "phone" else station.archive
        if page["tab"] == "phone" and not station.view["phone"]:
            shelf = {}
        n_phone = str(len(station.books)) if station.view["phone"] else "–"
        for name, text in (("phone", "Auf dem Handy (%s)" % n_phone),
                           ("laptop", "Auf dem Laptop (%d)" % len(station.archive))):
            button(row, text, lambda n=name: tab(n), page["tab"] == name, 21).pack(side="left", padx=(0, px(8)))
        button(row, "Einstellungen", lambda: open_page(p_settings), False, 21).pack(side="right")
        newest = station.setting("sort") == "neu"

        def sort():
            station.setting("sort", "abc" if newest else "neu")
            open_page(p_books)
        if len(shelf) > 1:
            button(row, "Neueste zuerst" if newest else "Von A bis Z", sort, False, 21).pack(side="right", padx=px(8))
        text = ""
        if page["tab"] == "phone" and station.view["phone"]:
            text = "Zusammen %s" % size_text(sum(b["size"] for b in shelf.values())) if shelf else ""
            if station.phone.space:
                text += (" · " if text else "") + "%s frei auf dem Handy" % size_text(station.phone.space[0])
        elif page["tab"] == "laptop":
            text = "Diese Hörbücher kannst du ohne CD aufs Handy kopieren. %s frei." % size_text(
                shutil.disk_usage(HOME).free)
        if text:
            label(f, text, 19, SOFT).pack(anchor="w", padx=px(30), pady=(px(4), 0))
        inner = scroller(f)
        if not shelf:
            label(inner, "Bitte zuerst das Handy anstecken." if page["tab"] == "phone" and not station.view["phone"]
                  else "Hier ist noch nichts. Leg einfach eine CD ein.", 28, SOFT).pack(pady=px(60))
            return
        key = (lambda t: natural(t))
        titles = sorted(shelf, key=key)
        if newest:
            titles.sort(key=lambda t: -station.db["meta"].get(t, {}).get("added", 0))
        for t in titles:
            card(inner, t, shelf[t])

    def card(parent, title, b):
        p, a, m, nums, gaps = info(title)
        f = tk.Frame(parent, bg=CARD, cursor="hand2")
        f.pack(fill="x", pady=px(5))
        tk.Label(f, image=cover(title, px(92)), bg=CARD, bd=0).pack(side="left", padx=px(12), pady=px(10))
        t = tk.Frame(f, bg=CARD)
        t.pack(side="left", fill="both", expand=True, pady=px(8))
        label(t, title, 25, bold=True, anchor="w", justify="left", wraplength=int(w * .62)).pack(fill="x")
        if m.get("author"):
            label(t, m["author"], 19, SOFT, anchor="w").pack(fill="x")
        parts = [cds_text(b["cds"]) or parts_text(b["parts"]), size_text(b["size"])]
        if a and a["secs"]:
            parts.append(time_text(a["secs"]))
        label(t, " · ".join(parts), 19, SOFT, anchor="w").pack(fill="x")
        if gaps:
            label(t, cds_text(gaps) + (" fehlt" if len(gaps) == 1 else " fehlen"), 19, RED, True, anchor="w").pack(fill="x")
        if page["tab"] == "laptop" and station.view["phone"]:
            label(f, "✓ auf dem Handy" if p else "nicht auf dem Handy", 18, GREEN if p else SOFT,
                  bool(p)).pack(side="right", padx=px(14))

        def click(w_):
            w_.bind("<Button-1>", lambda e: open_page(p_detail, title))
            for c in w_.winfo_children():
                click(c)
        click(f)

    def p_detail(f, title):
        p, a, m, nums, gaps = info(title)
        if not p and not a:
            root.after(1, lambda: open_page(p_books))
            return
        header(f, "Hörbuch", lambda: open_page(p_books))
        inner = scroller(f)
        top = tk.Frame(inner, bg=BG)
        top.pack(fill="x", pady=px(8))
        tk.Label(top, image=cover(title, px(270)), bg=BG, bd=0).pack(side="left", anchor="n", padx=(0, px(28)))
        t = tk.Frame(top, bg=BG)
        t.pack(side="left", fill="both", expand=True, anchor="n")
        wide = w - px(270 + 28 * 3 + 110)
        label(t, title, 34, bold=True, anchor="w", justify="left", wraplength=wide).pack(fill="x")
        if m.get("author"):
            label(t, m["author"], 24, SOFT, anchor="w").pack(fill="x")
        facts = []
        if a and a["secs"]:
            facts.append("Spieldauer: " + time_text(a["secs"]))
        if m.get("added"):
            facts.append("Kopiert am " + time.strftime("%d.%m.%Y", time.localtime(m["added"])))
        if facts:
            label(t, " · ".join(facts), 20, SOFT, anchor="w").pack(fill="x", pady=(px(4), px(8)))
        for ok, yes, no in ((p, "Auf dem Handy", "Nicht auf dem Handy" if station.view["phone"] else "Handy nicht verbunden"),
                            (a, "Auf dem Laptop gespeichert", "Nicht auf dem Laptop gespeichert")):
            text = "✓ %s: %s, %s" % (yes, cds_text(ok["cds"]) or parts_text(ok["parts"]), size_text(ok["size"])) if ok else no
            label(t, text, 21, GREEN if ok else SOFT, bool(ok), anchor="w", justify="left", wraplength=wide).pack(fill="x")
        if gaps:
            label(t, cds_text(gaps) + (" fehlt noch." if len(gaps) == 1 else " fehlen noch."), 22, RED, True,
                  anchor="w").pack(fill="x", pady=px(4))
        acts = tk.Frame(inner, bg=BG)
        acts.pack(fill="x", pady=px(12))
        busy = station.view["screen"] in station.BUSY or bool(station.job)
        phone, android = station.view["phone"], station.phone.kind == "android"
        lacking = a and set(a["cds"]) - set(p["cds"] if p else ())
        if a:
            b = button(acts, "Aufs Handy kopieren" if not p or lacking else "Nochmal aufs Handy kopieren",
                       lambda: (station.jobs.put(("send", title)), close_page()), bool(lacking), 22)
            b.pack(fill="x", pady=px(4))
            if busy or not phone:
                b.configure(state="disabled")
            b = button(acts, "Umbenennen", lambda: open_page(p_rename, title), False, 22)
            b.pack(fill="x", pady=px(4))
            if busy:
                b.configure(state="disabled")
        if p and android:
            b = button(acts, "Vom Handy löschen", lambda: open_page(p_delete, title, "phone"), False, 22)
            b.pack(fill="x", pady=px(4))
            if busy or not phone:
                b.configure(state="disabled")
        elif p:
            label(acts, "Löschen geht beim iPhone in der App BookPlayer.", 20, SOFT).pack(anchor="w", pady=px(4))
        if a:
            b = button(acts, "Vom Laptop löschen", lambda: open_page(p_delete, title, "laptop"), False, 22)
            b.pack(fill="x", pady=px(4))
            if busy:
                b.configure(state="disabled")
        if busy:
            label(acts, "Geht gleich wieder, es wird gerade gearbeitet.", 20, AMBER).pack(anchor="w", pady=px(4))
        for num in sorted(nums):
            d = (p or a)["cds"].get(num) or (a or p)["cds"].get(num)
            row = tk.Frame(inner, bg=CARD)
            row.pack(fill="x", pady=px(2))
            label(row, "CD %d" % num, 21, bold=True, width=7, anchor="w").pack(side="left", padx=px(14), pady=px(6))
            label(row, "%s · %s" % (size_text(d["size"]), parts_text(d["parts"])),
                  20, SOFT).pack(side="left")
            where = [n for n, x in (("Handy", p), ("Laptop", a)) if x and num in x["cds"]]
            label(row, " + ".join(where), 18, SOFT).pack(side="right", padx=px(14))

    def center(f):
        c = tk.Frame(f, bg=BG)
        c.place(relx=.5, rely=.46, anchor="center", relwidth=.8)
        return c

    def p_delete(f, title, where):
        p, a, m, nums, gaps = info(title)
        c = center(f)
        b = p if where == "phone" else a
        if not b:
            root.after(1, lambda: open_page(p_books))
            return
        label(c, "Vom Handy löschen?" if where == "phone" else "Vom Laptop löschen?", 42, bold=True).pack()
        label(c, "%s\n%s" % (title, size_text(b["size"])), 28, wraplength=int(w * .75)).pack(pady=px(14))
        if where == "phone" and a and not set(p["cds"]) - set(a["cds"]) and (p["cds"] or not p["parts"]):
            text, col = "Auf dem Laptop bleibt es gespeichert.\nDu kannst es jederzeit ohne CD zurückholen.", GREEN
        elif where == "phone":
            text, col = "Achtung: Auf dem Laptop ist es nicht vollständig gespeichert.\n" \
                        "Zum Zurückholen brauchst du die CDs.", RED
        elif p and station.view["phone"]:
            text, col = "Auf dem Handy bleibt es erhalten.", GREEN
        else:
            text, col = "Danach brauchst du die CDs, um es wieder aufs Handy zu holen.", AMBER
        label(c, text, 24, col, wraplength=int(w * .75)).pack(pady=px(8))
        row = tk.Frame(c, bg=BG)
        row.pack(pady=px(26))

        def go():
            station.jobs.put(("delete_" + where, title))
            open_page(p_books)
        button(row, "Nein, behalten", lambda: open_page(p_detail, title)).pack(side="left", padx=px(12))
        button(row, "Ja, löschen", go, color=RED).pack(side="left", padx=px(12))
    p_delete.fixed = True

    def p_rename(f, title):
        c = center(f)
        label(c, "Neuer Titel", 42, bold=True).pack(anchor="w")
        e = entry(c, title)
        e.pack(fill="x", ipady=px(8), pady=px(14))
        if title in station.books and station.view["phone"]:
            label(c, "Das Hörbuch wird dafür neu aufs Handy kopiert. Die App dort beginnt dann\n"
                  "wieder am Anfang.", 21, AMBER, justify="left").pack(anchor="w")
        row = tk.Frame(c, bg=BG)
        row.pack(fill="x", pady=px(20))

        def go(_=None):
            if clean(e.get()) and clean(e.get()) != title:
                station.jobs.put(("rename", title, e.get()))
            open_page(p_books)
        button(row, "Speichern", go).pack(side="right")
        button(row, "Abbrechen", lambda: open_page(p_detail, title), False).pack(side="right", padx=px(12))
        e.bind("<Return>", go)
        e.focus_force()
    p_rename.fixed = True

    def p_settings(f):
        header(f, "Einstellungen", lambda: open_page(p_books))
        inner = scroller(f)

        def line(text, sub=""):
            row = tk.Frame(inner, bg=CARD)
            row.pack(fill="x", pady=px(5))
            t = tk.Frame(row, bg=CARD)
            t.pack(side="left", padx=px(18), pady=px(12))
            label(t, text, 25, bold=True, anchor="w").pack(fill="x")
            if sub:
                label(t, sub, 18, SOFT, anchor="w", justify="left", wraplength=int(w * .5)).pack(fill="x")
            return row

        def rebuild():
            station.setting("big", not big)
            again["build"] = True
            root.destroy()
        row = line("Schrift", "Gerade: " + ("groß" if big else "normal"))
        button(row, "Normale Schrift" if big else "Größere Schrift", rebuild, False, 21).pack(side="right", padx=px(14))

        def tone(on=None, step=0):
            if on is not None:
                station.setting("sound", on)
            if step:
                station.setting("volume", max(20, min(100, station.setting("volume") + step)))
            if station.setting("sound"):
                station.sound.play("done", station.setting("volume"))
            open_page(p_settings)
        on = station.setting("sound")
        row = line("Ton", "Lautstärke %d %%" % station.setting("volume") if on else "Aus")
        button(row, "Ton aus" if on else "Ton an", lambda: tone(not on), False, 21).pack(side="right", padx=px(14))
        if on:
            button(row, "Lauter", lambda: tone(step=20), False, 21).pack(side="right")
            button(row, "Leiser", lambda: tone(step=-20), False, 21).pack(side="right", padx=px(8))

        busy = station.view["screen"] in station.BUSY or bool(station.job)
        row = line("Programm", "Version %d. %s" % (VERSION, "Version %d ist da!" % station.newer if station.newer
                                                   else page.get("upd", "")))

        def look():
            page["upd"] = "Suche …"
            open_page(p_settings)

            def go():
                ok = station.look_for_update()
                page["upd"] = "" if station.newer else "Das ist die neueste." if ok else "Kein Internet."
                station.rev += 1
            threading.Thread(target=go, daemon=True).start()
        if station.newer:
            b = button(row, "Jetzt aktualisieren", lambda: open_page(p_update), True, 21)
            if busy:
                b.configure(state="disabled")
        else:
            b = button(row, "Neue Version suchen", look, False, 21)
        b.pack(side="right", padx=px(14))
        row = line("Protokoll", "Zum Abfotografieren, falls etwas nicht klappt (Taste F12)")
        button(row, "Anzeigen", service, False, 21).pack(side="right", padx=px(14))

    def p_update(f):
        c = center(f)
        head = label(c, "Neue Version wird geladen …", 40, bold=True)
        head.pack()
        text = label(c, "Das dauert ein paar Minuten.\nBitte nicht ausschalten und das Ladekabel anstecken.\n"
                     "Danach startet der Computer von allein neu.", 26, SOFT, wraplength=int(w * .75))
        text.pack(pady=px(20))
        result = []

        def go():
            result.append(run(["sudo", "-n", "/usr/local/sbin/hoerbuch-update"], 1800))
            log("update", result[0][0], result[0][1][-600:])

        def watch():
            station.last_active = time.time()
            if not f.winfo_exists():
                return
            if result and result[0][0]:
                head.configure(text="Das hat nicht geklappt")
                text.configure(text="Es bleibt bei der bisherigen Version.\n\n" + result[0][1].strip()[-200:])
                button(c, "Zurück", lambda: open_page(p_settings)).pack()
            else:
                root.after(500, watch)
        threading.Thread(target=go, daemon=True).start()
        watch()
    p_update.fixed = True

    def service(_=None):
        """F12: Protokoll zum Abfotografieren, nochmal F12 oder Klick schließt es."""
        if getattr(root, "service", None):
            root.service.destroy()
            root.service = None
            return
        try:
            with open(os.path.join(HOME, "log.txt"), errors="replace") as f:
                text = "".join(f.readlines()[-32:])
        except OSError as e:
            text = str(e)
        root.service = tk.Label(root, text="Version %d · Schließen: hier klicken\n\n%s" % (VERSION, text),
                                font=("DejaVu Sans Mono", -int(16 * h / 768)), bg="white", fg="black",
                                justify="left", anchor="sw", wraplength=w - px(30))
        root.service.place(relx=0, rely=0, relwidth=1, relheight=1)
        root.service.bind("<Button-1>", service)
    root.bind_all("<F12>", service)

    # -- laufend aktualisieren

    seen = {"main": None, "side": None, "screen": None}

    def draw_side(v):
        rows = []
        if v["phone"]:
            b = station.books
            count.configure(text="1 Hörbuch" if len(b) == 1 else "%d Hörbücher" % len(b))
            rows = sorted(b.items(), key=lambda x: natural(x[0]))
            if station.setting("sort") == "neu":
                rows.sort(key=lambda x: -station.db["meta"].get(x[0], {}).get("added", 0))
        else:
            count.configure(text="Handy nicht verbunden")
        lst.configure(state="normal")
        lst.delete("1.0", "end")
        for i, (t, b) in enumerate(rows):
            gaps = missing(b["cds"], station.db["meta"].get(t, {}).get("total"))
            tag = "t%d" % i
            lst.tag_bind(tag, "<Button-1>", lambda e, t=t: open_page(p_detail, t))
            lst.insert("end", t + "\n", tag)
            lst.insert("end", (cds_text(b["cds"]) + " · " if b["cds"] else "") + size_text(b["size"]) + "\n", ("soft", tag))
            if gaps:
                lst.insert("end", cds_text(gaps) + (" fehlt\n" if len(gaps) == 1 else " fehlen\n"), ("gap", tag))
        lst.configure(state="disabled")
        space_bar.pack_forget()
        space_text.pack_forget()
        if v["phone"] and station.phone.space:
            free, total = station.phone.space
            low = free < 3 * 10 ** 9
            space_text.configure(text="%s frei%s" % (size_text(free), ", bald voll!" if low else ""), fg=RED if low else SOFT)
            space_text.pack(side="bottom", before=lst, anchor="w", padx=px(24), pady=(0, px(8)))
            space_bar.pack(side="bottom", before=lst, fill="x", padx=px(24), pady=(px(8), px(2)))
            space_bar.delete("all")
            space_bar.create_rectangle(0, 0, (w * .32 - px(48)) * (1 - free / total), px(10),
                                       fill=RED if low else GREEN, width=0)

    def check_battery():
        level = battery()
        if level is None:
            warn.pack_forget()
        elif level < LOW_BATTERY:
            warn.configure(text="Akku fast leer (%d %%)! Bitte Ladekabel anstecken" % level,
                           bg=RED, fg="white", wraplength=wrap)
            warn.pack(side="top", fill="x")
        else:
            warn.configure(text="Bitte Ladekabel anstecken (Akku %d %%)" % level,
                           bg=AMBER_BG, fg=AMBER, wraplength=wrap)
            warn.pack(side="top", fill="x")
        root.after(3000, check_battery)

    def tick():
        v = station.view
        if v["screen"] != seen["screen"]:
            # Braucht das Programm eine Antwort, darf keine Seite davorliegen
            if v["screen"] in ("name", "again", "plug", "back", "error") and page["fn"] is not p_update:
                close_page()
            seen["screen"] = v["screen"]
        s = (v["phone"], station.rev, station.setting("sort"))
        if s != seen["side"]:
            seen["side"] = s
            draw_side(v)
        m = dict(v)
        if v["screen"] not in ("wait", "plug"):
            for k in ("phone", "hint", "cd", "loading"):
                m.pop(k, None)
        live = {k: m.pop(k, None) for k in ("err", "frac", "eta", "step")}   # ändern sich ohne Neuaufbau
        if v["screen"] == "work":
            m["bild"] = station.cover_path(v["title"])
        if m != seen["main"]:
            seen["main"] = m
            for c in body.winfo_children():
                c.destroy()
            screens[v["screen"]](v)
        elif v["screen"] == "name":
            body.err.configure(text=live["err"])
        elif v["screen"] == "work":
            update_work(v)
        refresh_page()
        root.after(250, tick)

    tick()
    check_battery()
    root.mainloop()
    return again["build"]


if __name__ == "__main__":
    s = Station()
    s.start()
    while ui(s):
        pass
ENDE_DES_PROGRAMMS
python3 -m py_compile /opt/hoerbuch/hoerbuch.neu.py
chmod 755 /opt/hoerbuch/hoerbuch.neu.py
if cmp -s /opt/hoerbuch/hoerbuch.neu.py /opt/hoerbuch/hoerbuch.py; then
  rm -f /opt/hoerbuch/hoerbuch.neu.py /opt/hoerbuch/hoerbuch.vorher.py
else
  if [ -f /opt/hoerbuch/hoerbuch.vorher.py ]; then mv /opt/hoerbuch/hoerbuch.vorher.py /opt/hoerbuch/hoerbuch.alt.py; fi
  mv /opt/hoerbuch/hoerbuch.neu.py /opt/hoerbuch/hoerbuch.py
fi
# Notbehelf aus der ersten Version entfernen
if [ -L /usr/local/bin/jmtpfs ]; then rm /usr/local/bin/jmtpfs; fi

# Neue Version holen: als root  hoerbuch-update  eingeben
cat > /usr/local/sbin/hoerbuch-update <<'EOF'
#!/bin/bash
set -euo pipefail
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
echo "Lade neue Version ..."
wget -q -O "$T/install.sh" "https://raw.githubusercontent.com/jbj48ybqsf-oss/Hoerbuch-/main/install.sh?$(date +%s)" \
  || { echo "Kein Internet? Es wurde nichts geändert."; exit 1; }
bash -n "$T/install.sh"
bash "$T/install.sh"
systemctl reboot
EOF
chmod 755 /usr/local/sbin/hoerbuch-update

# Fensterverwaltung ohne Menüs und ohne Tastenkürzel
cat > /opt/hoerbuch/openbox.xml <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
  <keyboard/>
  <mouse/>
  <applications><application class="*"><decor>no</decor><focus>yes</focus></application></applications>
</openbox_config>
EOF

cat > /opt/hoerbuch/sitzung.sh <<'EOF'
#!/bin/sh
# Läuft im Vollbild; stürzt das Programm ab, startet es neu.
xset s off -dpms s noblank
setxkbmap de
xsetroot -solid '#F6F1E7' -cursor_name left_ptr
openbox --config-file /opt/hoerbuch/openbox.xml &
mkdir -p "$HOME/hoerbuch"
LOG="$HOME/hoerbuch/log.txt"
[ -f "$LOG" ] && tail -n 2000 "$LOG" > "$LOG.alt" && mv "$LOG.alt" "$LOG"
PROG=/opt/hoerbuch/hoerbuch.py
FEHLER=0
while true; do
  BEGINN=$(date +%s)
  /usr/bin/python3 "$PROG" 2>> "$LOG"
  # Dreimal gleich nach dem Start abgestürzt: zurück zur vorherigen Version
  if [ $(($(date +%s) - BEGINN)) -lt 25 ]; then FEHLER=$((FEHLER + 1)); else FEHLER=0; fi
  if [ $FEHLER -ge 3 ] && [ -f /opt/hoerbuch/hoerbuch.alt.py ]; then
    echo "Neue Version startet nicht, nehme die vorherige" >> "$LOG"
    PROG=/opt/hoerbuch/hoerbuch.alt.py
  fi
  sleep 2
done
EOF
chmod 755 /opt/hoerbuch/sitzung.sh

cat > "/home/$NUTZER/.bash_profile" <<'EOF'
if [ "$(tty)" = /dev/tty1 ]; then
  exec startx /opt/hoerbuch/sitzung.sh -- vt1 -keeptty -nolisten tcp > /dev/null 2>&1
fi
EOF
chown "$NUTZER:$NUTZER" "/home/$NUTZER/.bash_profile"

echo "== 4/4 Direktstart einrichten"
mkdir -p /etc/systemd/system/getty@tty1.service.d /etc/systemd/logind.conf.d
cat > /etc/systemd/system/getty@tty1.service.d/hoerbuch.conf <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin $NUTZER --noclear --noissue --nohostname %I \$TERM
EOF
# Zuklappen bricht kein Kopieren ab, der Ein-Knopf fährt sauber herunter
cat > /etc/systemd/logind.conf.d/hoerbuch.conf <<'EOF'
[Login]
HandlePowerKey=poweroff
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
EOF
systemctl set-default multi-user.target
touch "/home/$NUTZER/.hushlogin"

if [ -f /etc/default/grub ]; then
  sed -i 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=1/;
          s/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="quiet loglevel=3 vt.global_cursor_default=0"/' \
    /etc/default/grub
  update-grub
fi

echo
echo "Fertig. Jetzt neu starten mit:  reboot"
