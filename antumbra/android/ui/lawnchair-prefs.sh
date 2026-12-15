#!/system/bin/sh
# Antumbra's first Lawnchair settings (UI4), written as root before
# Lawnchair first starts, in its Preferences DataStore
# (files/datastore/preferences.preferences_pb):
#   hotseat_mode "disabled": no search bar under the dock. Left as it
#     comes, it shows the logo of whichever search app is installed (run
#     83: YouTube's, the only one in the app lab).
#   enable_smartspace false: no At a Glance line at the top of the home
#     screen (run 86: "Tap to set up"); UI5 puts Welcome's Tor status
#     widget there instead.
#   enable_feed false: no feed page left of the home screen (Google's).
# The owner can turn each back on in Lawnchair's settings.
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

# A PreferenceMap (DataStore's preferences.proto): one field 1 per entry,
#   { 1: key, 2: Value { 1 (bool) | 5 (string) } }
# Every length here is under 128, so each fits in one byte.
# One byte, as an octal escape in printf's format (the point of it).
# shellcheck disable=SC2059
byte() { printf "\\$(printf %03o "$1")"; }
str_entry() { # KEY VALUE
	byte 10; byte $((2 + ${#1} + 2 + 2 + ${#2}))
	byte 10; byte ${#1}; printf %s "$1"
	byte 18; byte $((2 + ${#2})); byte 42; byte ${#2}; printf %s "$2"
}
bool_entry() { # KEY 0|1
	byte 10; byte $((2 + ${#1} + 4))
	byte 10; byte ${#1}; printf %s "$1"
	byte 18; byte 2; byte 8; byte "$2"
}
mkdir -p "$DIR" || exit 1
tmp=$FILE.antumbra
{
	str_entry hotseat_mode disabled
	bool_entry enable_smartspace 0
	bool_entry enable_feed 0
} >"$tmp" || exit 1
mv "$tmp" "$FILE" || exit 1
chown -R "$owner:$owner" "$DATA/files" &&
	chmod 700 "$DATA/files" "$DIR" &&
	chmod 600 "$FILE" || exit 1
case $label in
*:*) chcon -R "$label" "$DATA/files" || exit 1 ;;
esac
echo "lawnchair-prefs: wrote $FILE (dock search bar, At a Glance and feed off; $(stat -c %s "$FILE") bytes, owner $owner, label ${label:-unread})"
