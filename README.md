# Hörbuch-Station

Macht aus einem alten Laptop ein Gerät, das nur eines kann: Hörbuch-CDs (Audio-CD oder MP3-CD) aufs Handy kopieren.

- Handy anstecken, CD einlegen, der Rest läuft von allein
- erkennt doppelte CDs und zeigt, welche Hörbücher schon auf dem Handy sind
- Android (Ordner `Audiobooks`) und iPhone (App BookPlayer, noch nicht mit echtem Gerät getestet)

## Einrichten

Auf einem frisch installierten Debian 13 ohne Desktop, als `root`:

```
wget https://raw.githubusercontent.com/jbj48ybqsf-oss/Hoerbuch-/main/install.sh
bash install.sh
reboot
```

## Aktualisieren

Strg+Alt+F2, als `root` anmelden, dann:

```
hoerbuch-update
```

**F12** zeigt im Programm das Protokoll zur Fehlersuche.
