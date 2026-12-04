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
SUGGESTIONS=$(echo "$SEED_LINES" | LB_MODE="$LB_MODE" WANT_COUNT="$WANT_COUNT" python3 -c '
import sys, os, json, time, random, re
import urllib.request, urllib.parse, urllib.error

seeds = [l.strip() for l in sys.stdin if l.strip()]
mode = os.environ.get("LB_MODE", "medium")
LB_API = "https://api.listenbrainz.org/1"
LABS_API = "https://labs.api.listenbrainz.org"
MB_API = "https://musicbrainz.org/ws/2"
ALGO = "session_based_days_9000_session_300_contribution_5_threshold_15_limit_50_skip_30"
JUNK = re.compile(r"\b(live|demo|remix|interview|session|outro|intro|acoustic|instrumental|karaoke|remaster|edit|single version|album version|stereo|mono)\b", re.I)
UA = {"User-Agent": "lb-radio-playlist/1.0 (https://github.com/kaffeeringe/SubsonicRadio)"}

def get(url):
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read().decode())

def lb_get(path, params):
    return get(f"{LB_API}/{path}?{urllib.parse.urlencode(params)}")

def mb_lookup(artist, title):
    title_q = title.replace(chr(34), " ")
    if artist:
        query = "recording:\"" + title_q + "\" AND artist:\"" + artist.replace(chr(34), " ") + "\""
    else:
        query = "recording:\"" + title_q + "\""
    params = {"query": query, "fmt": "json", "limit": 1}
    url = MB_API + "/recording/?" + urllib.parse.urlencode(params)
    data = None
    for attempt in range(3):
        try:
            data = get(url)
            break
        except urllib.error.HTTPError as e:
            if e.code == 503 and attempt < 2:
                wait = float(e.headers.get("Retry-After") or 5)
                print(f"MusicBrainz 503, warte {wait:.0f}s und versuche erneut...", file=sys.stderr)
                time.sleep(wait)
                continue
            raise
    if data is None:
        return None
    recs = data.get("recordings") or []
    if not recs:
        return None, None
    credit = recs[0].get("artist-credit") or [{}]
    return recs[0].get("id"), ((credit[0].get("artist") or {}).get("id"))

seed_rec_mbids = []
artist_mbids = []
seen_artists = set()
for s in seeds:
    artist, _, title = s.partition(" - ")
    key = (artist or title).strip().lower()
    if key in seen_artists:
        continue
    seen_artists.add(key)
    try:
        rec_mbid, artist_mbid = mb_lookup(artist, title)
        if rec_mbid and rec_mbid not in seed_rec_mbids:
            seed_rec_mbids.append(rec_mbid)
        if artist_mbid and artist_mbid not in artist_mbids:
            artist_mbids.append(artist_mbid)
    except Exception as e:
        print(f"MusicBrainz-Lookup fehlgeschlagen für \"{s}\": {e}", file=sys.stderr)
    time.sleep(1.1)

def collect_sim(obj, out):
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k == "similar_recording_mbid" and isinstance(v, str):
                out.append(v)
            else:
                collect_sim(v, out)
    elif isinstance(obj, list):
        for v in obj:
            collect_sim(v, out)

rec_mbids = []
if seed_rec_mbids:
    try:
        url = LABS_API + "/similar-recordings/json?recording_mbids=" + ",".join(seed_rec_mbids) + "&algorithm=" + ALGO
        collect_sim(get(url), rec_mbids)
        rec_mbids = [m for m in dict.fromkeys(rec_mbids) if m not in seed_rec_mbids]
    except Exception as e:
        print(f"similar-recordings fehlgeschlagen: {e}", file=sys.stderr)

if not rec_mbids and artist_mbids:
    print("Fallback: artist-basiertes LB Radio", file=sys.stderr)

for ambid in artist_mbids:
    if rec_mbids:
        break
    try:
        params = {"mode": mode, "max_similar_artists": 50,
                  "max_recordings_per_artist": 10, "pop_begin": 0, "pop_end": 100}
        res = lb_get(f"lb-radio/artist/{ambid}", params)
        for entries in res.values():
            if not isinstance(entries, list):
                continue
            for item in entries:
                m = item.get("recording_mbid")
                if m and m not in rec_mbids and m not in seed_rec_mbids:
                    rec_mbids.append(m)
    except Exception as e:
        print(f"LB Radio fehlgeschlagen für {ambid}: {e}", file=sys.stderr)

seed_set = set(seeds)
seen = set()
lines = []
try:
    MAX_SUGGESTIONS = max(150, int(os.environ.get("WANT_COUNT", "150")))
except ValueError:
    MAX_SUGGESTIONS = 150
for i in range(0, len(rec_mbids), 50):
    chunk = rec_mbids[i:i + 50]
    try:
        meta = lb_get("metadata/recording/", {"recording_mbids": ",".join(chunk), "inc": "artist"})
        entries = meta.values() if isinstance(meta, dict) else meta
        for item in entries:
            if not isinstance(item, dict):
                continue
            rec = item.get("recording") or {}
            art = item.get("artist") or {}
            title = rec.get("name", "") if isinstance(rec, dict) else ""
            artist = art.get("name", "") if isinstance(art, dict) else ""
            if JUNK.search(title):
                continue
            line = f"{artist} - {title}" if artist and title else title
            if line and line not in seed_set and line not in seen:
                seen.add(line)
                lines.append(line)
    except Exception as e:
        print(f"Metadaten-Auflösung fehlgeschlagen: {e}", file=sys.stderr)

random.shuffle(lines)
for line in lines[:MAX_SUGGESTIONS]:
    print(line)
')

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
