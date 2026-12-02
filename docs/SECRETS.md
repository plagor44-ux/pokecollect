# Geheimnisse: was gebraucht wird und wo es hingehört

## Grundregel

**Der Agent trägt keine Geheimnisse ein.** Auch nicht auf Zuruf, auch nicht in
eine private Datei, auch nicht „nur zum Testen". Er darf Platzhalter setzen, das
erwartete Format erklären und die Stelle vorbereiten — den Wert setzt der Mensch
ein.

Der Grund ist nicht Misstrauen: Ein Wert, der durch einen Chatverlauf, ein
Werkzeug-Protokoll oder einen Subagenten-Bericht läuft, liegt danach an Stellen,
die niemand mehr überblickt.

Praktisch heißt das hier: **Der Gemini-/OpenAI-/OpenRouter-Schlüssel wird vom
Owner selbst eingetragen** — auf der Einstellungs-Seite der laufenden App oder
als Umgebungsvariable vor `teststand.sh up`. Nie im Repo, nie im Chat.

## Wo Geheimnisse hingehören

| Zweck | Ort |
|---|---|
| Lokale Entwicklung | `.env` (in `.gitignore`), Vorlage `.env.example` |
| Teststand-Zugang (Passwort, Passwort-Hash, Token-Geheimnis) | `.env.test.local` (in `.gitignore`) oder die Datei, auf die `TESTSTAND_ZUGANG` zeigt; Vorlage `.env.test.local.example` — Abschnitt „Teststand-Zugang" unten |
| Betrieb auf dem Server | `.env` auf dem TrueNAS, nicht im Repo |
| Lese-Modelle (Gemini/OpenAI/OpenRouter) | Einstellungs-Seite der App — landen verschlüsselt in der DB, `GET /settings` gibt sie nur maskiert zurück (`*_set` / `*_masked`) |
| CI (falls je nötig) | GitHub-Secrets des Repos |

Heute braucht die CI **kein** Secret — die Gates laufen gegen Wegwerf-Container
mit fest verdrahteten Test-Zugangsdaten. Das ist Absicht: Ein Workflow ohne
Geheimnis kann keines verlieren.

## Was im Repo stehen darf

- `.env.example` mit **Platzhaltern** und Erklärung des Formats.
- Feste Test-Zugangsdaten nur für **Wegwerf-Stapel ohne bleibende Daten**:
  Rauchtest (`docker-compose.smoke.yml`) und Gate-Container
  (`scripts/gates.sh`), beide ohne veröffentlichten Port, dazu die CI-Läufe:
  `admin` / `teststand`, ein bcrypt-Hash davon, je ein Wegwerf-Token-Geheimnis.
  Dort liegt nichts Echtes, und die CI braucht sie ohne lokale Datei.
- **Der Teststand gehört nicht dazu** (#96): Er läuft dauerhaft und behält
  seine Daten. Sein Zugang steht nicht im Repo (Abschnitt „Teststand-Zugang").
- **Keine echten IP-Adressen** — Platzhalter `<server-ip>` (die LAN-Adresse
  wurde einmal per `filter-branch` aus der History entfernt).

## Teststand-Zugang

Passwort-Hash und Token-Geheimnis des Teststands stehen nicht in
`docker-compose.test.yml` (#96). `scripts/teststand.sh` liest sie aus
`.env.test.local` im Checkout (in `.gitignore`) oder aus der Datei, auf die
`TESTSTAND_ZUGANG=<pfad>` zeigt, und reicht sie als Umgebungsvariablen an
Compose. Fehlt die Datei oder ein Wert, hat der Hash nicht die Form eines
bcrypt-Hashes oder ist das Token-Geheimnis kürzer als 32 Zeichen, brechen `up`
und `seed` ab; wer Compose direkt aufruft, scheitert an `${…:?}` in
`docker-compose.test.yml`. Einen öffentlichen Standardwert gibt es nicht. Das
Klartext-Passwort steht in keiner Befehlszeile und keiner Umgebung eines
Kindprozesses; an `curl` geht es nur über die Standardeingabe. Hash und
Token-Geheimnis braucht Compose, sie stehen in der Umgebung der Kindprozesse.
Datei und Verzeichnis sollten allein dem Nutzer gehören: `up` und `seed` lesen
die Datei als Shell-Code ein.

**Einrichten** (einmal je Rechner; startet einen Container):

```sh
sh scripts/teststand.sh einrichten   # legt .env.test.local an (oder $TESTSTAND_ZUGANG)
sh scripts/teststand.sh up
```

`einrichten` erzeugt Passwort, bcrypt-Hash und Token-Geheimnis in einem
Wegwerf-Container (`python:3.12-slim`, dieselbe bcrypt-Version wie die API)
und schreibt sie über die Standardausgabe direkt in die Datei, Rechte 600. Kein
Wert erscheint im Terminal, in einer Befehlszeile, im Shell-Verlauf oder im
Container-Protokoll (`--log-driver none`). Eine vorhandene Datei überschreibt es
nie, und im Checkout legt es die Datei nur an, wenn Git sie nachweislich
ignoriert.

**Anmelden:** Nutzer `admin`, Passwort aus der Datei — solange am Teststand
kein Passwort in der App gesetzt wurde (siehe unten).

**Mehrere Checkouts oder Worktrees** auf einem Rechner teilen sich eine Datei
über `TESTSTAND_ZUGANG`. Jedes `up` setzt den Zugang der Datei, die es liest;
ein Worktree mit eigener `.env.test.local` tauscht den Zugang des laufenden
Teststands still aus.

**Erneuern:** Datei löschen, `einrichten`, `up`. Danach sind alte Anmeldungen
ungültig (neues Token-Geheimnis), und der Bild-Spiegel holt seine Bilder einmal
neu (`backend/app/services/bild_spiegel.py`, Kopftext).

**Passwort in der App geändert?** Dann liegt der neue Hash in der Datenbank und
hat Vorrang vor der Datei (`backend/app/api/v1/auth.py`); er bleibt auch beim
Wechsel auf die Zugangsdatei stehen. `up` meldet sich nach dem Start einmal
probeweise an: Gilt noch das alte öffentliche Passwort `teststand` oder lässt
sich das nicht feststellen (eine andere Antwort als 401), bricht es mit Meldung
ab (der Teststand läuft dann); gilt das Passwort aus der Datei nicht, warnt es.
`seed` scheitert, bis `TESTSTAND_PASSWORD` in der Datei nachgezogen ist.

**Playwright von Hand gegen den Teststand** (der reguläre Weg ist
`sh scripts/smoke.sh` mit eigenem Stapel): Die Datei in die Shell laden
(`set -a; . ./.env.test.local; set +a`); die Tests lesen `TESTSTAND_PASSWORD`
(`e2e/tests/helfer.ts`). Die Rauchtests legen Karten an und löschen sie.

## Wenn doch etwas durchgerutscht ist

1. Wert **beim Aussteller widerrufen** — das ist der einzige Schritt, der zählt.
2. Neuen Wert erzeugen und an der richtigen Stelle hinterlegen.
3. Erst danach die Historie bereinigen. Einen Commit zu entfernen macht einen
   veröffentlichten Schlüssel nicht ungültig; Klone und Zwischenspeicher
   bleiben.

## Nicht in Agenten-Konfigurationen

Ein Zugangstoken in der Konfigurationsdatei des Agenten (als Umgebungsvariable
in den Werkzeug-Einstellungen) ist bequem und die schlechteste Ablage: sichtbar
für **jede** Sitzung, für jeden Subagenten, und es landet im Protokoll jeder
Sitzung, die es liest. Stattdessen das Anmeldewerkzeug der jeweiligen Plattform
benutzen, das den Zugang im Schlüsselspeicher des Betriebssystems ablegt.

## Zugriff des Agenten auf die Produktivinstanz

Gewollt ist: **lesend über HTTP** (`curl <server-ip>:3010/health`). Deployen
macht der Owner, und für dieses Projekt gibt es keinen MCP-Server (gemessen
19.10.2026: keiner in der Client-Konfiguration).

Ein Agenten-Schlüssel auf diesem Rechner gilt für andere Systeme im
Heimnetz, nicht für den Server (Owner-Auskunft vom 24.10.2026, nicht
gemessen). Bewusst
akzeptiert: Agenten laufen unter dem Windows-Benutzer des Owners und
erreichen, was dieser gespeichert hat; alle Anwendungen sind lokal und von
außen nicht erreichbar.

Ein technischer Wächter (PreToolUse-Hook mit fail-closed-Allowlist) ist
deshalb heute nicht nötig. **Wird einem Agenten ein Prod-Token oder das
Prod-Passwort übergeben, kommt ein MCP-Server mit schreibenden Werkzeugen oder
ein SSH-Zugang zum Server für Agenten dazu, wird er sofort nötig.** Der
Wächter der Vorlage (`prod-readonly-hook.py`) entscheidet nur über
MCP-Werkzeuge; einen Shell-Aufruf sieht er nicht.

Wenn es soweit ist: Die **Quelle** des Wächters gehört ins Repo (versioniert,
testbar), **ausgeführt** wird eine Kopie **außerhalb** — ein Schutz, den der
geschützte Agent per Repo-Änderung entschärfen kann, ist keiner. Vorlage und
Testfälle stehen in `Trust1509/agent-projekt-template`
(`docs/vorlagen/prod-readonly-hook.py`), inklusive der Echtprobe: erst wenn ein
**echter** Aufruf nachweislich am Wächter vorbeikommt oder blockiert wird, ist
er bewiesen.
