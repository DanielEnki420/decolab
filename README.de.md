# Decolab (Kurzfassung)

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/DanielEnki420/decolab/badge)](https://scorecard.dev/viewer/?uri=github.com/DanielEnki420/decolab)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/16500/badge)](https://www.bestpractices.dev/projects/16500)

*Esse quam videri* (Sein statt Scheinen).

Decolab macht aus einem Raspberry Pi 5 einen Heimserver, der **prüft**, dass er
funktioniert, statt nur gesund auszusehen. Jede Nacht stellt er ausgewählte
Dienstsicherungen probeweise wieder her und prüft sie: Pi-hole, Vaultwarden,
Uptime Kuma und die Immich-Datenbank aus der lokalen Sicherung, Vaultwarden
wöchentlich auch aus der Off-Site-Kopie. Fotooriginale und die Samba-Freigabe
werden kopiert und stichprobenartig gelesen, aber nicht probeweise aus der
Off-Site-Kopie zurückgeholt ([Einzelheiten](README.md#what-is-read-back)).
Wächter prüfen, ob jeder Dienst seine Arbeit tut, nicht nur, ob der Container
läuft. Die Voreinstellungen sind gehärtet, das Dashboard ist im Art-Deco-Stil.

> **Stand: frühe Fassung (v0.3.1).** Das Projekt wird aus
> einem privaten Homelab herausgelöst, das täglich im Einsatz ist. Bis zur
> Version 1.0 ändert sich noch viel: erst auf einem Ersatz-Pi ausprobieren.
> Nur arm64 (Raspberry Pi 5).

![Das Decolab-Dashboard: Apps, CPU, RAM, Speicher, Temperaturen, Überwachung, Netzwerk und Lüfter eines Raspberry Pi 5](docs/images/dashboard.png)

<details>
<summary>Mehr: die Container-Liste</summary>

![Die Container-Liste: jeder Container mit seinem per Prüfsumme gepinnten Image, Laufzeit und Zustand](docs/images/containers.png)

</details>

*Erfundene Werte, aus `tools/demo-panel.sh`.*

Die vollständige Beschreibung steht im [englischen README](README.md).

**Inhalt:** Pi-hole mit Unbound, Prometheus, Perses, Uptime Kuma, Portainer,
Watchtower, Samba-NAS, wahlweise Immich und Vaultwarden, dazu Lüfter, OLED, NVMe
und USV für den Pi 5.

**Konfiguration:** eine einfache Datei im Format `SCHLÜSSEL=WERT`
([decolab.conf.example](decolab.conf.example)). Am einfachsten schreibt sie
`bin/decolab-config init`: Der Assistent erkennt Netz, Adresse, Zeitzone und
Tailnet selbst und fragt nur den Rest, Enter übernimmt den Vorschlag (ein
Beispiel steht im [englischen README](README.md#setup-in-short)). Die Datei wird
vor der Verwendung geprüft und nie ausgeführt. Geheimnisse entstehen erst bei der Installation und
liegen außerhalb des Repos.

**Anleitungen** (englisch): [Installation](INSTALL.md),
[Wiederherstellung](RESTORE.md), [Sicherheitsmodell](docs/security.md),
[Zeitplan](docs/schedule.md). Sicherheitslücken bitte vertraulich melden:
[SECURITY.md](SECURITY.md).

**Lizenz:** wahlweise [MIT](LICENSE-MIT) oder [Apache-2.0](LICENSE-APACHE).
Ohne Gewähr und ohne Support. Fragen und Ideen (gern auf Deutsch; Antworten,
wenn Zeit ist):
[Discussions](https://github.com/DanielEnki420/decolab/discussions), Fehler:
[Issues](https://github.com/DanielEnki420/decolab/issues).
