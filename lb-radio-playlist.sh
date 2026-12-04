#!/bin/bash

# --- KONFIGURATION ---
# Zugangsdaten NICHT hier eintragen, sondern in subsonic.env neben diesem Skript:
#   NEXTCLOUD_URL="https://deine-cloud.tld"
#   SUBSONIC_USER="benutzer"
#   SUBSONIC_PASS="app-passwort"
# Datei mit chmod 600 schützen!
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -f "$SCRIPT_DIR/subsonic.env" ] && source "$SCRIPT_DIR/subsonic.env"

FUZZY_THRESHOLD=75   # Mindest-Übereinstimmung in %
LB_MODE="medium"     # easy | medium | hard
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

echo "🎵 Seed-Playlist: '$PLAYLIST_NAME' | Ziel: $WANT_COUNT neue Songs"
echo "-----------------------------------"

BASE_URL="${NEXTCLOUD_URL}/index.php/apps/music/subsonic/rest"

call_subsonic() {
    local method="$1"
    shift
    curl -s -G "${BASE_URL}/${method}.view" \
      --data-urlencode "u=${SUBSONIC_USER}" \
      --data-urlencode "p=${SUBSONIC_PASS}" \
      --data-urlencode "v=1.13.0" \
      --data-urlencode "c=lb-radio-script" \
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

# --- 3. LISTENBRAINZ: ÄHNLICHE SONGS ZU DEN SEEDS ---
echo "🧠 Frage ListenBrainz (LB Radio, Modus: $LB_MODE)..."
SUGGESTIONS=$(echo "$SEED_LINES" | LB_MODE="$LB_MODE" python3 -c '
import sys, os, json
import urllib.request, urllib.parse

seeds = [l.strip() for l in sys.stdin if l.strip()]
mode = os.environ.get("LB_MODE", "medium")

def get(url):
    with urllib.request.urlopen(url, timeout=20) as r:
        return json.loads(r.read().decode())

def post(url, data):
    body = urllib.parse.urlencode(data).encode()
    req = urllib.request.Request(url, data=body)
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read().decode())

rec_mbids, artist_mbids = [], []
for s in seeds:
    artist, _, title = s.partition(" - ")
    try:
        q = {"recording_name": title}
        if artist:
            q["artist_name"] = artist
        d = get("https://api.listenbrainz.org/1/metadata/lookup/?" + urllib.parse.urlencode(q))
        if d.get("recording_mbid"):
            rec_mbids.append(d["recording_mbid"])
            continue
    except Exception:
        pass
    try:
        if artist:
            d = get("https://api.listenbrainz.org/1/metadata/lookup/?" + urllib.parse.urlencode({"artist_name": artist}))
            if d.get("artist_mbid"):
                artist_mbids.append(d["artist_mbid"])
    except Exception:
        pass

suggestions = []

def collect(obj):
    if isinstance(obj, dict):
        title = obj.get("recording_name") or obj.get("title")
        artist = obj.get("artist_name", "")
        if not artist and isinstance(obj.get("artist_credit"), list):
            artist = ", ".join(p.get("name", "") for p in obj["artist_credit"] if isinstance(p, dict))
        if title:
            suggestions.append((artist, title))
        for v in obj.values():
            collect(v)
    elif isinstance(obj, list):
        for v in obj:
            collect(v)

attempts = []
if rec_mbids:
    attempts.append({"mode": mode, "seed_recordings": ",".join(rec_mbids)})
if artist_mbids:
    attempts.append({"mode": mode, "seed_artists": ",".join(artist_mbids)})

for data in attempts:
    try:
        res = post("https://api.listenbrainz.org/1/lb-radio/session/", data)
        collect(res)
        if suggestions:
            break
    except Exception as e:
        print(f"LB Radio Fehler: {e}", file=sys.stderr)

seed_set = set(seeds)
seen = set()
for a, t in suggestions:
    line = f"{a} - {t}" if a else t
    if line not in seen and line not in seed_set:
        seen.add(line)
        print(line)
' 2>/dev/null)

SUGGEST_COUNT=$(echo "$SUGGESTIONS" | grep -c . || true)
echo "💡 $SUGGEST_COUNT Vorschläge von ListenBrainz erhalten."

if [ "$SUGGEST_COUNT" -lt 1 ]; then
    echo "❌ Keine Vorschläge von ListenBrainz — Playlist wird nicht verändert."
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
