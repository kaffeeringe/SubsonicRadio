#!/bin/bash

# --- KONFIGURATION ---
# Zugangsdaten + API-Key kommen aus subsonic.env neben diesem Skript:
#   NEXTCLOUD_URL="https://deine-cloud.tld"
#   SUBSONIC_USER="benutzer"
#   SUBSONIC_PASS="app-passwort"
#   MISTRAL_API_KEY="..."   (von https://console.mistral.ai -> API Keys)
# Datei mit chmod 600 schützen!
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -f "$SCRIPT_DIR/subsonic.env" ] && source "$SCRIPT_DIR/subsonic.env"

FUZZY_THRESHOLD=75   # Mindest-Übereinstimmung in %
LLM_MODEL="${LLM_MODEL:-mistral-large-latest}"
MAX_SEEDS=10

PLAYLIST_NAME=""
WANT_COUNT=""

while [[ "$#" -gt 0 ]]; do
    case $1 in
        -pl|--playlist) PLAYLIST_NAME="$2"; shift 2 ;;
        -n|--count)     WANT_COUNT="$2"; shift 2 ;;
        -h|--help)
            echo "Nutzung: $0 -pl \"Playlist Name\" -n <Anzahl neuer Songs>"
            exit 0 ;;
        *)
            echo "❌ Unbekannter Parameter: $1"
            echo "Nutzung: $0 -pl \"Playlist Name\" -n <Anzahl neuer Songs>"
            exit 1 ;;
    esac
done

[ -z "$PLAYLIST_NAME" ] && { echo "❌ Playlist-Name fehlt (-pl)"; exit 1; }
[[ "$WANT_COUNT" =~ ^[0-9]+$ ]] && [ "$WANT_COUNT" -gt 0 ] || { echo "❌ Ungültige Anzahl (-n)"; exit 1; }

: "${NEXTCLOUD_URL:?NEXTCLOUD_URL fehlt (subsonic.env oder Umgebungsvariable)}"
: "${SUBSONIC_USER:?SUBSONIC_USER fehlt}"
: "${SUBSONIC_PASS:?SUBSONIC_PASS fehlt}"
: "${MISTRAL_API_KEY:?MISTRAL_API_KEY fehlt (subsonic.env oder Umgebungsvariable)}"

command -v jq > /dev/null || { echo "❌ jq wird benötigt (apt install jq)"; exit 1; }

echo "🎵 Seed-Playlist: '$PLAYLIST_NAME' | Ziel: $WANT_COUNT neue Songs (LLM: $LLM_MODEL)"
echo "-----------------------------------"

BASE_URL="${NEXTCLOUD_URL}/index.php/apps/music/subsonic/rest"

call_subsonic() {
    local method="$1"
    shift
    curl -s -G "${BASE_URL}/${method}.view" \
      --data-urlencode "u=${SUBSONIC_USER}" \
      --data-urlencode "p=${SUBSONIC_PASS}" \
      --data-urlencode "v=1.13.0" \
      --data-urlencode "c=llm-radio-script" \
      "$@"
}

# --- 1. PLAYLIST FINDEN ---
PLAYLISTS_XML=$(call_subsonic "getPlaylists")
PLAYLIST_NAME_XML=$(echo "$PLAYLIST_NAME" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
PLAYLIST_ID=$(echo "$PLAYLISTS_XML" | grep -oP '<playlist id="[^"]+" name="'"$PLAYLIST_NAME_XML"'"' | grep -oP '(?<=id=")[^"]+' | head -n 1)

if [ -z "$PLAYLIST_ID" ]; then
    echo "❌ Playlist '$PLAYLIST_NAME' nicht gefunden."
    exit 1
fi
echo "✅ Playlist-ID: $PLAYLIST_ID"

# --- 2. SEED-SONGS AUSLESEN ---
PLAYLIST_XML=$(call_subsonic "getPlaylist" --data-urlencode "id=${PLAYLIST_ID}")
SEEDS=$(echo "$PLAYLIST_XML" | python3 -c '
import sys
import xml.etree.ElementTree as ET
root = ET.fromstring(sys.stdin.read())
for e in root.iter():
    if e.tag.split("}")[-1] != "entry":
        continue
    i = e.attrib.get("id", "")
    t = e.attrib.get("title", "")
    a = e.attrib.get("artist", "")
    if i:
        print(f"{i}\t{a} - {t}" if a else f"{i}\t{t}")
')

SEED_COUNT=$(echo "$SEEDS" | grep -c . || true)
if [ "$SEED_COUNT" -lt 1 ]; then
    echo "❌ Playlist ist leer — lege zuerst 5-10 Seed-Songs im Player an."
    exit 1
fi
echo "🌱 $SEED_COUNT Seed-Song(s) gelesen."

SEED_IDS=$(echo "$SEEDS" | cut -f1 | tr '\n' ' ')
SEED_LINES=$(echo "$SEEDS" | cut -f2- | head -n "$MAX_SEEDS")

# --- 3. MISTRAL-API: VIBE-KURATIERTE VORSCHLÄGE ---
ASK_COUNT=$(( WANT_COUNT * 3 > 30 ? WANT_COUNT * 3 : 30 ))
echo "🧠 Frage Mistral ($LLM_MODEL, ${ASK_COUNT} Vorschläge angefragt)..."

call_mistral_raw() {
    local sysmsg="$1"
    local usermsg="$2"
    local body raw code resp attempt
    body=$(jq -n \
      --arg model "$LLM_MODEL" \
      --arg sysmsg "$sysmsg" \
      --arg usermsg "$usermsg" '{
        model: $model,
        messages: [
          {role: "system", content: $sysmsg},
          {role: "user", content: $usermsg}
        ]
      }')
    for attempt in 1 2; do
        raw=$(curl -s -m 90 -w '\n%{http_code}' https://api.mistral.ai/v1/chat/completions \
              -H "Authorization: Bearer ${MISTRAL_API_KEY//$'\n'/}" \
              -H "Content-Type: application/json" \
              -d "$body")
        code="${raw##*$'\n'}"
        resp="${raw%$'\n'*}"
        [ "$code" = "000" ] && { sleep 2; continue; }
        break
    done
    if [ "$code" != "200" ] || ! echo "$resp" | jq -e '.choices[0].message.content' > /dev/null 2>&1; then
        echo "❌ Mistral-API-Fehler (HTTP $code):" >&2
        echo "$resp" | jq -r '.error.message // .' >&2 2>/dev/null || echo "$resp" >&2
        return 1
    fi
    echo "$resp" | jq -r '.choices[0].message.content | if type == "array" then (map(select(.type == "text") | .text) | join("\n")) else . end' | tee "${LLM_DEBUG_FILE:-/tmp/llm-last-response.txt}"
}

call_mistral() {
    local strict="$1"
    local sysmsg="Du bist ein erfahrener DJ und Musikexperte. Antworte AUSSCHLIESSLICH mit einer Liste im Format \"Artist - Titel\", eine Zeile pro Song, maximal 2 Songs pro Artist. Keine Nummerierung, keine Aufzaehlungspunkte, keine Erklaerungen, kein Markdown, kein JSON. Nur reale, existierende Songs. Waehle die Songs wie ein DJ: Sind die Seeds vor allem Hits und Klassiker, schlage Hits und Klassiker vor; sind es eher schraege oder unbekannte Titel, greife tief in die Plattenkiste. Mische Bekanntes und weniger Bekanntes passend zum Vibe."
    [ -n "$strict" ] && sysmsg="$sysmsg WICHTIG: Die Antwort darf nichts ausser den Song-Zeilen enthalten, beginn direkt mit der ersten Zeile."
    local usermsg="Schlage ${ASK_COUNT} Songs vor, die stilistisch zu diesen Songs passen:\n${SEED_LINES}"
    [ -n "$LLM_VIBE" ] && usermsg="Vibe-Analyse der Seed-Playlist:\n${LLM_VIBE}\n\nSchlage ${ASK_COUNT} Songs vor, die zu diesem Vibe passen. Die Seeds waren:\n${SEED_LINES}"
    call_mistral_raw "$sysmsg" "$usermsg"
}

cleanup_suggestions() {
    sed -e 's/```[a-z]*//g' -e 's/^[[:space:]]*[-*•]//' -e 's/^[[:space:]]*[0-9][0-9]*[.)][[:space:]]*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
      | grep -E '^[^"{}]+ - [^"{}]+$' \
      | grep -viE '\b(live|demo|remix|interview|session|outro|intro|acoustic|instrumental|karaoke|remaster|edit|stereo|mono)\b' \
      | awk -F' - ' '{ c[$1]++; if (c[$1] <= 2) print }' \
      | awk '!seen[$0]++'
}

echo "🔍 Analysiere zuerst den Vibe der Seed-Playlist..."
LLM_VIBE=$(call_mistral_raw \
    "Du bist ein Musikexperte. Analysiere auf Deutsch in maximal 5 Saetzen: Welchen Vibe hat diese Songliste? Was fuer Musik ist das (Genre, Stimmung, Aera, gemeinsame Merkmale)? Beurteile ausserdem: Sind das eher Mainstream-Hits und Klassiker oder Nischen-/Geheimtipp-Titel? Antworte nur mit der Analyse, ohne Einleitung." \
    "Analysiere diese Songs:\n${SEED_LINES}") || LLM_VIBE=""
if [ -n "$LLM_VIBE" ]; then
    echo "🎨 Vibe: $(echo "$LLM_VIBE" | head -c 300)"
fi

SUGGESTIONS=$(call_mistral "" | cleanup_suggestions)
SUGGEST_COUNT=$(echo "$SUGGESTIONS" | grep -c . || true)

if [ "$SUGGEST_COUNT" -lt 5 ]; then
    echo "⚠️  Nur $SUGGEST_COUNT saubere Zeilen — versuche erneut mit strengerem Prompt..."
    RETRY=$(call_mistral "strict" | cleanup_suggestions)
    SUGGESTIONS=$(printf "%s\n%s\n" "$SUGGESTIONS" "$RETRY" | awk 'NF && !seen[$0]++')
    SUGGEST_COUNT=$(echo "$SUGGESTIONS" | grep -c . || true)
fi

echo "💡 $SUGGEST_COUNT brauchbare Vorschläge von Mistral erhalten."

if [ "$SUGGEST_COUNT" -lt 1 ]; then
    echo "❌ Keine Vorschläge erhalten — Playlist wird nicht verändert."
    echo "Roh-Antwort von Mistral gespeichert in: ${LLM_DEBUG_FILE:-/tmp/llm-last-response.txt}"
    exit 1
fi

# --- 4. FUZZY-MATCHER GEGEN DIE EIGENE SAMMLUNG ---
find_best_match() {
    local xml_data="$1"
    local target_title="$2"
    local target_artist="$3"
    local threshold="$4"

    export XML_DATA="$xml_data"
    export TARGET_TITLE="$target_title"
    export TARGET_ARTIST="$target_artist"
    export THRESHOLD="$threshold"

    python3 << 'EOF' 2>/dev/null
import os, sys, difflib, re
import xml.etree.ElementTree as ET

def clean_string(s):
    if not s: return ""
    s = s.replace("\u2019", "'")
    s = re.sub(r"\s*[\(\[][^\]\)]*(remaster|live|cover|edit|version|explicit|feat|ft)[^\]\)]*[\)\]]", "", s, flags=re.IGNORECASE)
    return " ".join(s.lower().split())

def similarity(s1, s2):
    if not s1 or not s2: return 0
    return int(difflib.SequenceMatcher(None, s1, s2).ratio() * 100)

xml_str = os.getenv("XML_DATA", "")
req_title = os.getenv("TARGET_TITLE", "")
req_artist = os.getenv("TARGET_ARTIST", "")
try:
    threshold = int(os.getenv("THRESHOLD", "75"))
except:
    threshold = 75

if not xml_str or not req_title:
    print("NOT_FOUND|0|Keine Daten")
    sys.exit(0)

try:
    root = ET.fromstring(xml_str)
    songs = root.findall(".//{*}song")
    if not songs: songs = root.iter("song")

    best_id = ""
    best_score = 0
    best_name = ""

    clean_req_title = clean_string(req_title)
    clean_req_artist = clean_string(req_artist)

    for song in songs:
        song_id = song.attrib.get("id")
        title = song.attrib.get("title", "")
        artist = song.attrib.get("artist", "")
        if not song_id: continue

        title_score = similarity(clean_string(title), clean_req_title)
        if req_artist:
            artist_score = similarity(clean_string(artist), clean_req_artist)
            if artist_score < 50:
                total_score = 0
            else:
                total_score = int((title_score * 0.5) + (artist_score * 0.5))
        else:
            total_score = title_score

        if total_score > best_score:
            best_score = total_score
            best_id = song_id
            best_name = f"{title} - {artist}"

    if best_id and best_score >= threshold:
        print(f"FOUND|{best_id}|{best_score}")
    elif best_id:
        print(f"LOW_SCORE|{best_name}|{best_score}")
    else:
        print("NOT_FOUND|0|Keine Treffer in Subsonic")
except Exception:
    print("ERROR|0|XML-Fehler")
EOF
}

NEW_IDS=""
NEW_COUNT=0

while IFS= read -r line && [ "$NEW_COUNT" -lt "$WANT_COUNT" ]; do
    [ -z "${line// }" ] && continue

    if [[ "$line" =~ " - " ]]; then
        ARTIST=$(echo "$line" | sed 's/ - .*//' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        TITLE=$(echo "$line" | sed 's/.* - //' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    else
        ARTIST=""
        TITLE=$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    fi
    [ -z "$TITLE" ] && continue

    echo -n "Suche: '$TITLE' (von '$ARTIST') ... "
    SEARCH_RES=$(call_subsonic "search3" --data-urlencode "query=${TITLE}" --data-urlencode "songCount=30")
    MATCH_RESULT=$(find_best_match "$SEARCH_RES" "$TITLE" "$ARTIST" "$FUZZY_THRESHOLD")
    STATUS=$(echo "$MATCH_RESULT" | cut -d'|' -f1)

    if [ "$STATUS" != "FOUND" ] && [ -n "$ARTIST" ]; then
        SEARCH_RES=$(call_subsonic "search3" --data-urlencode "query=${ARTIST} ${TITLE}" --data-urlencode "songCount=40")
        MATCH_RESULT=$(find_best_match "$SEARCH_RES" "$TITLE" "$ARTIST" "$FUZZY_THRESHOLD")
        STATUS=$(echo "$MATCH_RESULT" | cut -d'|' -f1)
    fi

    VAL1=$(echo "$MATCH_RESULT" | cut -d'|' -f2)
    VAL2=$(echo "$MATCH_RESULT" | cut -d'|' -f3)

    if [ "$STATUS" = "FOUND" ]; then
        if [[ " $SEED_IDS $NEW_IDS " == *" $VAL1 "* ]]; then
            echo "⏭️  Bereits in der Seed-Liste."
        else
            echo "✅ Gefunden! ($VAL2%)"
            NEW_IDS="$NEW_IDS $VAL1"
            ((NEW_COUNT++))
        fi
    elif [ "$STATUS" = "LOW_SCORE" ]; then
        echo "⚠️  Nicht eindeutig (Veto): '$VAL1' mit nur $VAL2%"
    else
        echo "❌ Nicht in der Sammlung. ($VAL2)"
    fi

    sleep 0.1
done <<< "$SUGGESTIONS"

echo "-----------------------------------"
echo "🎯 $NEW_COUNT von $WANT_COUNT gewünschten neuen Songs gefunden."

if [ "$NEW_COUNT" -lt 1 ]; then
    echo "ℹ️  Keine neuen Songs gefunden — Playlist bleibt unverändert."
    exit 0
fi

# --- 5. PLAYLIST KOMPLETT NEU SCHREIBEN ---
ALL_IDS=""
for id in $SEED_IDS $NEW_IDS; do
    ALL_IDS="$ALL_IDS --data-urlencode songId=$id"
done

echo "🗑️  Alte Playlist wird gelöscht und neu aufgebaut (Seeds + neue Songs)..."
call_subsonic "deletePlaylist" --data-urlencode "id=${PLAYLIST_ID}" > /dev/null
FINAL_RES=$(call_subsonic "createPlaylist" --data-urlencode "name=${PLAYLIST_NAME}" $ALL_IDS)

if echo "$FINAL_RES" | grep -q 'status="ok"'; then
    echo "🎉 Fertig! Playlist '$PLAYLIST_NAME' enthält jetzt $((SEED_COUNT + NEW_COUNT)) Songs."
else
    echo "❌ Fehler beim Neuaufbau der Playlist:"
    echo "$FINAL_RES"
    exit 1
fi
