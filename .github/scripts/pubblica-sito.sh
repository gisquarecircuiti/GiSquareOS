#!/usr/bin/env bash
# Prepara la cartella pub/ per ripubblicare SOLO la pagina web di GiSquare OS.
#
# Le pagine GitHub del progetto contengono anche l'archivio firmato degli aggiornamenti
# (apt/), che i computer con GiSquare OS controllano. Ogni pubblicazione sostituisce
# TUTTO il contenuto delle pagine: per non perdere l'archivio, questo script lo scarica
# dal sito online, lo controlla (firma, impronte, file mancanti) e lo rimette in pub/
# identico, insieme alla pagina nuova (cartella sito/). Al minimo dubbio si ferma con
# un errore e non si pubblica nulla.
#
# Variabili: CONSENTI_SENZA_ARCHIVIO=1 (solo se l'archivio non è mai stato pubblicato).
# Solo per le prove: BASE_URL, OUT_DIR, SITO_DIR, CHIAVE_REPO
set -euo pipefail

BASE="${BASE_URL:-https://gisquarecircuiti.github.io/GiSquareOS}"
BASE="${BASE%/}"
OUT="${OUT_DIR:-pub}"
SITO="${SITO_DIR:-sito}"
CHIAVE_REPO="${CHIAVE_REPO:-chiave-aggiornamenti.asc}"
DIST="apt/dists/trixie"
PKG="main/binary-amd64/Packages"

fail() { echo "::error::$*"; exit 1; }
warn() { echo "::warning::$*"; }

[ -f "$SITO/index.html" ] || fail "Manca $SITO/index.html: niente da pubblicare."
[ ! -e "$SITO/apt" ] || fail "La cartella $SITO/ contiene apt/: coprirebbe l'archivio degli aggiornamenti."
[ ! -e "$SITO/chiave-aggiornamenti.asc" ] || fail "La cartella $SITO/ contiene chiave-aggiornamenti.asc: va solo alla radice del repository."

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
LIVE="$WORK/live"; mkdir -p "$LIVE"

# scarica un file; stampa il codice HTTP (000 = errore di rete)
scarica() { # url destinazione
  mkdir -p "$(dirname "$2")"
  local codice
  codice=$(curl -sSL --retry 4 --retry-delay 3 --retry-all-errors -o "$2" -w '%{http_code}' "$1" 2>/dev/null) || codice=000
  case "$codice" in [1-5][0-9][0-9]) echo "$codice";; *) echo 000;; esac
}

echo "== 1. L'archivio degli aggiornamenti è online? ($BASE)"
c1=$(scarica "$BASE/$DIST/InRelease" "$LIVE/$DIST/InRelease")
c2=$(scarica "$BASE/$DIST/Release" "$LIVE/$DIST/Release")
HA_APT=1
if [ "$c1" = 404 ] && [ "$c2" = 404 ]; then
  HA_APT=0
  [ "${CONSENTI_SENZA_ARCHIVIO:-0}" = 1 ] || fail "Online non trovo nessun archivio di aggiornamenti (404). Se è davvero così (non è mai stato pubblicato), rilancia spuntando «senza_archivio»; altrimenti non pubblico per non perderlo."
  [ "$(scarica "$BASE/" "$WORK/radice.html")" = 200 ] || fail "Neanche la pagina $BASE/ risponde: non pubblico."
  warn "Nessun archivio di aggiornamenti online (404), come hai confermato: pubblico solo la pagina web."
elif [ "$c1" != 200 ] || [ "$c2" != 200 ]; then
  fail "Non riesco a leggere l'archivio online (InRelease: $c1, Release: $c2). Non pubblico per non perderlo: riprova più tardi."
fi

if [ "$HA_APT" = 1 ]; then
  echo "== 2. Scarico l'archivio e la chiave"
  for f in "$DIST/Release.gpg" "$DIST/$PKG"; do
    c=$(scarica "$BASE/$f" "$LIVE/$f"); [ "$c" = 200 ] || fail "Manca $f online (HTTP $c)."
  done
  c=$(scarica "$BASE/$DIST/$PKG.gz" "$LIVE/$DIST/$PKG.gz")
  [ "$c" = 200 ] || { warn "Packages.gz non c'è online (HTTP $c): lo lascio fuori."; rm -f "$LIVE/$DIST/$PKG.gz"; }
  c=$(scarica "$BASE/chiave-aggiornamenti.asc" "$LIVE/chiave-aggiornamenti.asc"); [ "$c" = 200 ] || fail "Manca chiave-aggiornamenti.asc online (HTTP $c)."

  echo "== 3. Controllo la firma dell'archivio"
  export GNUPGHOME="$WORK/gnupg"; mkdir -m 700 "$GNUPGHOME"
  gpg --batch --quiet --import "$LIVE/chiave-aggiornamenti.asc" 2>/dev/null || fail "La chiave pubblica online non è valida."
  gpg --batch --verify "$LIVE/$DIST/InRelease" 2>/dev/null || fail "La firma di InRelease online NON è valida."
  gpg --batch --verify "$LIVE/$DIST/Release.gpg" "$LIVE/$DIST/Release" 2>/dev/null || fail "La firma di Release online NON è valida."
  if [ -f "$CHIAVE_REPO" ]; then
    A=$(gpg --batch --with-colons --show-keys "$CHIAVE_REPO" | awk -F: '/^fpr/{print $10; exit}')
    B=$(gpg --batch --with-colons --show-keys "$LIVE/chiave-aggiornamenti.asc" | awk -F: '/^fpr/{print $10; exit}')
    [ "$A" = "$B" ] || fail "La chiave nel repository ($A) è diversa da quella online ($B): fermo tutto."
  fi

  echo "== 4. Controllo le impronte di Packages"
  # nel file Release (firmato) ci sono le impronte SHA256 dei file Packages
  rilascia() { awk -v f="$1" '/^SHA256:/{s=1;next} /^[A-Za-z]/{s=0} s&&$3==f{print $1}' "$LIVE/$DIST/Release"; }
  for f in "$PKG" "$PKG.gz"; do
    [ -f "$LIVE/$DIST/$f" ] || continue
    atteso=$(rilascia "$f"); [ -n "$atteso" ] || fail "Release non elenca $f."
    reale=$(sha256sum "$LIVE/$DIST/$f" | cut -d' ' -f1)
    [ "$atteso" = "$reale" ] || fail "$f non corrisponde a Release (atteso $atteso, trovato $reale)."
  done

  echo "== 5. Scarico e controllo ogni pacchetto elencato"
  N=0
  while read -r nome hash; do
    case "$nome" in apt/*|/*|*..*) fail "Percorso sospetto in Packages: $nome";; esac
    c=$(scarica "$BASE/apt/$nome" "$LIVE/apt/$nome"); [ "$c" = 200 ] || fail "Pacchetto $nome non scaricabile (HTTP $c)."
    [ "$(sha256sum "$LIVE/apt/$nome" | cut -d' ' -f1)" = "$hash" ] || fail "Il pacchetto $nome non corrisponde alla sua impronta."
    N=$((N+1))
  done < <(awk 'function fine(){ if (f!="" || h!="") { print f, h } f=""; h="" } /^$/{fine(); next} /^Filename:/{f=$2} /^SHA256:/{h=$2} END{fine()}' "$LIVE/$DIST/$PKG")
  [ "$N" -ge 1 ] || fail "Packages non elenca nessun pacchetto."
  echo "   $N pacchetto/i verificato/i"
fi

echo "== 6. Assemblo $OUT/"
rm -rf "$OUT"; mkdir -p "$OUT"
cp -a "$SITO"/. "$OUT"/
if [ "$HA_APT" = 1 ]; then
  mkdir -p "$OUT/apt"
  cp -a "$LIVE/apt/." "$OUT/apt/"
  cp -a "$LIVE/chiave-aggiornamenti.asc" "$OUT/chiave-aggiornamenti.asc"

  echo "== 7. Controllo finale: l'archivio in $OUT/ è identico a quello online"
  ( cd "$LIVE" && find apt chiave-aggiornamenti.asc -type f | sort | xargs sha256sum ) > "$WORK/prima.txt"
  ( cd "$OUT"  && find apt chiave-aggiornamenti.asc -type f | sort | xargs sha256sum ) > "$WORK/dopo.txt"
  diff -u "$WORK/prima.txt" "$WORK/dopo.txt" || fail "L'archivio preparato è diverso da quello online."
  # la firma deve valere ancora sulla copia che pubblico
  gpg --batch --verify "$OUT/$DIST/InRelease" 2>/dev/null || fail "Firma non valida sulla copia da pubblicare."
fi
[ -f "$OUT/index.html" ] || fail "Manca index.html in $OUT/."

echo "== Pronto. Contenuto da pubblicare:"
( cd "$OUT" && find . -type f | sort | sed 's/^\.\///' )
