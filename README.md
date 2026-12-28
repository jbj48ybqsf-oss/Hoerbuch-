# Hörbuch-Station

Macht aus einem alten Laptop ein Gerät, das nur eines kann: Hörbuch-CDs (Audio-CD oder MP3-CD) aufs Handy kopieren.

- Handy anstecken, CD einlegen, der Rest läuft von allein
- erkennt doppelte CDs und zeigt, welche CDs eines Hörbuchs noch fehlen
- Hörbücher ansehen, umbenennen, vom Handy löschen und ohne CD wieder zurückholen (sie bleiben auf dem Laptop)
- Titelbild und Autor aus der Datei oder dem Internet (dafür wird nur der Titel an Apple und Open Library geschickt)
- Restzeit, Töne, große Schrift, Akkuwarnung
- Android (Ordner `Audiobooks`) und iPhone (App BookPlayer, noch nicht mit echtem Gerät getestet)

## Einrichten

Auf einem frisch installierten Debian 13 ohne Desktop, als `root`:

```
wget https://raw.githubusercontent.com/jbj48ybqsf-oss/Hoerbuch-/main/install.sh
bash install.sh
reboot
```

## Aktualisieren

Im Programm: Hörbücher ansehen → Einstellungen → Neue Version suchen. Startet eine neue Version nicht, läuft automatisch die vorherige weiter.

Oder von Hand mit Strg+Alt+F2, als `root` anmelden, dann:

```
hoerbuch-update
```

**F12** zeigt im Programm das Protokoll zur Fehlersuche.
