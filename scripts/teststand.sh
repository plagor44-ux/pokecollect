#!/bin/sh
# Teststand-Verwaltung (Compose-Projekt pokecollect-test, siehe docker-compose.test.yml)
# Nutzung: sh scripts/teststand.sh [einrichten|up|down|reset|seed|logs|status]
#
# Zugang (#96): Passwort, Passwort-Hash und Token-Geheimnis stehen in einer
# lokalen Datei, nie im Repo. Standard ist .env.test.local im Checkout (steht
# in .gitignore); einen anderen Ort nennt TESTSTAND_ZUGANG=<pfad>. Mehrere
# Checkouts oder Worktrees auf einem Rechner teilen sich besser EINE Datei über
# TESTSTAND_ZUGANG: Jedes `up` setzt den Zugang der Datei, die es liest — ein
# Worktree mit eigener Datei würde den Zugang des laufenden Teststands still
# austauschen.
# `einrichten` legt die Datei mit Zufallswerten an; die Werte gehen direkt in
# die Datei, nicht ins Terminal, nicht in eine Befehlszeile und nicht in den
# Shell-Verlauf. `up` und `seed` brechen ohne Datei ab — kein Rückfall auf einen
# öffentlichen Standardwert. Schwere Läufe (Rechner-Sperre, CLAUDE.md): `up`
# baut und startet Container, `einrichten` startet einen.
set -eu
export MSYS_NO_PATHCONV=1

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$REPO"
if command -v cygpath >/dev/null 2>&1; then ROOT="$(cygpath -w "$ROOT")"; fi
COMPOSE="docker compose -p pokecollect-test -f $ROOT/docker-compose.test.yml"
API="http://localhost:3020"

# Ort der Zugangsdatei als absoluter Pfad. Unter Git Bash wird ein
# Windows-Pfad (C:\…) erst umgewandelt; ein relativer Pfad gilt ab dem
# aktuellen Verzeichnis. Absolut auch deshalb, weil `.` einen Namen ohne
# Schrägstrich im PATH sucht statt im aktuellen Verzeichnis.
ZUGANG="${TESTSTAND_ZUGANG:-$REPO/.env.test.local}"
if command -v cygpath >/dev/null 2>&1; then ZUGANG="$(cygpath -u "$ZUGANG")"; fi
case "$ZUGANG" in /*) ;; *) ZUGANG="$(pwd)/$ZUGANG" ;; esac

CMD="${1:-up}"

zugang_laden() {
  if [ ! -f "$ZUGANG" ]; then
    echo "FEHLER: Teststand-Zugang fehlt: $ZUGANG" >&2
    echo "  Anlegen: sh scripts/teststand.sh einrichten" >&2
    echo "  Oder auf eine vorhandene Datei zeigen: TESTSTAND_ZUGANG=<pfad> (Vorlage .env.test.local.example)" >&2
    exit 1
  fi
  # Windows-Zeilenenden (Datei im Editor gespeichert) hängten an jeden Wert ein
  # unsichtbares \r — der Login scheiterte dann ohne erkennbaren Grund.
  if grep -q "$(printf '\r')" "$ZUGANG"; then
    echo "FEHLER: $ZUGANG hat Windows-Zeilenenden (CRLF) — als LF speichern" >&2
    exit 1
  fi
  # Shell-Syntax, jeder Wert in einfachen Anführungszeichen — nur so lesen sh
  # und `docker compose --env-file` den bcrypt-Hash gleich (Vorlage).
  # Die Werte kommen nur aus der Datei: Ein gleichnamiger Wert aus der Umgebung
  # füllt keinen fehlenden Eintrag auf.
  unset TESTSTAND_PASSWORD TESTSTAND_PASSWORD_HASH TESTSTAND_JWT_SECRET
  . "$ZUGANG"
  for var in TESTSTAND_PASSWORD TESTSTAND_PASSWORD_HASH TESTSTAND_JWT_SECRET; do
    eval "wert=\${$var:-}"
    if [ -z "$wert" ]; then
      echo "FEHLER: $var fehlt oder ist leer in $ZUGANG" >&2
      exit 1
    fi
  done
  # Form prüfen, sonst startet die API mit einem Zugang, mit dem sich niemand
  # anmelden kann, oder mit einem kurzen Token-Geheimnis.
  case "$TESTSTAND_PASSWORD_HASH" in
    '$2'[aby]'$'[0-9][0-9]'$'*) [ "${#TESTSTAND_PASSWORD_HASH}" -eq 60 ] ;;
    *) false ;;
  esac || { echo "FEHLER: TESTSTAND_PASSWORD_HASH in $ZUGANG hat nicht die Form eines bcrypt-Hashes" >&2; exit 1; }
  if [ "${#TESTSTAND_JWT_SECRET}" -lt 32 ]; then
    echo "FEHLER: TESTSTAND_JWT_SECRET in $ZUGANG ist kürzer als 32 Zeichen" >&2
    exit 1
  fi
  # Compose braucht Hash und Token-Geheimnis; sie stehen damit in der Umgebung
  # aller folgenden Kindprozesse. Das Klartext-Passwort bleibt eine
  # Shell-Variable: Es steht in keiner Befehlszeile und keiner Umgebung eines
  # Kindprozesses, an curl geht es nur über die Standardeingabe (login_json).
  export TESTSTAND_PASSWORD_HASH TESTSTAND_JWT_SECRET
}

# down, reset, logs und status legen keinen Container an und brauchen den
# Zugang nicht. Compose verlangt die Variablen aber schon beim Laden der Datei
# (${…:?} in docker-compose.test.yml) — dafür genügt ein Platzhalter.
ohne_zugang() {
  TESTSTAND_PASSWORD_HASH="${TESTSTAND_PASSWORD_HASH:-unbenutzt}"
  TESTSTAND_JWT_SECRET="${TESTSTAND_JWT_SECRET:-unbenutzt}"
  export TESTSTAND_PASSWORD_HASH TESTSTAND_JWT_SECRET
}

# Login-Anfrage für Nutzer admin als JSON auf die Standardausgabe. Das Passwort
# geht so über die Standardeingabe an curl, nie als Argument: Argumente sieht
# jeder Prozess auf dem Rechner (ps). printf ist ein Shell-Builtin, sed liest
# von der Standardeingabe; " und \ werden für JSON maskiert.
login_json() {
  printf '{"username":"admin","password":"%s"}' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')"
}

# HTTP-Status eines Logins; die Anfrage kommt von login_json über die Standardeingabe.
login_status() {
  curl -s -o /dev/null -w '%{http_code}' -X POST "$API/api/v1/auth/login" \
    -H "Content-Type: application/json" --data-binary @-
}

case "$CMD" in
  einrichten)
    # -L zusätzlich: Ein Verweis ins Leere ist für -e nicht da.
    if [ -e "$ZUGANG" ] || [ -L "$ZUGANG" ]; then
      echo "FEHLER: $ZUGANG gibt es schon — nichts überschrieben." >&2
      echo "  Zum Erneuern die Datei löschen und neu einrichten; der neue Zugang gilt ab dem nächsten 'up'." >&2
      exit 1
    fi
    # Dieselbe bcrypt-Version wie die API (passlib 1.7.4 verträgt kein bcrypt >= 4.1).
    BCRYPT_PIN="$(grep -E '^bcrypt==' "$REPO/backend/requirements.txt" || true)"
    [ -n "$BCRYPT_PIN" ] || { echo "FEHLER: kein bcrypt-Pin in backend/requirements.txt" >&2; exit 1; }
    mkdir -p "$(dirname "$ZUGANG")"
    # Liegt die Datei im Checkout, muss Git sie ignorieren — sonst nähme sie das
    # nächste `git add -A` mit. Verglichen werden die echten Pfade (pwd -P), so
    # zählt auch ein Weg über einen Verweis oder `..` in den Checkout. git
    # bekommt einen Pfad relativ zum Checkout und läuft per cd: Wegen
    # MSYS_NO_PATHCONV (oben) fände das native git unter Git Bash mit
    # /c/…-Pfaden kein Repo. Geerbte GIT_*-Variablen könnten auf ein fremdes Repo
    # zeigen und werden abgeschottet. Lässt sich das Ignorieren nicht prüfen,
    # wird nichts angelegt.
    ZIEL_DIR="$(cd "$(dirname "$ZUGANG")" && pwd -P)"
    REPO_P="$(cd "$REPO" && pwd -P)"
    case "$ZIEL_DIR/" in
      "$REPO_P"/*)
        if [ -e "$REPO_P/.git" ]; then
          REL="${ZIEL_DIR#"$REPO_P"}/$(basename "$ZUGANG")"
          rc=0
          (cd "$REPO_P" && unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
              GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_CEILING_DIRECTORIES &&
            git check-ignore -q -- "${REL#/}") 2>/dev/null || rc=$?
          if [ "$rc" -ne 0 ]; then
            if [ "$rc" -eq 1 ]; then
              echo "FEHLER: $ZUGANG liegt im Checkout und wird von Git nicht ignoriert — Zugang nicht angelegt." >&2
            else
              echo "FEHLER: $ZUGANG liegt im Checkout; ob Git die Datei ignoriert, ließ sich nicht prüfen (git endete mit $rc) — Zugang nicht angelegt." >&2
            fi
            echo "  Standardort .env.test.local nehmen oder einen Ort außerhalb des Checkouts." >&2
            exit 1
          fi
        fi
        ;;
    esac
    umask 077
    # Zwischendatei mit zufälligem Namen, von mktemp exklusiv und mit Rechten
    # 600 angelegt; zwei gleichzeitige `einrichten` kommen sich so nicht in die
    # Quere. Vor anderen Nutzern schützt das nur, wenn das Verzeichnis allein dem
    # Nutzer gehört — das muss es für die Zugangsdatei ohnehin: `up` und `seed`
    # lesen sie als Shell-Code ein.
    NEU="$(mktemp "$ZUGANG.neu.XXXXXX")" \
      || { echo "FEHLER: keine Zwischendatei neben $ZUGANG anlegbar — nichts angelegt" >&2; exit 1; }
    # Die Zwischendatei trägt die Werte schon — bei Abbruch nicht liegen lassen
    # (Muster steht zusätzlich in .gitignore, falls der Prozess hart stirbt).
    trap 'rm -f "$NEU"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    # Zufallspasswort, bcrypt-Hash davon und Token-Geheimnis entstehen in einem
    # Wegwerf-Container und gehen über die Standardausgabe nur in die Datei.
    # --log-driver none: Docker schreibt die Ausgabe nicht in sein Protokoll.
    if ! docker run --rm -i --log-driver none python:3.12-slim sh -c \
        "pip install -q --disable-pip-version-check --root-user-action=ignore $BCRYPT_PIN >&2 && python -" \
        > "$NEU" <<'PY'
import secrets
import bcrypt

passwort = secrets.token_urlsafe(18)
passwort_hash = bcrypt.hashpw(passwort.encode(), bcrypt.gensalt(12)).decode()
print("# Teststand-Zugang (#96), angelegt von: sh scripts/teststand.sh einrichten")
print("# Lokal, nie committen, nie in Chat oder Issue. Anmelden: Nutzer admin.")
print(f"TESTSTAND_PASSWORD='{passwort}'")
print(f"TESTSTAND_PASSWORD_HASH='{passwort_hash}'")
print(f"TESTSTAND_JWT_SECRET='{secrets.token_urlsafe(48)}'")
PY
    then
      rm -f "$NEU"
      echo "FEHLER: Zugang konnte nicht erzeugt werden (Docker, Netz für pip?) — nichts angelegt" >&2
      exit 1
    fi
    # Probe, WAS entstanden ist: jeder der drei Werte genau einmal, in der
    # erwarteten Form.
    for var in TESTSTAND_PASSWORD TESTSTAND_PASSWORD_HASH TESTSTAND_JWT_SECRET; do
      if [ "$(grep -c -E "^$var='[^']+'\$" "$NEU")" -ne 1 ]; then
        echo "FEHLER: erzeugte Datei hat nicht die erwartete Form ($var) — nichts angelegt" >&2
        exit 1
      fi
    done
    # Anlegen ohne Überschreiben: `ln` scheitert, wenn es den Namen schon gibt
    # (auch als Verweis), und prüft und legt in einem Schritt an — anders als
    # die Prüfung oben, zwischen der und hier der Container-Lauf liegt.
    # Kann das Dateisystem keine harten Verweise, legt `set -C` (noclobber) die
    # Datei an: Die Umlenkung scheitert ebenfalls, wenn es den Namen gibt.
    if ! ln "$NEU" "$ZUGANG" 2>/dev/null; then
      if ! ( set -C; cat "$NEU" > "$ZUGANG" ) 2>/dev/null; then
        echo "FEHLER: $ZUGANG ist inzwischen entstanden oder nicht anlegbar — nichts überschrieben." >&2
        exit 1
      fi
    fi
    rm -f "$NEU"
    echo "✓ Teststand-Zugang angelegt: $ZUGANG"
    echo "  Nutzer admin, Passwort steht nur in der Datei. Gilt ab dem nächsten: sh scripts/teststand.sh up"
    ;;
  up)
    zugang_laden
    $COMPOSE up -d --build
    echo "Warte auf API …"
    i=0
    until curl -sf "$API/health" >/dev/null 2>&1; do
      i=$((i + 1))
      [ "$i" -gt 90 ] && { echo "FEHLER: API kam nicht hoch — sh scripts/teststand.sh logs"; exit 1; }
      sleep 2
    done
    # Ein in der App gesetzter Passwort-Hash liegt in der Datenbank, hat Vorrang
    # vor der Datei (api/v1/auth.py) und bleibt beim Wechsel auf die Datei
    # stehen. War das einmal das alte, öffentlich bekannte Passwort, gälte es
    # weiter — deshalb wird es hier abgefragt. Nur 401 ist eine Entwarnung;
    # jede andere Antwort (auch 500 oder keine Verbindung, curl meldet dann 000)
    # lässt die Frage offen und bricht ab.
    alt_status="$(login_json teststand | login_status)" || true
    case "$alt_status" in
      401) ;;
      200)
        echo "FEHLER: Am Teststand gilt noch das alte öffentliche Passwort (admin / teststand)." >&2
        echo "  In der Datenbank liegt ein in der App gesetzter Passwort-Hash; er hat Vorrang vor $ZUGANG." >&2
        echo "  Der Teststand läuft. In der App ein neues Passwort setzen und es als TESTSTAND_PASSWORD in die Datei übernehmen." >&2
        exit 1
        ;;
      *)
        echo "FEHLER: Die Anmeldeprobe mit dem alten öffentlichen Passwort ergab HTTP ${alt_status:-000} statt 401 —" >&2
        echo "  ob es am Teststand noch gilt, ist offen. Der Teststand läuft. Nachsehen: sh scripts/teststand.sh logs" >&2
        exit 1
        ;;
    esac
    if [ "$(login_json "$TESTSTAND_PASSWORD" | login_status)" != 200 ]; then
      echo "WARNUNG: Das Passwort aus $ZUGANG gilt am Teststand nicht. Ein in der App gesetzter" >&2
      echo "  Passwort-Hash in der Datenbank hat Vorrang; 'seed' scheitert, bis TESTSTAND_PASSWORD nachgezogen ist." >&2
    fi
    echo "✓ Teststand läuft — Web: http://localhost:3021 · API: $API · Zugang: $ZUGANG"
    ;;
  down)
    ohne_zugang
    $COMPOSE down
    ;;
  reset)
    ohne_zugang
    $COMPOSE down -v
    echo "✓ Teststand samt Daten entfernt"
    ;;
  seed)
    # Ein paar besessene Karten + eine Wunschlisten-Karte für den UX-Durchklick.
    # Seit dem Auth-Zwang (Issue #1) braucht die API ein Token — angemeldet wird
    # mit dem Passwort aus der lokalen Zugangsdatei (#96).
    zugang_laden
    TOKEN=$(login_json "$TESTSTAND_PASSWORD" \
      | curl -sf -X POST "$API/api/v1/auth/login" -H "Content-Type: application/json" --data-binary @- \
      | sed 's/.*"access_token":"\([^"]*\)".*/\1/')
    if [ -z "$TOKEN" ]; then
      echo "FEHLER: Login am Teststand fehlgeschlagen. Passt $ZUGANG zum laufenden Stand?" >&2
      echo "  Nach einer neuen Datei erst 'up'. Ein in der App geänderter Passwort-Hash liegt in der" >&2
      echo "  Datenbank und hat Vorrang — dann TESTSTAND_PASSWORD in der Datei nachziehen." >&2
      exit 1
    fi
    seed_card() {
      curl -sf -X POST "$API/api/v1/cards" -H "Content-Type: application/json" \
        -H "Authorization: Bearer $TOKEN" -d "$1" >/dev/null \
        && echo "  + $2" || echo "  ! Seed fehlgeschlagen: $2"
    }
    seed_card '{"kartenname":"Pikachu","englischer_name":"Pikachu","pokedex_nr":25,"set_edition":"SVI","karten_nr":"063","seltenheit":"Common","sprache":"DE","besessen":true,"zustand":"Near Mint"}' "Pikachu (SVI 063)"
    seed_card '{"kartenname":"Glurak-ex","englischer_name":"Charizard ex","pokedex_nr":6,"set_edition":"OBF","karten_nr":"125","seltenheit":"Double Rare","sprache":"DE","besessen":true,"folierung":"Holo","zustand":"Mint"}' "Glurak-ex (OBF 125)"
    seed_card '{"kartenname":"Mew-ex","englischer_name":"Mew ex","pokedex_nr":151,"set_edition":"MEW","karten_nr":"151","seltenheit":"Double Rare","sprache":"EN","besessen":true}' "Mew-ex (MEW 151)"
    seed_card '{"kartenname":"Nachtara","englischer_name":"Umbreon","pokedex_nr":197,"set_edition":"PRE","karten_nr":"059","seltenheit":"Common","sprache":"DE","wunschliste":true,"prioritaet":"Chase"}' "Nachtara (Wunschliste)"
    echo "✓ Seed fertig"
    ;;
  logs)
    ohne_zugang
    $COMPOSE logs -f --tail 100
    ;;
  status)
    ohne_zugang
    $COMPOSE ps
    ;;
  *)
    echo "Nutzung: sh scripts/teststand.sh [einrichten|up|down|reset|seed|logs|status]"
    exit 2
    ;;
esac
