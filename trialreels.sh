#!/bin/bash
# FINCH BEATS – trial reels automatisch plaatsen via de Instagram-API.
#
#   ./trialreels.sh controleer     token en account testen (post niets)
#   ./trialreels.sh lijst          schema en status tonen
#   ./trialreels.sh proef          laten zien wat er NU geplaatst zou worden (post niets)
#   ./trialreels.sh draai          plaatst alles wat aan de beurt is (dit doet launchd rond elk tijdstip uit het schema)
#   ./trialreels.sh analyse        cijfers per reel ophalen + rapport (analyse/RAPPORT.md)
#   ./trialreels.sh besttijd       uren waarop je volgers online zijn (analyse/beste_tijden.tsv)
#   ./trialreels.sh installeer     automatisch draaien aanzetten (launchd, incl. dagelijkse analyse).
#                                  Opnieuw draaien als er een NIEUW tijdstip in het schema komt.
#   ./trialreels.sh verwijder      automatisch draaien uitzetten
#
# Elke reel gaat als TRIAL REEL (alleen niet-volgers, graduation_strategy=MANUAL).

set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
SCHEMA="$DIR/schema.tsv"
STATUS="$DIR/geplaatst.tsv"          # datum<TAB>tijd<TAB>bestand<TAB>media-id<TAB>link
LOG="$DIR/logs/trialreels.log"
LABEL="nl.finchbeats.trialreels"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
TRIAL_PARAMS='{"graduation_strategy":"MANUAL"}'

mkdir -p "$DIR/logs"; touch "$STATUS"

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG"; }

# JSON-veld uitlezen: echo '{...}' | jget pad.naar.veld
jget() {
  perl -MJSON::PP -e '
    my $t = do { local $/; <STDIN> }; my $j = eval { decode_json($t) } or exit 0;
    my $v = $j; for my $k (split /\./, $ARGV[0]) { $v = ref $v eq "HASH" ? $v->{$k} : undef }
    print defined $v ? $v : "";' "$1"
}

laad_config() {
  if [ -f "$DIR/config" ]; then
    chmod 600 "$DIR/config"
    # shellcheck disable=SC1091
    . "$DIR/config"
  elif [ -z "${ACCESS_TOKEN:-}" ]; then   # cloud (GitHub Actions): gegevens komen uit omgevingsvariabelen/secrets
    echo "Geen config en geen ACCESS_TOKEN-omgevingsvariabele gevonden."; exit 1
  fi
  : "${API_HOST:=graph.instagram.com}" "${API_VERSION:=v24.0}" "${MAX_TE_LAAT_MIN:=120}"
  [ -n "${ACCESS_TOKEN:-}" ] || { echo "ACCESS_TOKEN is leeg in config."; exit 1; }
  API="https://$API_HOST/$API_VERSION"
  if [ -z "${IG_USER_ID:-}" ]; then   # ID zelf ophalen met het token
    IG_USER_ID=$(api_get "me?fields=user_id" | jget user_id)
    [ -n "$IG_USER_ID" ] || { echo "Kon het account-ID niet ophalen met dit token."; exit 1; }
  fi
}

# GET met token in de header (niet in de URL)
api_get()  { curl -sS --max-time 60 -H "Authorization: Bearer $ACCESS_TOKEN" "$API/$1"; }

fout_in() { local m; m=$(printf '%s' "$1" | jget error.message); [ -n "$m" ] && { echo "$m"; return 0; }; return 1; }

# Werkt op macOS (date -j) en Linux/GitHub Actions (date -d). Tijden in het schema zijn Amsterdam-tijd (TZ).
epoch() { date -j -f '%Y-%m-%d %H:%M' "$1 $2" '+%s' 2>/dev/null || date -d "$1 $2" '+%s' 2>/dev/null; }

al_geplaatst() { grep -q "^$1	$2	$3	" "$STATUS"; }

# Is dit bestand ooit al geplaatst (op welke datum dan ook)? Extra vangnet tegen dubbel posten.
ooit_geplaatst() { awk -F'\t' -v f="$1" '$3==f && $4!="OVERGESLAGEN" {gevonden=1} END {exit !gevonden}' "$STATUS"; }

# Schema-regels zonder commentaar: datum tijd bestand bijschrift
schema_regels() { grep -v '^#' "$SCHEMA" | grep -v '^[[:space:]]*$'; }

controleer() {
  laad_config
  local r
  if [ "$API_HOST" = "graph.facebook.com" ]; then   # Facebook-token (EAA…): account opvragen via het ID
    r=$(api_get "$IG_USER_ID?fields=id,username,followers_count")
    if m=$(fout_in "$r"); then echo "FOUT van Instagram: $m"; exit 1; fi
    echo "Verbonden als: @$(printf '%s' "$r" | jget username)  (volgers: $(printf '%s' "$r" | jget followers_count), id: $(printf '%s' "$r" | jget id))"
    local q; q=$(api_get "$IG_USER_ID/content_publishing_limit?fields=quota_usage,config")
    if m=$(fout_in "$q"); then echo "LET OP: publiceren lijkt niet toegestaan: $m"; else echo "Publiceerrecht: ok"; fi
  else
    r=$(api_get "me?fields=user_id,username,account_type")
    if m=$(fout_in "$r"); then echo "FOUT van Instagram: $m"; exit 1; fi
    echo "Verbonden als: @$(printf '%s' "$r" | jget username)  (type: $(printf '%s' "$r" | jget account_type), id: $(printf '%s' "$r" | jget user_id))"
  fi
  [ "$(printf '%s' "$r" | jget username)" = "fnchmastering" ] || echo "LET OP: dit is niet @fnchmastering!"
  local missend=0
  while IFS=$'\t' read -r d t f c; do
    if [ -d "$DIR/videos" ]; then
      [ -f "$DIR/videos/$f" ] || { echo "Ontbreekt: videos/$f"; missend=1; }
    else   # cloud: video's komen van Google Drive
      [ -n "$(drive_url "$f")" ] || { echo "Geen Drive-link: $f"; missend=1; }
    fi
    [ -f "$DIR/bijschriften/$c.txt" ] || { echo "Ontbreekt: bijschriften/$c.txt"; missend=1; }
  done < <(schema_regels)
  [ $missend = 0 ] && echo "Alle video's en bijschriften aanwezig."
  # Komende reels met een directe link: Instagram de video laten verwerken, ZONDER te publiceren
  local url id st i
  while IFS=$'\t' read -r d t f c; do
    [[ "$d" < "$(date +%F)" ]] && continue
    al_geplaatst "$d" "$t" "$f" && continue
    url=$(drive_url "$f"); case "$url" in *google.com/*|"") continue;; esac
    r=$(curl -sS --max-time 120 -X POST "$API/$IG_USER_ID/media" --data-urlencode "media_type=REELS" --data-urlencode "video_url=$url" \
          --data-urlencode "caption@$DIR/bijschriften/$c.txt" --data-urlencode "trial_params=$TRIAL_PARAMS" --data-urlencode "access_token=$ACCESS_TOKEN")
    id=$(printf '%s' "$r" | jget id); [ -n "$id" ] || { echo "VIDEOTEST $f: FOUT $r"; continue; }
    for i in $(seq 1 30); do st=$(api_get "$id?fields=status_code" | jget status_code); [ "$st" = IN_PROGRESS ] || break; sleep 5; done
    echo "VIDEOTEST $f ($d $t): $st $(api_get "$id?fields=status" | jget status)  (niet gepubliceerd)"
  done < <(schema_regels)
}

lijst() {
  local nu; nu=$(date +%s)
  printf '%-10s %-5s  %-38s %-3s  %s\n' DATUM TIJD BESTAND BS STATUS
  while IFS=$'\t' read -r d t f c; do
    local s="gepland"
    if al_geplaatst "$d" "$t" "$f"; then s="geplaatst: $(grep "^$d	$t	$f	" "$STATUS" | cut -f5)"
    elif [ "$(epoch "$d" "$t")" -le "$nu" ]; then s="AAN DE BEURT / gemist"; fi
    printf '%-10s %-5s  %-38s %-3s  %s\n' "$d" "$t" "$f" "$c" "$s"
  done < <(schema_regels)
}

# Google Drive-deellink uit drive-links.tsv (bestand<TAB>link) omzetten naar een directe download-URL
drive_url() {
  local link fid
  link=$(awk -F'\t' -v f="$1" '$1==f {print $2; exit}' "$DIR/drive-links.tsv" 2>/dev/null)
  [ -n "$link" ] || return 0
  case "$link" in *google.com/*) ;; https://*) printf '%s' "$link"; return 0;; esac   # directe videolink (geen Drive)
  fid=$(printf '%s' "$link" | sed -nE 's#.*/d/([A-Za-z0-9_-]+).*#\1#p; s#.*[?&]id=([A-Za-z0-9_-]+).*#\1#p' | head -1)
  [ -n "$fid" ] || return 0
  printf 'https://drive.usercontent.google.com/download?id=%s&export=download&confirm=t' "$fid"
}

plaats_een() {  # d t f c
  local d=$1 t=$2 f=$3 c=$4 video="$DIR/videos/$3" bs="$DIR/bijschriften/$4.txt" r id uri size st i mid link
  log "Start: $d $t  $f  (bijschrift $c)"

  # 1. Container aanmaken als TRIAL REEL via video_url (Google Drive-link).
  #    De oude resumable upload negeerde trial_params, daarom alleen nog video_url.
  local url; url=$(drive_url "$f")
  [ -n "$url" ] || { log "FOUT: geen Google Drive-link voor $f in drive-links.tsv"; return 1; }
  local ct; ct=$(curl -sSL -o /dev/null --max-time 60 -r 0-1023 -w '%{http_code} %{content_type}' "$url")
  log "Drive-link test: $ct"
  case "$ct" in 2*" video/"*|2*" application/octet-stream"*) ;; *) log "FOUT: Drive-link geeft geen video terug ($ct). Staat delen op 'Iedereen met de link'?"; return 1;; esac
  r=$(curl -sS --max-time 120 -X POST "$API/$IG_USER_ID/media" \
        --data-urlencode "media_type=REELS" \
        --data-urlencode "video_url=$url" \
        --data-urlencode "caption@$bs" \
        --data-urlencode "trial_params=$TRIAL_PARAMS" \
        --data-urlencode "access_token=$ACCESS_TOKEN")
  log "DEBUG container-antwoord: $r"
  if m=$(fout_in "$r"); then log "FOUT container: $m"; return 1; fi
  id=$(printf '%s' "$r" | jget id)
  [ -n "$id" ] || { log "FOUT: geen container-id ontvangen: $r"; return 1; }

  # 3. Wachten tot Instagram de video verwerkt heeft (max ~15 min)
  for i in $(seq 1 90); do
    st=$(api_get "$id?fields=status_code" | jget status_code)
    [ "$st" = "FINISHED" ] && break
    [ "$st" = "ERROR" ] || [ "$st" = "EXPIRED" ] && { log "FOUT verwerking: $(api_get "$id?fields=status")"; return 1; }
    sleep 10
  done
  [ "$st" = "FINISHED" ] || { log "FOUT: verwerking niet klaar na 15 min (status: $st)"; return 1; }

  log "DEBUG container (met trial_params): $(api_get "$id?fields=id,status_code,status,trial_params")"
  log "DEBUG container (basis): $(api_get "$id?fields=id,status_code,status")"

  # 4. Publiceren
  r=$(curl -sS --max-time 120 -X POST "$API/$IG_USER_ID/media_publish" \
        --data-urlencode "creation_id=$id" --data-urlencode "access_token=$ACCESS_TOKEN")
  if m=$(fout_in "$r"); then log "FOUT publiceren: $m"; return 1; fi
  mid=$(printf '%s' "$r" | jget id)
  [ -n "$mid" ] || { log "FOUT: geen media-id na publiceren: $r"; return 1; }

  # 5. Controle: bijschrift terugleggen naast het origineel
  r=$(api_get "$mid?fields=permalink,caption,media_product_type,timestamp")
  log "DEBUG media na publiceren: $r"
  log "DEBUG media trial-velden: $(api_get "$mid?fields=media_product_type,is_shared_to_feed,trial_params")"
  link=$(printf '%s' "$r" | jget permalink)
  if [ "$(printf '%s' "$r" | jget caption)" = "$(cat "$bs")" ]; then ok="bijschrift klopt"; else ok="LET OP: bijschrift wijkt af"; fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$d" "$t" "$f" "$mid" "${link:-?}" >> "$STATUS"
  log "GEPLAATST (trial nog NIET bevestigd, zie DEBUG): $f → ${link:-media $mid} ($ok)"
}

draai() {  # $1 = "proef" voor alleen tonen
  local modus=${1:-echt} nu tijdstip laat
  [ "$modus" = proef ] || laad_config
  # Slot, zodat twee runs nooit tegelijk posten
  if ! mkdir "$DIR/.slot" 2>/dev/null; then
    if [ -n "$(find "$DIR/.slot" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then rmdir "$DIR/.slot"; mkdir "$DIR/.slot"; else exit 0; fi
  fi
  trap 'rmdir "$DIR/.slot" 2>/dev/null' EXIT
  : "${MAX_TE_LAAT_MIN:=120}" "${VOORSPRONG_MIN:=10}"
  while IFS=$'\t' read -r d t f c extra; do
    al_geplaatst "$d" "$t" "$f" && continue
    grep -q "^$d	$t	$f	OVERGESLAGEN" "$STATUS" && continue
    nu=$(date +%s); tijdstip=$(epoch "$d" "$t")
    [ -n "$tijdstip" ] || { log "Onleesbare regel in schema: $d $t"; continue; }
    [ $(( tijdstip - VOORSPRONG_MIN * 60 )) -le "$nu" ] || continue   # VOORSPRONG_MIN minuten vóór het tijdstip al plaatsen
    laat=$(( (nu - tijdstip) / 60 ))
    if [ "$laat" -gt "$MAX_TE_LAAT_MIN" ]; then
      if [ "$modus" = proef ]; then echo "zou OVERSLAAN (${laat} min te laat): $d $t $f"; continue; fi
      printf '%s\t%s\t%s\tOVERGESLAGEN\t%s min te laat\n' "$d" "$t" "$f" "$laat" >> "$STATUS"
      log "OVERGESLAGEN: $d $t $f – ${laat} min te laat (Mac sliep?). Plaats hem met de hand of zet hem opnieuw in het schema."
      continue
    fi
    # Hergebruik van een eerder geplaatste video alleen als de schemaregel in kolom 5 "OPNIEUW" heeft.
    if ooit_geplaatst "$f" && [[ "${extra:-}" != *OPNIEUW* ]]; then
      if [ "$modus" = proef ]; then echo "zou OVERSLAAN (al eerder geplaatst): $d $t $f"; continue; fi
      printf '%s\t%s\t%s\tOVERGESLAGEN\tal eerder geplaatst (zet OPNIEUW in kolom 5 om bewust te herhalen)\n' "$d" "$t" "$f" >> "$STATUS"
      log "OVERGESLAGEN: $d $t $f is al eerder geplaatst."
      continue
    fi
    if [ "$modus" = proef ]; then echo "zou NU plaatsen: $d $t $f (bijschrift $c)"; continue; fi
    plaats_een "$d" "$t" "$f" "$c" || log "Mislukt; wordt bij de volgende run opnieuw geprobeerd."
    sleep 60   # nooit twee reels vlak na elkaar
  done < <(schema_regels)
  if [ "$modus" = proef ]; then echo "(proef klaar – er is niets geplaatst)"; elif [ -z "${GEEN_ANALYSE:-}" ]; then dagelijkse_analyse; fi
}

analyse() {   # $1 = analyse | besttijd
  laad_config
  API="$API" ACCESS_TOKEN="$ACCESS_TOKEN" IG_USER_ID="$IG_USER_ID" DIR="$DIR" \
    perl "$DIR/analyse.pl" "${1:-analyse}" 2>&1 | tee -a "$LOG"
  date +%s > "$DIR/analyse/.laatste_run"
}

# Eén keer per dag automatisch analyseren (vanuit 'draai')
dagelijkse_analyse() {
  local laatst=0; [ -f "$DIR/analyse/.laatste_run" ] && laatst=$(cat "$DIR/analyse/.laatste_run")
  [ $(( $(date +%s) - laatst )) -ge 86400 ] || return 0
  log "Dagelijkse analyse…"; analyse analyse >/dev/null; analyse besttijd >/dev/null
}

# Runs rond elk tijdstip uit het schema (regels van vandaag en later): 10 en 5 min ervoor, op het tijdstip zelf,
# en 5, 10, 20 en 40 min erna als herkansing. Zonder tijden in het schema: 12:00 en 18:00.
kalender() {
  local tijden
  tijden=$(schema_regels | awk -F'\t' -v d="$(date +%F)" '$1 >= d {print $2}' | grep -E '^[0-9]{1,2}:[0-9]{2}$' | sort -u)   # alleen tijden van vandaag en later
  [ -n "$tijden" ] || tijden=$'12:00\n18:00'
  for t in $tijden; do
    local h=${t%%:*} m=${t##*:}
    for o in -10 -5 0 5 10 20 40; do echo $(( ( (10#$h * 60 + 10#$m + o) % 1440 + 1440 ) % 1440 )); done
  done | sort -n -u | while read -r min; do
    printf '    <dict><key>Hour</key><integer>%d</integer><key>Minute</key><integer>%d</integer></dict>\n' $((min / 60)) $((min % 60))
  done
}

installeer() {
  laad_config
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$DIR/trialreels.sh</string><string>draai</string></array>
  <key>StartCalendarInterval</key><array>
$(kalender)
  </array>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$DIR/logs/launchd.out</string>
  <key>StandardErrorPath</key><string>$DIR/logs/launchd.err</string>
</dict></plist>
EOF
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
  launchctl bootstrap "gui/$(id -u)" "$PLIST" && echo "Aan: draait rond de tijden uit het schema (10 min ervoor t/m 40 min erna). Sliep de Mac, dan draait hij bij het wakker worden." && echo "Logboek: $LOG"
}

verwijder() {
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null; rm -f "$PLIST"; echo "Uit: automatisch plaatsen is gestopt."
}

instellen() {
  echo "== Instellen trial reels =="
  echo "Plak de gegevens uit je Meta-app (developers.facebook.com › je app › API-configuratie met Instagram-login)."
  local id tok
  read -r -s -p "Toegangstoken (je ziet niets tijdens het plakken, dat klopt): " tok; echo
  read -r -p "Instagram-account-ID (mag je leeg laten, dan zoek ik het zelf op – druk Enter): " id
  id=$(printf '%s' "$id" | tr -d '[:space:]"'); tok=$(printf '%s' "$tok" | tr -d '[:space:]"')
  [ -n "$tok" ] || { echo "Token was leeg, er is niets opgeslagen."; exit 1; }
  umask 077
  sed -e "s|^IG_USER_ID=.*|IG_USER_ID=\"$id\"|" -e "s|^ACCESS_TOKEN=.*|ACCESS_TOKEN=\"$tok\"|" "$DIR/config.example" > "$DIR/config"
  chmod 600 "$DIR/config"
  echo "Opgeslagen in $DIR/config (alleen leesbaar voor jou). Nu testen…"; echo
  controleer
}

case "${1:-}" in
  instellen)  instellen ;;
  controleer) controleer ;;
  lijst)      lijst ;;
  proef)      draai proef ;;
  draai)      draai ;;
  test)       laad_config; [ -n "${2:-}" ] && [ -n "${3:-}" ] || { echo "Gebruik: ./trialreels.sh test <videobestand> <bijschriftnummer>"; exit 1; }
              plaats_een "$(date +%F)" "$(date +%H:%M)" "$2" "$3" ;;
  analyse)    analyse analyse ;;
  besttijd)   analyse besttijd ;;
  installeer) installeer ;;
  verwijder)  verwijder ;;
  *) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
