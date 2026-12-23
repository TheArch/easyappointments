#!/bin/bash
# Sicherheitsupdate der Container: prueft, zeigt was neu ist, fragt, spielt ein.
#   bash docker/update.sh             pruefen, fragen, einspielen
#   bash docker/update.sh --pruefen   nur pruefen
# Geprueft wird:
#   1. ob die Versionen noch Sicherheitsupdates bekommen (SUPPORT_BIS, von Hand pflegen)
#   2. Images gegen die Registry (nur der Digest, kein Download)
#   3. Debian-Updates, Dockerfile und Zertifikate des selbst gebauten PHP-Images
#   4. Container auf altem Image
# Nicht dabei: Easy!Appointments selbst, vendor/ (Composer), Docker, Betriebssystem.
# Rueckgabe: 0 aktuell oder eingespielt, 1 Fehler, 2 nicht alles pruefbar, 10 etwas zu tun
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
PHP=easyappointments-php-fpm
KONTEXT=docker/php-fpm
HOST_CAS=${HOST_CAS:-/usr/local/share/ca-certificates}
# Dumps enthalten Personendaten, deshalb ausserhalb des Web-Verzeichnisses
SICHERUNG=${SICHERUNG:-$HOME/impfkalender-sicherung}

# Ende der Sicherheitsupdates laut https://endoflife.date (nginx: Schaetzung, naechste stabile Version)
declare -A SUPPORT_BIS=([nginx:1.30]=2027-04-15 [mysql:8.4]=2032-04-30 [php:8.5]=2029-12-31)

declare -A ALT=()
HOLEN=() ERNEUERN=()
BAUEN=0 UNKLAR=0 ABGELAUFEN=0 SPRUNG=0

schritt() { printf '\n== %s\n' "$*"; }
unklar() { printf '  NICHT PRUEFBAR  %s\n' "$*"; UNKLAR=1; }
fehler() { printf 'FEHLER: %s\n' "$*" >&2; exit 1; }

# Digest in der Registry, ueber den Docker-Dienst, weil der den Proxy kennt
registry_digest() {
  local antwort
  antwort=$(curl -fsS -m 60 --noproxy '*' --unix-socket /var/run/docker.sock \
    "http://localhost/distribution/$1/json") || return 1
  [[ $antwort =~ \"digest\":\"(sha256:[0-9a-f]{64})\" ]] || return 1
  echo "${BASH_REMATCH[1]}"
}

image_id() { docker image inspect -f '{{.Id}}' "$1" 2>/dev/null; }
schichten() { docker image inspect -f '{{range .RootFS.Layers}}{{.}} {{end}}' "$1" 2>/dev/null; }
container() { docker compose ps -a -q "$1"; }

# SQL als Anwendungsbenutzer; die Zugangsdaten kennt der Container
sql() {
  # shellcheck disable=SC2016
  docker compose exec -T mysql sh -c \
    'MYSQL_PWD="$MYSQL_PASSWORD" exec mysql -N -u"$MYSQL_USER" "$MYSQL_DATABASE" -e "$1"' sh "$1" </dev/null
}

# Fingerabdruck von Dockerfile und Host-Zertifikaten; steht als Label im gebauten Image
quelle() { cat "$KONTEXT/Dockerfile" "${CAS[@]}" | sha256sum | cut -d' ' -f1; }

apt_offen() {
  local ausgabe
  ausgabe=$(docker run --rm --user 0 --entrypoint sh "$PHP" -c \
    'apt-get -o APT::Update::Error-Mode=any update -qq >&2 && LC_ALL=C apt-get -s upgrade') || return 1
  sed -n 's/^Inst \([^ ]*\) .*/\1/p' <<<"$ausgabe"
}

pruefe_support() {
  local img reihe bis heute
  heute=$(date +%F)
  schritt "Sicherheitsupdates vom Hersteller"
  for img in "$NGINX" "$MYSQL" "$BASIS"; do
    reihe=$(grep -oE '^[a-z]+:[0-9]+\.[0-9]+' <<<"$img") || reihe=$img
    bis=${SUPPORT_BIS[$reihe]:-}
    if [ -z "$bis" ]; then
      unklar "$reihe (in SUPPORT_BIS eintragen)"
    elif [[ $heute > $bis ]]; then
      echo "  ABGELAUFEN      $reihe seit $bis, neue Version in docker-compose.yml bzw. Dockerfile eintragen"
      ABGELAUFEN=1
    else
      echo "  bis $bis  $reihe"
    fi
  done
}

pruefe_registry() {
  local img fern lokal
  schritt "Images gegen die Registry"
  for img in "$NGINX" "$MYSQL" "$BASIS"; do
    if ! fern=$(registry_digest "$img"); then
      unklar "$img"
      # Fehlt es lokal, muss es vor dem Anhalten geholt werden; scheitert das, bleibt alles beim Alten
      if ! image_id "$img" >/dev/null; then HOLEN+=("$img"); fi
      continue
    fi
    lokal=$(docker image inspect -f '{{range .RepoDigests}}{{.}} {{end}}' "$img" 2>/dev/null) || lokal=
    if [[ $lokal == *"$fern"* ]]; then
      echo "  aktuell         $img"
    else
      echo "  NEU             $img"
      HOLEN+=("$img")
    fi
  done
}

pruefe_php() {
  local label pakete b i
  schritt "Selbst gebautes PHP-Image"
  if ! image_id "$PHP" >/dev/null; then
    echo "  NEU BAUEN       fehlt"
    BAUEN=1
    return
  fi
  if [[ " ${HOLEN[*]-} " == *" $BASIS "* ]]; then
    echo "  NEU BAUEN       neues $BASIS"
    BAUEN=1
  else
    b=$(schichten "$BASIS") || b=
    i=$(schichten "$PHP") || i=
    if [ -n "$b" ] && [[ $i != "$b"* ]]; then echo "  NEU BAUEN       noch auf altem $BASIS"; BAUEN=1; fi
  fi
  label=$(docker image inspect -f '{{index .Config.Labels "ea.quelle"}}' "$PHP" 2>/dev/null) || label=
  if [ "$label" != "$(quelle)" ]; then echo "  NEU BAUEN       Dockerfile oder Zertifikate geaendert"; BAUEN=1; fi
  if [ "$BAUEN" = 0 ]; then
    if ! pakete=$(apt_offen); then
      unklar "Debian-Updates"
    elif [ -n "$pakete" ]; then
      echo "  NEU BAUEN       $(wc -l <<<"$pakete") Debian-Updates: $(head -n 8 <<<"$pakete" | paste -sd' ')"
      BAUEN=1
    else
      echo "  aktuell"
    fi
  fi
}

pruefe_container() {
  local d img id
  schritt "Container"
  for d in php-fpm nginx mysql; do
    img=${IMAGE_VON[$d]}
    id=$(container "$d")
    [ -n "$id" ] || fehler "Container $d fehlt, erst die Anwendung starten (docker compose up -d)"
    ALT[$d]=$(docker container inspect -f '{{.Image}}' "$id")
    if [[ " ${HOLEN[*]-} " == *" $img "* ]] || { [ "$d" = php-fpm ] && [ "$BAUEN" = 1 ]; } \
      || [ "${ALT[$d]}" != "$(image_id "$img" || true)" ]; then
      ERNEUERN+=("$d")
    fi
  done
  if [ "${#ERNEUERN[@]}" -eq 0 ]; then echo "  keiner zu erneuern"; else echo "  zu erneuern     ${ERNEUERN[*]}"; fi
}

# MySQL-Versionssprung: danach gibt es keinen Weg zurueck ausser ueber die Sicherung
pruefe_sprung() {
  local laeuft ziel konto
  laeuft=$(sql 'select version()' | grep -oE '^[0-9]+\.[0-9]+') || fehler "MySQL antwortet nicht"
  ziel=$(grep -oE '[0-9]+\.[0-9]+' <<<"$MYSQL" | head -n 1)
  [ "$laeuft" != "$ziel" ] || return 0
  [ "$laeuft-$ziel" = 8.0-8.4 ] || fehler "MySQL $laeuft auf $ziel kennt dieses Skript nicht"
  SPRUNG=1
  echo "  MySQL-SPRUNG    $laeuft auf $ziel"
  konto=$(sql 'show create user current_user()') || fehler "Anmeldeart des Datenbankbenutzers nicht lesbar"
  if [[ $konto == *mysql_native_password* ]]; then
    fehler "Der Datenbankbenutzer nutzt mysql_native_password, das ist in 8.4 aus. Erst mit ALTER USER auf caching_sha2_password umstellen."
  fi
}

baue_php() {
  local ordner
  schritt "$PHP bauen (kann einige Minuten dauern)"
  ordner=$(mktemp -d)
  cp "$KONTEXT/Dockerfile" "${CAS[@]}" "$ordner/"
  # --no-cache: sonst kaeme die apt-Schicht aus dem Cache
  docker build -q --no-cache --label "ea.quelle=$(quelle)" -t "$PHP" "$ordner"
}

# Neues PHP-Image pruefen, solange die alten Container noch laufen
probe_php() {
  local host='' port='' aktiv=''
  schritt "PHP-Image pruefen"
  aktiv=$(sql "select value from ea_settings where name='ldap_is_active'")
  if [ "$aktiv" = 1 ]; then
    host=$(sql "select value from ea_settings where name='ldap_host'")
    port=$(sql "select value from ea_settings where name='ldap_port'")
  fi
  # shellcheck disable=SC2016
  docker compose run --rm --no-deps -T php-fpm php -r '
    foreach (["curl","gd","intl","ldap","mbstring","mysqli","simplexml","fileinfo","bcmath"] as $e) {
        if (!extension_loaded($e)) { echo "  FALSCH  Erweiterung $e fehlt\n"; exit(1); }
    }
    echo "  PHP ", PHP_VERSION, ", Erweiterungen da\n";
    if (($argv[1] ?? "") === "") { echo "  LDAP ist nicht aktiv, nicht geprueft\n"; exit(0); }
    $c = @ldap_connect($argv[1], (int) $argv[2]);
    ldap_set_option($c, LDAP_OPT_PROTOCOL_VERSION, 3);
    ldap_set_option($c, LDAP_OPT_NETWORK_TIMEOUT, 10);
    @ldap_bind($c);
    // -1: keine Verbindung, bei ldaps meist ein nicht vertrautes Zertifikat. Eine abgelehnte anonyme Anmeldung ist ok.
    if (ldap_errno($c) === -1) { echo "  FALSCH  LDAP nicht erreichbar (Zertifikat?)\n"; exit(1); }
    echo "  LDAP: Verbindung und Zertifikat ok\n";
  ' -- "$host" "$port" </dev/null
}

sichere() {
  local daten
  schritt "Sicherung"
  DUMP=$SICHERUNG/easyappointments-$ZEIT.sql
  # shellcheck disable=SC2016
  (umask 077; docker compose exec -T mysql sh -c \
    'MYSQL_PWD="$MYSQL_PASSWORD" exec mysqldump -u"$MYSQL_USER" --single-transaction --no-tablespaces "$MYSQL_DATABASE"' \
    </dev/null > "$DUMP")
  tail -n 3 "$DUMP" | grep -q 'Dump completed'
  echo "  $DUMP ($(wc -c < "$DUMP") Bytes)"
  if [ "$SPRUNG" = 1 ]; then
    daten=$(docker container inspect \
      -f '{{range .Mounts}}{{if eq .Destination "/var/lib/mysql"}}{{.Source}}{{end}}{{end}}' "$(container mysql)")
    [ -n "$daten" ]
    KALT=$SICHERUNG/mysql-daten-$ZEIT
    # Sauber beenden, sonst verweigert die neue Version das Upgrade
    docker compose stop -t 120 php-fpm mysql
    mkdir "$KALT"
    docker run --rm --user 0 --entrypoint sh -v "$daten:/alt:ro" -v "$KALT:/neu" "${ALT[mysql]}" -c 'cp -a /alt/. /neu/'
    echo "  $KALT (kompletter Datenordner)"
  fi
}

rueckweg() {
  local d img
  printf '\nRueckweg auf den bisherigen Stand (in %s):\n' "$PWD"
  if [ "$SPRUNG" = 1 ]; then
    echo "  docker compose down"
    echo "  sudo mv docker/mysql docker/mysql-$ZEIT && sudo cp -a $KALT docker/mysql"
    echo "  (Buchungen seit dem Update gehen dabei verloren)"
  fi
  for d in "${ERNEUERN[@]}"; do
    img=${IMAGE_VON[$d]}
    echo "  docker tag ${img%%:*}:vorher $img"
  done
  echo "  docker compose up -d --no-build --pull never --force-recreate"
}

status() { curl -s -m 20 --noproxy '*' -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT$1" || true; }

pruefe_danach() {
  local ok=1 s='' n='' versuch
  schritt "Pruefung"
  # MySQL baut beim Sprung erst seine Systemtabellen um
  for versuch in $(seq 1 36); do
    if n=$(sql 'select count(*) from ea_appointments' 2>/dev/null); then break; fi
    n=
    if [ "$versuch" -lt 36 ]; then sleep 5; fi
  done
  if [ "$n" = "$TERMINE" ]; then
    echo "  Datenbank: $n Termine wie vorher"
  else
    echo "  FALSCH  Termine: vorher $TERMINE, jetzt ${n:-keine Antwort}"
    ok=0
  fi
  for versuch in 1 2 3 4 5 6; do
    s=$(status /)
    if [ "$s" = 200 ]; then break; fi
    if [ "$versuch" -lt 6 ]; then sleep 5; fi
  done
  if [ "$s" = 200 ]; then echo "  Startseite: 200"; else echo "  FALSCH  Startseite: $s"; ok=0; fi
  s=$(status /assets/img/logo.png)
  if [ "$s" = 200 ]; then echo "  Assets: 200"; else echo "  FALSCH  Assets: $s"; ok=0; fi
  for s in /docker-compose.yml /.env /.git/HEAD; do
    if [ "$(status "$s")" = 200 ]; then echo "  FALSCH  $s ist per Browser abrufbar"; ok=0; fi
  done
  [ "$ok" = 1 ]
}

NUR_PRUEFEN=0
case ${1:-} in
  '') ;;
  --pruefen) NUR_PRUEFEN=1 ;;
  *) echo "Aufruf: bash $0 [--pruefen]" >&2; exit 1 ;;
esac
docker info >/dev/null 2>&1 || fehler "Docker antwortet nicht (Benutzer in der Gruppe docker?)"
IMAGES=$(docker compose config --images) || fehler "docker-compose.yml oder .env stimmt nicht"
exec 9>"${TMPDIR:-/tmp}/ea-update-$(id -u).lock"
flock -n 9 || fehler "update.sh laeuft schon"

NGINX=$(grep '^nginx:' <<<"$IMAGES") || fehler "nginx-Image nicht gefunden"
MYSQL=$(grep '^mysql:' <<<"$IMAGES") || fehler "mysql-Image nicht gefunden"
BASIS=$(sed -n 's/^FROM \([^ ]*\).*/\1/p' "$KONTEXT/Dockerfile" | tr -d '\r')
declare -A IMAGE_VON=([php-fpm]=$PHP [nginx]=$NGINX [mysql]=$MYSQL)
shopt -s nullglob
CAS=("$HOST_CAS"/*.crt)
shopt -u nullglob

pruefe_support
pruefe_registry
pruefe_php
pruefe_container
pruefe_sprung

schritt "Ergebnis"
if [ "$UNKLAR" = 1 ]; then echo "Nicht alles war pruefbar (siehe oben)."; fi
if [ "$ABGELAUFEN" = 1 ]; then echo "Mindestens eine Version bekommt keine Sicherheitsupdates mehr (siehe oben)."; fi
if [ "${#HOLEN[@]}" = 0 ] && [ "$BAUEN" = 0 ] && [ "${#ERNEUERN[@]}" = 0 ]; then
  if [ "$ABGELAUFEN" = 1 ]; then exit 10; fi
  if [ "$UNKLAR" = 1 ]; then echo "Beim Rest gibt es keine Updates."; exit 2; fi
  echo "Alles aktuell, nichts zu tun."
  exit 0
fi
if [ "${#HOLEN[@]}" -gt 0 ]; then echo "Holen:     ${HOLEN[*]}"; fi
if [ "$BAUEN" = 1 ]; then echo "Bauen:     $PHP mit ${#CAS[@]} Zertifikat(en) aus $HOST_CAS"; fi
echo "Erneuern:  ${ERNEUERN[*]:-nichts}"
if [ "$SPRUNG" = 1 ]; then
  echo "Mit dem MySQL-Sprung ist der Kalender einige Minuten weg; zurueck geht es nur ueber die Sicherung."
fi

if [ "$NUR_PRUEFEN" = 1 ]; then exit 10; fi
if ! [ -t 0 ]; then
  echo "Kein Terminal, also keine Rueckfrage: nichts eingespielt."
  exit 10
fi
antwort=
read -r -p $'\nUpdate jetzt einspielen? [j/N] ' antwort || true
case $antwort in
  j|J|ja|Ja) ;;
  *) echo "Nichts geaendert."; exit 10 ;;
esac

# Bis zur Sicherung laufen die alten Container weiter; ein Fehler bis dahin bleibt folgenlos
trap 'echo "Abgebrochen (Zeile $LINENO), die Container laufen unveraendert weiter." >&2' ERR
ZEIT=$(date +%Y%m%d-%H%M%S)
DUMP='' KALT=''
install -d -m 700 "$SICHERUNG"

schritt "Laufende Images als :vorher merken"
for d in "${ERNEUERN[@]}"; do
  img=${IMAGE_VON[$d]}
  docker tag "${ALT[$d]}" "${img%%:*}:vorher"
done

if [ "${#HOLEN[@]}" -gt 0 ]; then
  schritt "Images holen"
  for img in "${HOLEN[@]}"; do docker pull -q "$img"; done
fi
if [ "$BAUEN" = 1 ]; then baue_php; fi
probe_php

# nginx zuerst, damit nach dem Dump keine Buchung mehr dazukommt
abbruch() {
  trap - ERR
  echo "Abgebrochen (Zeile $1), starte die bisherigen Container wieder." >&2
  docker start "$(container mysql)" "$(container php-fpm)" "$(container nginx)" >&2
}
trap 'abbruch $LINENO; exit 1' ERR
schritt "Kalender anhalten"
docker compose stop nginx
TERMINE=$(sql 'select count(*) from ea_appointments')
sichere
trap - ERR

schritt "Container erneuern"
# nginx danach neu starten, weil er sich die alte Adresse von php-fpm merkt
if ! docker compose up -d --no-build --pull never || ! docker compose restart nginx; then rueckweg; exit 1; fi
PORT=$(docker compose port nginx 80 | head -n 1)
PORT=${PORT##*:}

if ! pruefe_danach; then rueckweg; exit 1; fi
printf '\nFertig. Die bisherigen Images liegen noch als :vorher da, die Sicherung in %s.\n' "$SICHERUNG"
