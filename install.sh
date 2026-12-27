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
  xinit x11-xserver-utils openbox python3 python3-tk python3-mutagen fonts-dejavu-core \
  cdparanoia lame ca-certificates sudo procps kbd wget \
  fuse3 android-file-transfer jmtpfs ifuse usbmuxd libimobiledevice-utils \
  libpam-systemd dbus console-setup keyboard-configuration unattended-upgrades

echo "== 2/4 Nutzer und Rechte"
id "$NUTZER" >/dev/null 2>&1 || useradd -m -s /bin/bash "$NUTZER"
usermod -aG cdrom,plugdev,video,input "$NUTZER"
echo "$NUTZER ALL=(root) NOPASSWD: /usr/bin/systemctl poweroff" > /etc/sudoers.d/hoerbuch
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
cat > /opt/hoerbuch/hoerbuch.py <<'ENDE_DES_PROGRAMMS'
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
import urllib.request

HOME = os.environ.get("HOERBUCH_HOME", os.path.expanduser("~/hoerbuch"))
LIB = os.path.join(HOME, "cds")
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
            return {"kind": "audio", "id": mb_discid(tracks, leadout),
                    "tracks": [t[0] for t in audio]}
        for attempt in range(6):
            files = self.list_files()
            if files or self.status() == self.NONE:
                break
            time.sleep(3)
        if not files:
            raise Problem("Auf dieser CD ist kein Hörbuch,\ndas ich lesen kann.")
        h = hashlib.sha1("\n".join("%s|%s" % f for f in files).encode()).hexdigest()
        return {"kind": "mp3", "id": "mp3_" + h[:24], "tracks": [f[0] for f in files]}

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
        """{Titel: Anzahl CDs} für die Liste am Bildschirmrand."""
        self.limit(180)
        try:
            return self._books()
        finally:
            self.limit(None)

    def _books(self):
        out = {}
        skip = {"processed", "inbox", "backup", "backups"}
        for base in self.folders():
            if not os.path.isdir(base):
                continue
            for n in os.listdir(base):
                p = os.path.join(base, n)
                if n.startswith(".") or n.lower() in skip:
                    continue
                isdir = os.path.isdir(p)
                if not isdir and not n.lower().endswith(AUDIO_EXT):
                    continue
                m = re.match(r"(.+) - CD (\d+)(-\d+)?$", n)
                if isdir and m:
                    out.setdefault(m[1], set()).add(int(m[2]))
                elif isdir:
                    cds = set()
                    for f in os.listdir(p):
                        m = re.search(r" - CD (\d+)", f)
                        if m:
                            cds.add(int(m[1]))
                    out.setdefault(n, set()).update(cds)
                else:
                    out.setdefault(os.path.splitext(n)[0], set())
        return {k: len(v) for k, v in out.items()}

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
        for i, (f, size) in enumerate(files.items()):
            progress(i, len(files))
            self.limit(60 + size / 300000)
            target = os.path.join(dst, f)
            if self._same(target, size):
                continue
            if os.path.exists(target):
                os.remove(target)
            shutil.copyfile(os.path.join(srcdir, f), target)
            if not self._same(target, size):
                raise OSError("unvollständig: " + f)
        if self.kind == "ios":
            final = os.path.join(self.root, name)
            if os.path.isdir(final):
                shutil.rmtree(final)
            os.rename(dst, final)
        progress(len(files), len(files))


# -------------------------------------------------------------------- Ablauf

class Station(threading.Thread):
    def __init__(self, cd=None, phone=None):
        super().__init__(daemon=True)
        os.makedirs(LIB, exist_ok=True)
        self.cd, self.phone = cd or CD(), phone or Phone()
        self.inbox = queue.Queue()
        self.db = self.load()
        self.handled = False     # aktuelle CD ist erledigt, warten bis sie raus ist
        self.view = {"screen": "wait", "phone": False, "hint": "", "cd": False, "books": {}}
        self.last_active = time.time()
        self.books_stale = True

    # -- Gedächtnis

    def load(self):
        try:
            with open(STATE) as f:
                return json.load(f)
        except (OSError, ValueError):
            return {"discs": {}, "phones": {}, "last": None}

    def save(self):
        tmp = STATE + ".neu"
        with open(tmp, "w") as f:
            json.dump(self.db, f, ensure_ascii=False, indent=1)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, STATE)

    # -- Anzeige

    def show(self, screen=None, **kw):
        v = dict(self.view)
        if screen:
            v = {k: v[k] for k in ("phone", "hint", "cd", "books")}
            v["screen"] = screen
        v.update(kw)
        self.view = v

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
                self.show(books=self.phone.books())
                self.books_stale = False
            except OSError as e:
                log("liste", e)
                self.phone.unmount()
                ok = False
        if ok != was or hint != self.view["hint"]:
            self.last_active = time.time()
        self.show(phone=ok, hint=hint)
        return ok

    def finish(self, screen, text="", **kw):
        self.handled = True
        self.last_active = time.time()
        self.show(screen, text=text, **kw)
        self.cd.eject()

    def step(self):
        ok = self.check_phone()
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

    def process(self):
        self.show("work", title="", step="CD wird erkannt …", done=0, total=0)
        info = self.cd.read()
        key = info["id"]
        disc = self.db["discs"].get(key)
        if disc is None:
            named = self.name_disc(info)
            if named is None:
                self.show("wait")
                return
            disc = {"title": named[0], "cd": named[1], "files": {}}
        title, num = disc["title"], disc["cd"]

        sent = key in self.db["phones"].get(self.phone.id, {})
        there = False
        if disc["files"]:
            self.wait_phone()
            there = self.phone.has(title, num, disc["files"])
        if sent or there:
            self.show("again", title=title, num=num, there=there)
            if self.wait_answer("again", "skip") != ("again",):
                self.finish("done", "Gut, nichts kopiert.", title=title, num=num)
                return

        folder = os.path.join(LIB, discid_of(key))
        if not disc["files"] or not self.cached(folder, disc["files"]):
            disc["files"] = self.fetch(info, folder, title, num)
        self.db["discs"][key] = disc
        self.db["last"] = title
        self.save()

        self.send(folder, title, num, disc["files"])
        self.db["phones"].setdefault(self.phone.id, {})[key] = int(time.time())
        self.save()
        self.books_stale = True
        self.check_phone()
        self.finish("done", "", title=title, num=num)

    @staticmethod
    def cached(folder, files):
        return all(Phone._same(os.path.join(folder, f), s) for f, s in files.items())

    def used(self, title):
        return {d["cd"] for d in self.db["discs"].values() if d["title"].lower() == title.lower()}

    def next_cd(self, title):
        return max(self.used(title) or {0}) + 1

    # -- Name

    def name_disc(self, info):
        found = lookup(info["id"]) if info["kind"] == "audio" else self.tags(info)
        if found and found[1] not in self.used(found[0]):
            return found
        last = self.db.get("last")
        guess = found[0] if found else ""
        titles = sorted({d["title"] for d in self.db["discs"].values()}, key=str.lower)
        self.show("name", guess=guess, last=last,
                  next={t: self.next_cd(t) for t in titles}, err="")
        while True:
            msg = self.wait_answer("name", keep=info["id"])
            if msg is None:
                return None
            title, num = clean(msg[1]), max(1, min(99, int(msg[2])))
            for t in titles:                 # gleiche Schreibweise wie beim ersten Mal
                if t.lower() == title.lower():
                    title = t
            if not title:
                self.show(err="Bitte einen Titel eintippen.")
            elif num in self.used(title):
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

    def tags(self, info):
        """Bei MP3-CDs steht der Titel oft schon in den Dateien."""
        try:
            import mutagen
            with mounted() as root:
                t = mutagen.File(os.path.join(root, info["tracks"][0]), easy=True)
            if not t or not t.tags:
                return None
            album = (t.tags.get("album") or [""])[0]
            num = re.match(r"\d+", (t.tags.get("discnumber") or [""])[0])
            m = re.search(r"[\s,(\[-]*(?:CD|Disc|Disk)\s*(\d+)[)\]]*\s*$", album, re.I)
            if m:
                album = album[:m.start()]
            album = clean(album)
            if len(album) < 3 or re.search(r"unknown|unbekannt|^audio ?cd$|^track", album, re.I):
                return None
            return album, int(m[1]) if m else int(num[0]) if num else 1
        except Exception as e:
            log("tags", e)
            return None

    # -- Einlesen

    def fetch(self, info, folder, title, num):
        self.make_room()
        shutil.rmtree(folder, ignore_errors=True)
        os.makedirs(folder)
        tracks = info["tracks"]
        files = {}
        base = "%s - CD %02d - " % (title, num)
        width = max(2, len(str(len(tracks))))
        if info["kind"] == "mp3":
            try:
                with mounted() as root:
                    for i, t in enumerate(tracks, 1):
                        self.show("work", title=title, num=num, step="CD wird gelesen …",
                                  done=i - 1, total=len(tracks))
                        name = base + str(i).zfill(width) + os.path.splitext(t)[1].lower()
                        shutil.copyfile(os.path.join(root, t), os.path.join(folder, name))
                        files[name] = os.path.getsize(os.path.join(folder, name))
            except OSError as e:
                log("mp3-cd", e)
                raise Problem("Die CD lässt sich nicht ganz lesen.\nBitte abwischen und nochmal einlegen.")
            return files
        for i, t in enumerate(tracks, 1):
            self.show("work", title=title, num=num, step="CD wird gelesen …",
                      done=i - 1, total=len(tracks))
            name = base + str(i).zfill(width) + ".mp3"
            self.rip(t, os.path.join(folder, name), title, num, i, len(tracks))
            files[name] = os.path.getsize(os.path.join(folder, name))
        return files

    def rip(self, track, out, title, num, i, total):
        wav = os.path.join(HOME, "spur.wav")
        # Erst gründlich. Hängt es an einem Kratzer, einmal ohne Fehlerkorrektur.
        for extra in ([], ["-Z"]):
            if self.cd.status() != CD.READY:
                raise Problem("Die CD wurde zu früh herausgenommen.\nBitte nochmal einlegen.")
            rc, msg = run(["cdparanoia", "-q", "-d", CDDEV] + extra + ["--", str(track), wav], 900)
            if rc == 0 and os.path.exists(wav) and os.path.getsize(wav) > 44:
                break
            log("cdparanoia", track, rc, msg[-300:])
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

    def make_room(self):
        """Alte, schon übertragene Kopien löschen, wenn die Festplatte voll wird."""
        done = {}
        for p in self.db["phones"].values():
            for k, ts in p.items():
                done[k] = max(ts, done.get(k, 0))
        for k in sorted(done, key=done.get):
            if shutil.disk_usage(HOME).free > MIN_FREE:
                return
            shutil.rmtree(os.path.join(LIB, discid_of(k)), ignore_errors=True)
        if shutil.disk_usage(HOME).free < 1024 ** 3:
            raise Problem("Der Computer ist voll.\nBitte in der Familie Bescheid sagen.")

    # -- Aufs Handy

    def wait_phone(self):
        self.last_active = time.time()
        while not self.check_phone():
            self.show("plug")
            self.check_idle()
            time.sleep(1)
        return True

    def send(self, folder, title, num, files):
        def progress(i, n):
            self.last_active = time.time()
            self.show("work", title=title, num=num, step="Wird aufs Handy kopiert …", done=i, total=n)
        for attempt in range(4):
            self.wait_phone()
            try:
                self.phone.copy(title, num, folder, files, progress)
                return
            except OSError as e:
                log("kopieren", e)
                self.phone.unmount()
                self.show(phone=False)
                time.sleep(2)
        raise Problem("Das Handy nimmt die Dateien nicht an.\nBitte entsperren, neu anstecken\nund die CD nochmal einlegen.")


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


def ui(station):
    import tkinter as tk
    root = tk.Tk()
    root.title("Hörbuch-Station")
    root.configure(bg=BG)
    w, h = root.winfo_screenwidth(), root.winfo_screenheight()
    root.geometry("%dx%d+0+0" % (w, h))
    root.attributes("-fullscreen", True)
    root.protocol("WM_DELETE_WINDOW", lambda: None)
    u = min(h / 768, w / 1200)

    def F(size, bold=False):
        return ("DejaVu Sans", -int(size * u), "bold" if bold else "normal")

    def px(n):
        return int(n * u)

    def label(parent, text, size, color=INK, bold=False, **kw):
        return tk.Label(parent, text=text, font=F(size, bold), fg=color,
                        bg=kw.pop("bg", parent["bg"]), **kw)

    def button(parent, text, cmd, main=True, size=26):
        # Farbwechsel beim Überfahren abschalten, das verwirrt nur
        c = dict(bg=GREEN, fg="white") if main else dict(bg="#E6DFD0", fg=INK)
        return tk.Button(parent, text=text, command=cmd, font=F(size, True), relief="flat", bd=0,
                         activebackground=c["bg"], activeforeground=c["fg"], padx=px(26), pady=px(12),
                         highlightthickness=px(3), highlightbackground=parent["bg"], **c)

    # rechts: Liste, links: was gerade zu tun ist
    side = tk.Frame(root, bg=CARD, width=int(w * .31))
    side.pack(side="right", fill="y")
    side.pack_propagate(False)
    head = label(side, "Auf dem Handy", 26, bold=True)
    head.pack(anchor="w", padx=px(24), pady=(px(26), 0))
    count = label(side, "", 19, SOFT)
    count.pack(anchor="w", padx=px(24), pady=(0, px(10)))
    off = button(side, "Ausschalten", lambda: ask_off(), main=False, size=22)
    off.pack(side="bottom", fill="x", padx=px(24), pady=px(24))
    nav = tk.Frame(side, bg=CARD)
    nav.pack(side="bottom", fill="x", padx=px(24))
    lst = tk.Text(side, font=F(23), fg=INK, bg=CARD, bd=0, highlightthickness=0, wrap="word",
                  cursor="arrow", spacing1=px(5), spacing3=px(5), takefocus=0, state="disabled")
    lst.tag_configure("soft", foreground=SOFT, font=F(19))
    lst.pack(fill="both", expand=True, padx=px(24))
    up = button(nav, "▲", lambda: lst.yview_scroll(-4, "units"), False, 20)
    down = button(nav, "▼", lambda: lst.yview_scroll(4, "units"), False, 20)

    main = tk.Frame(root, bg=BG)
    main.pack(side="left", fill="both", expand=True)
    warn = tk.Label(main, font=F(27, True), pady=px(14), padx=px(20))
    body = tk.Frame(main, bg=BG)
    body.place(relx=.5, rely=.5, anchor="center", relwidth=.88)
    wrap = int(w * .69 * .86)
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
        return "%s, CD %d" % (v["title"], v["num"])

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
            label(body, cdname(v), 42, bold=True, wraplength=wrap, justify="left").pack(anchor="w")
        label(body, v["step"], 30, SOFT).pack(anchor="w", pady=(px(14), px(20)))
        bar = tk.Canvas(body, height=px(40), bg="#E6DFD0", highlightthickness=0)
        bar.pack(fill="x")
        frac = v["done"] / v["total"] if v["total"] else 0
        bar.create_rectangle(0, 0, int(wrap * 1.03 * frac), px(40), fill=GREEN, width=0)
        if v["total"]:
            label(body, "%d von %d Teilen fertig" % (v["done"], v["total"]), 23, SOFT).pack(
                anchor="w", pady=px(12))
        label(body, "Bitte CD und Handy so lassen.\nDas dauert ein paar Minuten.", 26,
              justify="left").pack(anchor="w", pady=px(18))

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
        label(body, "✓", 110, GREEN, True).pack()
        label(body, v["text"] or "Fertig!", 48, bold=True).pack()
        if not v["text"]:
            label(body, cdname(v) + "\nist jetzt auf dem Handy.", 28, wraplength=wrap).pack(pady=px(10))
        label(body, "CD herausnehmen.\nNächste CD einlegen oder ausschalten.", 28, SOFT).pack(pady=px(20))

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

    def s_name(v):
        num = tk.IntVar(value=v["next"].get(v["guess"], 1))
        label(body, "Wie heißt das Hörbuch?", 42, bold=True).pack(anchor="w")
        if v["last"]:
            n = v["next"].get(v["last"], 1)
            b = button(body, "%s, CD %d" % (v["last"], n), lambda: send(("name", v["last"], n)))
            b.configure(wraplength=wrap - px(60))
            b.pack(fill="x", pady=(px(18), px(6)))
            label(body, "oder anderen Titel eintippen (steht auf der CD):", 23, SOFT).pack(anchor="w", pady=(px(12), 0))
        else:
            label(body, "Steht auf der CD. Du darfst sie kurz herausnehmen.", 23, SOFT).pack(anchor="w", pady=(px(12), 0))
        e = tk.Entry(body, font=F(32), bg=CARD, fg=INK, relief="flat", insertwidth=px(4),
                     highlightthickness=px(3), highlightcolor=GREEN, highlightbackground="#CFC6B4")
        e.insert(0, v["guess"])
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
        e.bind("<Return>", ok)
        err = label(body, v["err"], 24, RED, wraplength=wrap, justify="left")
        err.pack(anchor="w")
        body.err = err
        e.focus_force()

    def s_error(v):
        label(body, "Das hat nicht geklappt", 42, RED, True).pack(anchor="w")
        label(body, v["text"], 30, wraplength=wrap, justify="left").pack(anchor="w", pady=px(18))

    def service(_=None):
        """F12: Protokoll zum Abfotografieren, nochmal F12 schließt es."""
        if getattr(root, "service", None):
            root.service.destroy()
            root.service = None
            return
        try:
            with open(os.path.join(HOME, "log.txt"), errors="replace") as f:
                text = "".join(f.readlines()[-32:])
        except OSError as e:
            text = str(e)
        root.service = tk.Label(root, text=text, font=("DejaVu Sans Mono", -px(16)), bg="white", fg="black",
                                justify="left", anchor="sw", wraplength=w - px(30))
        root.service.place(relx=0, rely=0, relwidth=1, relheight=1)
    root.bind_all("<F12>", service)

    screens = dict(wait=s_wait, work=s_work, plug=s_plug, back=s_back, done=s_done, again=s_again,
                   name=s_name, error=s_error)
    seen = {"main": None, "side": None}

    def draw_side(v):
        if v["phone"]:
            b = v["books"]
            count.configure(text="1 Hörbuch" if len(b) == 1 else "%d Hörbücher" % len(b))
            rows = sorted(b.items(), key=lambda x: natural(x[0]))
        else:
            count.configure(text="Handy nicht verbunden")
            rows = []
        lst.configure(state="normal")
        lst.delete("1.0", "end")
        for t, n in rows:
            lst.insert("end", t)
            lst.insert("end", ("  %d CD%s" % (n, "s" if n > 1 else "") if n else "") + "\n", "soft")
        lst.configure(state="disabled")
        root.update_idletasks()
        up.pack_forget()
        down.pack_forget()
        if rows and lst.yview() != (0.0, 1.0):
            up.pack(side="left", expand=True, fill="x", padx=(0, px(6)))
            down.pack(side="left", expand=True, fill="x")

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
        s = (v["phone"], tuple(sorted(v["books"].items())))
        if s != seen["side"]:
            seen["side"] = s
            draw_side(v)
        m = {k: x for k, x in v.items() if k != "books"}
        if v["screen"] not in ("wait", "plug"):
            for k in ("phone", "hint", "cd", "loading"):
                m.pop(k, None)
        err = m.pop("err", None)       # Fehlerzeile tauschen, ohne Getipptes zu löschen
        if m != seen["main"]:
            seen["main"] = m
            for c in body.winfo_children():
                c.destroy()
            screens[v["screen"]](v)
        elif v["screen"] == "name":
            body.err.configure(text=err)
        root.after(200, tick)

    tick()
    check_battery()
    root.mainloop()


if __name__ == "__main__":
    s = Station()
    s.start()
    ui(s)
ENDE_DES_PROGRAMMS
chmod 755 /opt/hoerbuch/hoerbuch.py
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
while true; do
  /usr/bin/python3 /opt/hoerbuch/hoerbuch.py 2>> "$LOG"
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
