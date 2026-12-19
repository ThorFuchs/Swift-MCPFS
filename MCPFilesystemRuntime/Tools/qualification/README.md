# MCPFS-P02B-Native-R0 — ARM64-Qualifikation

Dieses Paket qualifiziert den **exakten Kandidaten aus `candidate.json`** auf der vorhandenen Ubuntu-ARM64-VM `swift-ci-linux`. Es verbindet den neuen Build, die private Swift-Laufzeit und die anschließenden physischen FUSE-Prüfungen mit überprüfbaren Hashes.

**Auslieferungsstatus:** Der vollständige Build-Ablauf dieses Operator-Pakets und seine **13 nativen Operator-Szenarien sind `PREPARED_NOT_RUN`**. Die Matrix enthält physische Mounts und einen Discovery-Abbruch vor dem Mount. Die separat protokollierten lokalen x86_64-Tests sind Entwicklungsnachweise für ihren jeweiligen Quellstand. Sie ersetzen diesen ARM64-Lauf nicht. Auch die früheren P01-Q1/Q2-Ergebnisse gehören zu ihrem damaligen Kandidaten. Für diese geänderte Welle ist ein neuer Build erforderlich.

Die Arbeitsrichtung und Grenzen stehen in [Issue #86](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/86); die Vorarbeiten sind [P02-A #92](https://github.com/ThorFuchs/Swift-MCP-SDK/pull/92) und [Q3-B #93](https://github.com/ThorFuchs/Swift-MCP-SDK/pull/93). Der Branchname allein ist kein Qualifikationsnachweis: Commit, Tree, Parent, Dateiinventar und Testzahlen werden aus `candidate.json` geprüft. Der endgültige Commit wird deshalb hier nicht vorweggenommen.

Das Paket enthält den neuen Quellstand als **`source.bundle`**. Es benötigt den bereits veröffentlichten P02-A-Vorgänger `6d364ef4445fb63f1615e5049ab581e2909336ae`. Der folgende Ablauf klont diesen vorhandenen Branch und importiert den neuen Kandidaten aus dem geprüften lokalen Bundle. Ein vorheriger Push des Kandidaten ist damit keine Voraussetzung für diesen Lauf.

## 1. Umgebung und Umfang

Alle folgenden Linux-Befehle laufen als Benutzer `ubuntu` in `swift-ci-linux`, erreicht beispielsweise über `ssh studio` und anschließend `multipass shell swift-ci-linux`.

| Phase | Voraussetzungen und Ergebnis |
|---|---|
| Paketprüfung | Python ≥ 3.12; SHA-256-Prüfung und synthetische Selftests. |
| Neuer Build | ARM64, gleicher nicht privilegierter Benutzer, bestätigtes Build-Zeitfenster; mindestens **16 GiB freier Speicher** und **8 GiB verfügbarer Arbeitsspeicher** beim Preflight. Während der beaufsichtigten Build-Kommandos müssen mindestens 4 GiB Plattenplatz frei bleiben. |
| Laufzeit-Staging | Neues, leeres, benutzereigenes Verzeichnis mit Modus `0700`; die 15 geprüften Swift-Bibliotheken stammen aus demselben vorhandenen Docker-Image. |
| Physische Prüfung | Derselbe VM-Kernel sowie dieselbe ARM64-/UID-/GID-Identität wie beim Build; mindestens **1 GiB freier Speicher**; `/dev/fuse`, paketverifiziertes `/usr/bin/fusermount3`, private Mount-Propagation und keine effektiven Capabilities. |

Das Paket nutzt das bereits zugelassene lokale Image:

```text
Image: sha256:8de5836a932c720614d413ea552bbfcb640dd263a11f1dd44ac1110964d5e443
Base:  sha256:23d9b28ad97fb1cf1999edc3a0cb265ee915ed42299a9344e7173d5a6d2b05f4
Label: org.thorfuchs.fs02d.base
```

Die Launcher prüfen Image-ID, `linux/arm64` und Base-Label. Sie verwenden `--pull=never` und verlangen, dass keine anderen Docker-Container laufen. Der Build erhält zwei CPUs, 8 GiB RAM und Bridge-Netzwerk für den festgelegten Abhängigkeitsgraphen. Das Staging erhält zwei CPUs, 2 GiB RAM und kein Netzwerk. Beide Container laufen mit der UID/GID des Operators, ohne zusätzliche Capabilities und mit schreibgeschützten Paket- und Quelleingängen.

**Eine Swift-Installation auf dem VM-Host ist nicht erforderlich.** Swift 6.4.2 läuft im vorhandenen Image. Die physische Prüfung nutzt anschließend die dort gebauten Programme und die privat bereitgestellten Bibliotheken.

Der Build umfasst Host, Mount Broker, Linux-Adapter, VFS und SDK-Runtime jeweils in Debug und Release, CLI-Kontrollen, die C-Broker-Kontrollen und den PTY-/Signalnachweis mit Test-Helper. Der ursprüngliche Root-Lock mit **27 exakten Pins** sowie die tatsächlichen Dependency-Checkouts werden vor und nach den Runtime-Prüfungen abgeglichen. Der ursprüngliche Checkout bleibt der überprüfte Eingang; gebaut wird aus einer neuen Archivkopie in einem eigenen Run-Verzeichnis.

## 2. Paket übertragen und prüfen

Auf dem Mac Studio, nachdem die ZIP-Datei in `~/Downloads` liegt:

```bash
multipass transfer \
  "$HOME/Downloads/MCPFS-P02B-Native-R0.zip" \
  swift-ci-linux:/home/ubuntu/

multipass shell swift-ci-linux
```

In der VM zuerst die äußere Prüfsumme ausgeben und mit der **separat in der Übergabe angegebenen ZIP-Prüfsumme** vergleichen:

```bash
sha256sum "$HOME/MCPFS-P02B-Native-R0.zip"
```

Nach Übereinstimmung entpacken und die internen Dateien prüfen. Der Block beendet sich bei einem Fehler; ein bereits vorhandenes Zielverzeichnis wird dadurch nicht überschrieben.

```bash
(
  set -euo pipefail
  cd "$HOME"
  test ! -e MCPFS-P02B-Native-R0
  unzip MCPFS-P02B-Native-R0.zip
  cd MCPFS-P02B-Native-R0
  sha256sum -c SHA256SUMS
  python3 -B build.py selftest
  python3 -B physical.py selftest
  python3 -B -c 'import build, json, pathlib; print(json.dumps(build.load_candidate(pathlib.Path("candidate.json")), indent=2))'
)
```

Erwartete Selftest-Marker:

```text
P02B_BUILD_SELFTEST_PASS (synthetic only)
P02B_PHYSICAL_REFEREE_SELFTEST_PASS; NO_FUSE
```

Diese Marker prüfen die Referees. Sie bedeuten weder einen Swift-Build noch einen physischen Mount.

## 3. Frischen Kandidaten auschecken und bauen

Den vorhandenen Run-Parent weiterverwenden:

```bash
mkdir -p "$HOME/SL-Runs/MCPFS-P01"
id
uname -m
df -h "$HOME/SL-Runs/MCPFS-P01"
free -h
docker ps
```

Das Build-Zeitfenster muss frei sein. Die drei folgenden Flags bestätigen das geprüfte Host-Zeitfenster, den tatsächlichen Speicherstand und das erlaubte Netzwerkfenster für den unveränderten Dependency-Graphen.

Der nächste Block erstellt einen neuen Checkout des vorhandenen P02-A-Branches, verifiziert und importiert das Bundle, löst den endgültigen Commit ausschließlich aus `candidate.json` auf und startet den Build. Er verändert die vorhandenen P01-Run- und Stage-Verzeichnisse nicht.

```bash
(
  set -euo pipefail
  PACK="$HOME/MCPFS-P02B-Native-R0"
  RUN_PARENT="$HOME/SL-Runs/MCPFS-P01"
  CANDIDATE_HEAD=$(python3 -B -c \
    'import json, sys; print(json.load(open(sys.argv[1]))["head"])' \
    "$PACK/candidate.json")
  WORK=$(mktemp -d "$HOME/mcpfs-p02b-source-XXXXXX")
  SRC="$WORK/Swift-MCP-SDK"

  git clone \
    --single-branch \
    --branch work/mcpfs-p02a-command-surface \
    https://github.com/ThorFuchs/Swift-MCP-SDK.git \
    "$SRC"
  git -C "$SRC" bundle verify "$PACK/source.bundle"
  git -C "$SRC" fetch "$PACK/source.bundle" \
    refs/heads/work/mcpfs-p02b-power-wave
  git -C "$SRC" checkout --detach "$CANDIDATE_HEAD"
  test "$(git -C "$SRC" rev-parse HEAD)" = "$CANDIDATE_HEAD"

  bash "$PACK/build-runtime.sh" "$SRC" "$RUN_PARENT" \
    --host-window-confirmed \
    --physical-storage-confirmed \
    --graph-window-confirmed
)
```

Zu Beginn erscheint `RUN=.../P02B-Q1-...`. **Diesen neuen vollständigen Run-Pfad festhalten.** Der anschließende Build darf einige Zeit dauern; jede Stufe schreibt Rohlogs sowie einen separaten Exit-/Cleanup-Beleg.

Der erfolgreiche Abschluss lautet:

```text
P02B_Q1_PASS_SCOPED; PHYSICAL_NOT_RUN
RETURN=.../MCPFS-P02B-Q1-Return.tar.gz
SHA256=...
```

Für die nächste Phase zählen dieser neue Run und sein PASS-Beleg. Die früheren Verzeichnisse `P01-Q1-5imgyogj`, `P01-Q2-stage-JnJjXe` und `P01-Q2-3oycdrh4` bleiben als historische Nachweise erhalten.

## 4. Private Swift-Laufzeit bereitstellen

Der folgende Block fragt nach dem vollständigen **neuen `RUN=`-Pfad aus Schritt 3**. Danach erzeugt er ein frisches, leeres Stage-Verzeichnis. Das Staging kopiert die geprüften Laufzeitbibliotheken; es führt keinen weiteren Build aus.

```bash
(
  set -euo pipefail
  PACK="$HOME/MCPFS-P02B-Native-R0"
  RUN_PARENT="$HOME/SL-Runs/MCPFS-P01"
  read -r -p 'Neuer vollständiger Build-RUN-Pfad: ' BUILD
  test -d "$BUILD"
  STAGE=$(mktemp -d "$RUN_PARENT/P02B-stage-XXXXXX")
  bash "$PACK/stage-runtime.sh" "$BUILD" "$STAGE"
)
```

Erwartet:

```text
P02B_RUNTIME_STAGE_PASS libraries=15; PHYSICAL_NOT_RUN
STAGE=.../P02B-stage-...
STAGE_MANIFEST_SHA256=...
```

Auch den vollständigen `STAGE=`-Pfad festhalten. Bei einem fehlgeschlagenen Staging bleibt dessen Verzeichnis für die Diagnose erhalten; ein neuer Versuch erhält ein neues leeres Stage-Verzeichnis.

## 5. Private Mount-Namespace prüfen

Die physische Prüfung läuft direkt auf dem VM-Host. In der aktuellen Shell prüfen:

```bash
id
readlink /proc/self/ns/mnt
findmnt -n -o TARGET,PROPAGATION -T /tmp
grep -E '^(CapEff|NoNewPrivs):' /proc/self/status
```

Wenn `/tmp` bereits unter einer privaten Mount-Propagation liegt und die Shell als normaler Benutzer ohne effektive Capabilities läuft, diese Shell weiterverwenden. Der vorherige P01-Lauf verwendete genau dieses Modell.

Falls die aktuelle Shell noch keine private Namespace hat, wird ausschließlich eine neue Mount-Namespace für diese Sitzung angelegt. Der folgende Aufruf wechselt darin sofort zurück zur aktuellen UID/GID:

```bash
sudo /usr/bin/unshare \
  --mount \
  --propagation private \
  -- /usr/bin/setpriv \
  --reuid "$(id -u)" \
  --regid "$(id -g)" \
  --init-groups \
  /usr/bin/env -i \
  HOME="$HOME" \
  USER="$(id -un)" \
  LOGNAME="$(id -un)" \
  PATH=/usr/bin:/bin \
  TERM="${TERM:-xterm}" \
  /bin/bash --noprofile --norc -i
```

Danach die vier Prüfbefehle oben erneut ausführen. Für die bekannte VM sind UID/GID `1000`, `private` und `CapEff: 0000000000000000` der erwartete Zustand. `NoNewPrivs: 0` entspricht dem bisherigen Host-Lauf mit dem paketverwalteten setuid-Helper. Die Docker-Einstellung `no-new-privileges` gehört zu den Build-/Stage-Containern; die physischen Mounts laufen in dieser separaten Host-Shell.

Die neue Shell übernimmt wegen `env -i` keine vorherigen Arbeitsvariablen. Deshalb werden die beiden neuen Pfade im nächsten Schritt erneut eingelesen.

## 6. Physisches Preflight und drei Hashes

In der Shell mit privater Mount-Propagation:

```bash
cd "$HOME/MCPFS-P02B-Native-R0"
RUN_PARENT="$HOME/SL-Runs/MCPFS-P01"
read -r -p 'Neuer vollständiger Build-RUN-Pfad: ' BUILD
read -r -p 'Neuer vollständiger STAGE-Pfad: ' STAGE

python3 -B physical.py preflight \
  --build-run "$BUILD" \
  --stage "$STAGE" \
  --run-parent "$RUN_PARENT"
```

Preflight gleicht den Build, den rekonstruierten Git-Tree, die Programme, die 15 Bibliotheken und ihre tatsächlich geladenen Abhängigkeiten ab. Hinzu kommen Benutzer-/Kernelkontinuität, Helper-Paket, Mount-Propagation, Gerät und vorhandene Mounts. Ein Swift-Compiler wird dabei nicht benötigt.

Erwarteter Abschluss:

```text
BUILD_MANIFEST_SHA256=...
STAGE_MANIFEST_SHA256=...
P02B_PHYSICAL_PREFLIGHT_PASS; PHYSICAL_NOT_RUN
```

Die dritte benötigte Prüfsumme steht im JSON-Block als **`helperSHA256`**. Die angezeigte Helper-Version, Paketzuordnung und diese drei Hashes prüfen. Die Stage-Prüfsumme muss zum Ergebnis aus Schritt 4 passen. Hashes aus einem früheren Lauf werden nicht übernommen.

## 7. Die 13 nativen Operator-Szenarien ausführen

Nach geprüftem Quellstand, Host-Zeitfenster und Speicherstand die drei soeben angezeigten SHA-256-Werte übernehmen. Die folgenden Eingaben erwarten jeweils nur die 64 Hex-Zeichen, ohne Feldnamen:

```bash
read -r -p 'BUILD_MANIFEST_SHA256 aus diesem Preflight: ' BUILD_SHA
read -r -p 'STAGE_MANIFEST_SHA256 aus diesem Preflight: ' STAGE_SHA
read -r -p 'helperSHA256 aus diesem Preflight: ' HELPER_SHA

python3 -B physical.py physical \
  --build-run "$BUILD" \
  --stage "$STAGE" \
  --run-parent "$RUN_PARENT" \
  --host-window-confirmed \
  --physical-storage-confirmed \
  --source-review-confirmed \
  --build-manifest-sha256 "$BUILD_SHA" \
  --stage-manifest-sha256 "$STAGE_SHA" \
  --helper-sha256 "$HELPER_SHA"
```

Die Fälle laufen nacheinander:

| Gruppe | Fälle | Aussagebereich |
|---|---:|---|
| Q2-Foreground-Regressionsmatrix | 4 | JSON/SSE × SIGINT/SIGTERM nach tatsächlichem Resource-Read; Mount- und Cleanup-Nachweise. |
| Q3-Negativ-/Lifecycle-Matrix | 7 | Abbruch während Discovery; je JSON/SSE ownerseitige Schreib-/Create-Ablehnung und tatsächliches Terminal-Ctrl-C, Providerverlust während eines Reads sowie frischer Recovery-Mount. |
| P02-Bedienoberfläche | 2 | Je JSON/SSE die neue Oberfläche am echten Mount einschließlich Metadaten-/Such-/Help-Kontrollen und der vorhandenen Ausführungsgrenze. |

Die Tool-Ausführung bleibt standardmäßig verweigert. `inspect`, `search` und Tool-Hilfe dienen der Metadatenarbeit. Eine Ausführungsfreigabe wird aus diesen Fällen nicht abgeleitet. Cross-UID-FUSE-Durchsetzung und Signale während einer tatsächlichen `fusermount3`-Helperphase bleiben eigene offene Nachweise; der C-/PTY-Test-Helper aus dem Build ist dafür kein physischer Ersatz.

Erfolgreicher Gesamtabschluss:

```text
P02B_PHYSICAL_PASS_SCOPED cases=13; SECURITY_REVIEW_REQUIRED; RELEASE_NOT_ADMITTED
RETURN=.../MCPFS-P02B-PHYSICAL-Return.tar.gz
SHA256=...
```

Ein Preflight-PASS oder einzelne Fallmarker ersetzen diesen vollständigen Abschluss mit Exit `0` nicht. Ein erfolgreicher Lauf ist auf den exakten Kandidaten und den beschriebenen Umfang begrenzt; Sicherheitsreview und Release-Zulassung bleiben separate Schritte.

## 8. Rückgabe und Umgang mit HOLD

Für die unabhängige Auswertung zurückgeben:

1. `MCPFS-P02B-Q1-Return.tar.gz` aus dem neuen Build-Run mit seiner ausgegebenen SHA-256-Prüfsumme.
2. `MCPFS-P02B-PHYSICAL-Return.tar.gz` aus dem neuen physischen Run mit seiner ausgegebenen SHA-256-Prüfsumme.
3. Die abschließende Terminalausgabe einschließlich `RUN=`, Status, `RETURN=` und `SHA256=`.

Run-Verzeichnisse und Stage bis zur Auswertung erhalten. Die Return-Archive enthalten Rohlogs, Kommandozeilen, tatsächliche Exits, Identitäts- und Manifestbelege; die gebauten Programme und das Bibliotheks-Staging bleiben in ihren jeweiligen Verzeichnissen.

Bei `HOLD` den ausgegebenen Grund und vorhandene Return-Artefakte sichern und zur Diagnose übergeben. Ein fehlgeschlagener Versuch bleibt Teil der Evidence. Der Runner erzeugt für einen erneuten Build oder physischen Lauf ein neues Run-Verzeichnis. Mounts oder Prozesse werden nicht anhand vermuteter Pfade oder PIDs bereinigt; eine nicht abgeschlossene Bereinigung wird anhand der konkreten Belege untersucht, bevor die nächste physische Prüfung beginnt.
