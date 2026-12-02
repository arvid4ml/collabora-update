<p align="center">
  <img src="docs/ablauf.png" alt="Ablauf von collabora-update.sh: sieben Vorabprüfungen, Probestart, Tausch des Containers, automatischer Rollback" width="100%">
</p>

<h1 align="center">collabora-update</h1>

<p align="center">
  <b>Collabora-CODE-Container für Nextcloud sicher aktualisieren:<br>erst prüfen, dann tauschen, im Fehlerfall automatisch zurück.</b>
</p>

<p align="center">
  <img alt="Lizenz: MIT" src="https://img.shields.io/badge/Lizenz-MIT-3E9BD6?style=flat-square">
  <img alt="Bash 4+" src="https://img.shields.io/badge/Bash-4%2B-6F9436?style=flat-square&logo=gnubash&logoColor=white">
  <img alt="Docker" src="https://img.shields.io/badge/Docker-collabora%2Fcode-123A66?style=flat-square&logo=docker&logoColor=white">
  <img alt="Nextcloud Office" src="https://img.shields.io/badge/Nextcloud-Office-B8860B?style=flat-square&logo=nextcloud&logoColor=white">
  <img alt="Ubuntu LTS" src="https://img.shields.io/badge/Ubuntu-LTS-C75B9B?style=flat-square&logo=ubuntu&logoColor=white">
</p>

---

## Worum geht es?

Wer Collabora Online (CODE) als Docker-Container neben einer Nextcloud betreibt, muss den Container regelmäßig auf das neue Image umstellen. Geht dabei etwas schief, können alle Nutzer keine Dokumente mehr öffnen.

`collabora-update.sh` ist ein einzelnes Bash-Skript, das dieses Update absichert:

- Es **ermittelt die Konfiguration selbst** (Nextcloud-Verzeichnis, Adressen, Web-Benutzer, Einstellungen des bisherigen Containers).
- Es **prüft alles vorab** und startet die neue Version zuerst als Testcontainer auf einem freien Port.
- Es **tauscht den laufenden Container erst nach bestandenem Test** und **rollt automatisch zurück**, wenn danach ein Test fehlschlägt.

Solange die Vorabprüfung nicht fehlerfrei ist, bleibt der laufende Collabora-Container unangetastet.

## Inhalt

- [Schnellstart](#schnellstart)
- [Voraussetzungen](#voraussetzungen)
- [Nutzung](#nutzung)
- [So läuft ein Update ab](#so-läuft-ein-update-ab)
- [Automatische Ermittlung](#automatische-ermittlung)
- [Konfiguration](#konfiguration)
- [Rollback](#rollback)
- [Automatisch per Cron](#automatisch-per-cron)
- [Log und Exit-Codes](#log-und-exit-codes)
- [Gut zu wissen](#gut-zu-wissen)
- [Lizenz](#lizenz)

## Schnellstart

```bash
# 1. Skript auf den Nextcloud-Server laden
sudo curl -fsSL -o /usr/local/sbin/collabora-update.sh \
  https://raw.githubusercontent.com/arvid4ml/collabora-update/main/collabora-update.sh
sudo chmod 750 /usr/local/sbin/collabora-update.sh

# 2. Erst nur prüfen: zeigt, was gefunden wurde und ob ein Update sicher wäre
sudo collabora-update.sh --check

# 3. Update durchführen (fragt vor dem Tausch nach)
sudo collabora-update.sh
```

Das Log jedes Laufs liegt unter `/var/log/collabora-update.log`.

> [!TIP]
> Beginne immer mit `--check`. Das Log zeigt, welche Adressen und Einstellungen die Automatik gefunden hat. Nur wenn dort etwas Falsches steht, musst du oben im Skript Werte eintragen.

## Voraussetzungen

| Was | Details |
|---|---|
| Betriebssystem | Linux-Server, entwickelt für Ubuntu LTS |
| Rechte | Aufruf als `root` bzw. mit `sudo` |
| Docker | laufender Docker-Dienst, Collabora als Container aus dem Image `collabora/code` |
| Nextcloud | direkt auf demselben Server installiert (nicht in Docker), damit `occ` genutzt werden kann |
| Reverse Proxy | nginx oder Apache vor Collabora; Collabora selbst lauscht nur auf `127.0.0.1:9980` |
| Programme | `bash` ab Version 4, `docker`, `curl`, `flock`, `ss`, `runuser`, `php` (Kommandozeile) sowie die üblichen Werkzeuge `grep`, `sed`, `awk`, `tee`, `stat`, `realpath`, `sort`, `comm` |
| Ressourcen | mindestens 2048 MB freier Speicher im Docker-Verzeichnis und 1024 MB freier Arbeitsspeicher für den Probestart |

Läuft die Nextcloud selbst in Docker, findet die Automatik sie nicht. Dann muss mindestens `NEXTCLOUD_URL` im Skript eingetragen werden; die Tests über `occ` entfallen.

## Nutzung

```bash
sudo ./collabora-update.sh [OPTION]
```

| Aufruf | Wirkung |
|---|---|
| `--check` | Führt die komplette Vorabprüfung inklusive Probestart aus. Der laufende Collabora-Container wird nicht umgestellt. |
| *(ohne Option)* | Prüft, fragt nach (`j/N`) und aktualisiert dann. |
| `--yes`, `-y` | Aktualisiert ohne Rückfrage, zum Beispiel für Cron. |
| `--force` | Erstellt den Container auch dann neu, wenn Image und Einstellungen unverändert sind. |
| `--help`, `-h` | Zeigt die Kurzhilfe. |

Die Optionen lassen sich kombinieren, etwa `--force --yes`.

Wenn weder ein neues Image noch geänderte Einstellungen vorliegen, beendet sich das Skript mit „kein Update nötig“ und verändert nichts.

## So läuft ein Update ab

```mermaid
flowchart TD
    A([Start]) --> B[Vorabprüfung<br/>7 Prüfungen, Fehler werden gesammelt]
    B --> C{Fehler<br/>gefunden?}
    C -- ja --> X([Abbruch<br/>nichts wurde umgestellt])
    C -- nein --> D{Update<br/>nötig?}
    D -- nein --> Y([Fertig<br/>alles aktuell])
    D -- ja --> E{Modus<br/>--check?}
    E -- ja --> Z([Fertig<br/>Update wäre sicher])
    E -- nein --> F[Rückfrage<br/>entfällt mit --yes]
    F --> G[1 · Alten Container stoppen<br/>und umbenennen]
    G --> H[2 · Neuen Container starten]
    H --> I[3 · Funktion prüfen]
    I --> J{Alle Tests<br/>bestanden?}
    J -- ja --> K[4 · Aufräumen]
    K --> L([Update erfolgreich])
    J -- nein --> R[Rollback<br/>alter Container läuft wieder]
    R --> X2([Abbruch mit Exit-Code 1])

    classDef ok fill:#6F9436,stroke:#D8E8F8,color:#fff
    classDef step fill:#B8860B,stroke:#D8E8F8,color:#fff
    classDef bad fill:#C75B9B,stroke:#D8E8F8,color:#fff
    class B,L,Y,Z ok
    class G,H,I,K step
    class R,X,X2 bad
```

### Die sieben Vorabprüfungen

| Nr. | Prüfung | Was geprüft wird |
|:-:|---|---|
| 1 | Server und Werkzeuge | Benötigte Programme, Docker-Dienst, Schriften-Verzeichnis, freier Speicher, freier Arbeitsspeicher |
| 2 | Nextcloud | Verzeichnis, Web-Benutzer, PHP, `occ`, Wartungsmodus, App „Nextcloud Office“, Adressen von Nextcloud und Collabora |
| 3 | Container | Vorhandene Collabora-Container, deren Einstellungen und ob das alte Image für einen Rollback lokal vorliegt |
| 4 | Ist-Zustand | Antwortet Collabora lokal und über den Reverse Proxy? Darf es die Nextcloud zurückrufen? |
| 5 | Neues Image | `docker pull` mit bis zu drei Versuchen; Vergleich mit dem laufenden Image |
| 6 | Probestart | Die neue Version läuft als Testcontainer auf einem freien Port (19980 bis 19999, nur lokal) und muss starten, antworten und die Nextcloud erreichen |
| 7 | Log und Sicherungen | Logdatei, Logrotate-Regel, Sicherungen früherer Läufe |

Fehler brechen die Prüfung nicht sofort ab, sondern werden gesammelt. So siehst du in einem Durchlauf alles, was zu beheben ist.

### Die vier Update-Schritte

| Schritt | Was passiert |
|:-:|---|
| 1 | Das bisherige Image wird als `collabora/code:rollback` gesichert. Die alten Container werden gestoppt und in `collabora-alt-<Zeitstempel>` umbenannt. Ab hier ist Collabora kurz nicht erreichbar. |
| 2 | Der neue Container `collabora` startet mit denselben Einstellungen wie im Probestart. |
| 3 | Tests: Collabora antwortet, das Protokoll (http/https) ist unverändert, der Rückruf zur Nextcloud klappt, der Weg über den Reverse Proxy funktioniert, und Nextcloud lädt die Collabora-Konfiguration neu. |
| 4 | Alte Container und ältere Rollback-Images werden entfernt. |

## Automatische Ermittlung

Alle Werte, die in der Konfiguration leer (`""`) sind, findet das Skript selbst:

| Wert | Woher er kommt |
|---|---|
| Nextcloud-Verzeichnis | Suche in üblichen Pfaden unter `/var/www`, `/srv`, `/opt`, `/usr/share/nginx` und `/usr/share/webapps` nach einer installierten Nextcloud |
| Web-Benutzer | Besitzer der Datei `config/config.php`, ersatzweise `www-data` |
| Nextcloud-Adresse | in dieser Reihenfolge: `wopi_callback_url` der Office-App, `overwrite.cli.url`, erster Eintrag aus `trusted_domains` |
| Erlaubte WOPI-Hosts (`aliasgroup1`) | Hauptadresse der Nextcloud plus weitere echte Domains aus `trusted_domains` und `overwritehost` |
| Collabora-Adresse | `wopi_url` der Office-App (richdocuments) |
| Collabora-Einstellungen | `extra_params`, `server_name`, `username`, `password`, `dictionaries` und zusätzliche `aliasgroup`-Einträge werden vom bisherigen Container übernommen |

Findet das Skript mehrere Nextcloud-Installationen, bricht es ab und bittet darum, `NEXTCLOUD_DIR` einzutragen.

Die veraltete Collabora-Variable `domain` wird dabei durch `aliasgroup1` ersetzt. Ein Passwort des Containers erscheint im Log nur maskiert.

## Konfiguration

Die Konfiguration steht als Block am Anfang des Skripts. Im Normalfall bleibt sie unverändert.

<details>
<summary><b>Adressen und Pfade</b> (leer lassen = automatisch ermitteln)</summary>

| Variable | Standard | Bedeutung |
|---|---|---|
| `NEXTCLOUD_URL` | `""` | Adresse der Nextcloud, z. B. `https://cloud.example.de` |
| `NEXTCLOUD_DIR` | `""` | Installationsverzeichnis, z. B. `/var/www/nextcloud` |
| `WEB_USER` | `""` | Benutzer des Webservers, z. B. `www-data` |
| `COLLABORA_PUBLIC_URL` | `""` | Öffentliche Adresse von Collabora, z. B. `https://office.example.de` |
| `EXTRA_PARAMS` | `""` | Zusätzliche Collabora-Parameter; leer = Wert des bisherigen Containers |
| `SERVER_NAME` | `""` | Servername für Collabora; leer = Wert des bisherigen Containers |

</details>

<details>
<summary><b>Container</b></summary>

| Variable | Standard | Bedeutung |
|---|---|---|
| `IMAGE` | `collabora/code` | Docker-Image |
| `IMAGE_TAG` | `latest` | Image-Tag |
| `CONTAINER_NAME` | `collabora` | Fester Name des Containers |
| `BIND_ADDR` | `127.0.0.1` | Adresse, an die der Port gebunden wird |
| `PORT` | `9980` | Port von Collabora auf dem Server |
| `FONTS_DIR` | `/srv/fonts` | Eigene Schriften, werden nur lesend eingebunden |
| `KEEP_OLD_CONTAINER` | `no` | `yes` = den alten Container gestoppt aufbewahren |

</details>

<details>
<summary><b>Zeiten, Grenzen und Log</b></summary>

| Variable | Standard | Bedeutung |
|---|---|---|
| `HEALTH_TIMEOUT` | `180` | Sekunden, die ein Container zum Starten hat |
| `PROXY_TIMEOUT` | `120` | Sekunden, die der Reverse Proxy nach dem Tausch bekommt |
| `PULL_RETRIES` | `3` | Versuche für `docker pull` |
| `MIN_FREE_MB` | `2048` | Mindestens freier Speicher im Docker-Verzeichnis |
| `MIN_RAM_MB` | `1024` | Mindestens freier Arbeitsspeicher für den Probestart |
| `PROBE_PORTS` | `19980-19999` | Portbereich für den Testcontainer |
| `LOG_FILE` | `/var/log/collabora-update.log` | Logdatei |
| `LOCK_FILE` | `/run/lock/collabora-update.lock` | Sperrdatei, verhindert parallele Läufe |
| `SETUP_LOGROTATE` | `yes` | Logrotate-Regel für die Logdatei anlegen |

</details>

Der neue Container wird so gestartet:

```bash
docker run -t -d --name collabora \
  -p 127.0.0.1:9980:9980 \
  -v /srv/fonts:/usr/share/fonts/custom:ro \
  --restart always --cap-add MKNOD \
  -e aliasgroup1=https://cloud.example.de:443 \
  collabora/code:latest
```

## Rollback

Nach dem Tausch stellt das Skript den vorherigen Zustand automatisch wieder her, wenn

- der neue Container nicht innerhalb von `HEALTH_TIMEOUT` antwortet oder ständig neu startet,
- sich das Protokoll (http/https) gegenüber vorher geändert hat,
- der Rückruf-Test zur Nextcloud fehlschlägt,
- Collabora über den Reverse Proxy nicht mehr erreichbar ist, obwohl es vorher erreichbar war,
- Nextcloud die neue Version nicht abfragen kann, obwohl das vorher ging,
- das Skript unterbrochen wird (Strg+C, `SIGTERM`, `SIGHUP`) oder ein unerwarteter Fehler auftritt.

Beim Rollback wird nur der Container entfernt, den dieser Lauf erzeugt hat. Die alten Container bekommen ihren Namen und ihre Restart-Policy zurück und werden wieder gestartet. Anschließend prüft das Skript, ob Collabora wieder antwortet, und lässt Nextcloud die Konfiguration neu laden.

Nach einem erfolgreichen Update bleibt die vorherige Version lokal als Image `collabora/code:rollback` erhalten.

## Automatisch per Cron

Für unbeaufsichtigte Läufe gibt es `--yes`. Beispiel für die Crontab von `root` (`sudo crontab -e`), jeden Sonntag um 4:00 Uhr:

```cron
0 4 * * 0 /usr/local/sbin/collabora-update.sh --yes
```

Ohne Terminal und ohne `--yes` bricht das Skript ab, statt auf eine Antwort zu warten. Eine Sperrdatei verhindert, dass zwei Läufe gleichzeitig arbeiten.

## Log und Exit-Codes

Alle Ausgaben erscheinen im Terminal und werden zusätzlich an die Logdatei angehängt. Das Log liegt im Verzeichnis **`/var/log/`**:

| Datei | Inhalt |
|---|---|
| `/var/log/collabora-update.log` | Aktuelles Log aller Läufe (Prüfungen, Updates, Rollbacks) |
| `/var/log/collabora-update.log.1.gz` bis `.12.gz` | Ältere Logs, monatlich rotiert und komprimiert, zwölf Monate lang |
| `/etc/logrotate.d/collabora-update` | Logrotate-Regel, die das Skript beim ersten Update anlegt |
| `/run/lock/collabora-update.lock` | Sperrdatei gegen parallele Läufe |

```bash
# Letzten Lauf ansehen
sudo tail -n 100 /var/log/collabora-update.log

# Nur Fehler und Warnungen
sudo grep -E '\[(FEHLER|ERROR|WARN )\]' /var/log/collabora-update.log
```

Einen anderen Ablageort stellst du über `LOG_FILE` im Konfigurationsblock des Skripts ein; das Verzeichnis wird bei Bedarf angelegt.

```text
2026-12-02 04:00:01 [INFO ] === VORABPRÜFUNG (am laufenden Collabora wird nichts verändert) ===
2026-12-02 04:00:01 [INFO ] Prüfung 1/7: Server und Werkzeuge
2026-12-02 04:00:02 [OK   ] Freier Arbeitsspeicher: 5120 MB
```

*(Beispielausgabe zur Veranschaulichung des Formats)*

| Exit-Code | Bedeutung |
|:-:|---|
| `0` | Alles in Ordnung: Update erfolgreich, kein Update nötig oder Prüfung bestanden |
| `1` | Fehler oder Abbruch; nach einem Rollback läuft wieder die alte Version |
| `2` | Falscher Aufruf (unbekannte Option) |

## Gut zu wissen

- `--check` stellt den laufenden Dienst nicht um, lädt aber bereits das neue Image herunter und startet kurz den Testcontainer. Fehlt das Schriften-Verzeichnis, wird es leer angelegt.
- Während der Schritte 1 bis 3 ist Collabora kurz nicht erreichbar. Geöffnete Dokumente sollten vorher gespeichert sein.
- Fremde Container fasst das Skript nicht an. Belegt ein anderer Container den Namen `collabora` oder den Port 9980, meldet es einen Fehler.
- Ein in Nextcloud gesetzter Wert `wopi_callback_url` bleibt beim Neuladen der Konfiguration erhalten.
- Ist Nextcloud im Wartungsmodus, wird kein Update durchgeführt.

## Lizenz

[MIT](LICENSE)
