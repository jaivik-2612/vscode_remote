#!/system/bin/sh
# Antumbra's first Lawnchair settings (UI4), written as root before
# Lawnchair first starts: the search bar under the dock is turned off.
#
# Left as it comes, that bar shows the logo of whichever search app is
# installed (run 83: YouTube's, the only one in the app lab). Lawnchair
# keeps the choice as "hotseat_mode" in its Preferences DataStore
# (files/datastore/preferences.preferences_pb), one of "lawnchair",
# "google_search" or "disabled". The owner can turn the bar back on in
# Lawnchair's settings (Dock, Search bar).
#
# Only a first start is changed: once the file exists it is Lawnchair's,
# and the owner's own choices are never overwritten.
#
# Usage: lawnchair-prefs.sh [PACKAGE]   (default app.lawnchair)
# Prints one line saying what it did; exits 0 when the file is in place.
set -u
PKG=${1:-app.lawnchair}
# ANTUMBRA_APP_DATA is for the tests only.
DATA=${ANTUMBRA_APP_DATA:-/data/data}/$PKG
DIR=$DATA/files/datastore
FILE=$DIR/preferences.preferences_pb

if [ ! -d "$DATA" ]; then
	echo "lawnchair-prefs: $PKG is not installed"
	exit 1
fi
if [ -e "$FILE" ]; then
	echo "lawnchair-prefs: $FILE already exists; left as it is"
	exit 0
fi
owner=$(stat -c %u "$DATA") || exit 1
label=$(stat -c %C "$DATA" 2>/dev/null)
am force-stop "$PKG" 2>/dev/null

# A PreferenceMap (DataStore's preferences.proto) with one entry:
#   1: { 1: "hotseat_mode", 2: Value { 5 (string): "disabled" } }
# 0x0a 26 | 0x0a 12 "hotseat_mode" | 0x12 10 | 0x2a 8 "disabled"
mkdir -p "$DIR" || exit 1
tmp=$FILE.antumbra
printf '\012\032\012\014hotseat_mode\022\012\052\010disabled' >"$tmp" || exit 1
mv "$tmp" "$FILE" || exit 1
chown -R "$owner:$owner" "$DATA/files" &&
	chmod 700 "$DATA/files" "$DIR" &&
	chmod 600 "$FILE" || exit 1
case $label in
*:*) chcon -R "$label" "$DATA/files" || exit 1 ;;
esac
echo "lawnchair-prefs: wrote $FILE (dock search bar off; $(stat -c %s "$FILE") bytes, owner $owner, label ${label:-unread})"
