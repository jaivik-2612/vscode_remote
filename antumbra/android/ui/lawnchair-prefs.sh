#!/system/bin/sh
# Antumbra's first Lawnchair settings (UI4), written as root before
# Lawnchair first starts. The owner can change each one back in
# Lawnchair's settings.
#
# In its Preferences DataStore (files/datastore/preferences.preferences_pb):
#   hotseat_mode "disabled": no search bar under the dock. Left as it
#     comes, it shows the logo of whichever search app is installed (run
#     83: YouTube's, the only one in the app lab).
#   enable_smartspace false: no At a Glance line at the top of the home
#     screen (run 86: "Tap to set up"); UI5 puts Welcome's Tor status
#     widget there instead.
#   enable_feed false: no feed page left of the home screen (Google's).
#   drawer_columns 5: the app drawer in 5 columns, as OxygenOS has it.
#   search_algorithm "appSearch": the drawer's search finds installed apps
#     on the device only, never web suggestions from a search provider.
# In its SharedPreferences (shared_prefs/com.android.launcher3.prefs.xml,
# Launcher3's file, where Lawnchair keeps its grid and icon settings):
#   pref_workspaceColumns and pref_hotseatColumns 5: the home screen and
#     the dock in 5 columns.
#   themed_icons and drawer_themed_icons true, with Lawnicons
#     (pref_themedIconPackPackage) as the themed icon pack: monochrome
#     icons in the system palette (UI2's), on the home screen and in the
#     drawer.
#   pref_searchResultStartPageSuggestion false: no suggestions under the
#     drawer's empty search bar either.
#
# Only a first start is changed: a file that exists is Lawnchair's, and
# the owner's own choices in it are never overwritten.
#
# Usage: lawnchair-prefs.sh [PACKAGE [USER]]
#   PACKAGE default app.lawnchair; USER the Android user number, default 0
#   (each session's throwaway user has its own copy of the app's data).
# Prints one line saying what it did; exits 0 when both files are in place.
# The line has " wrote " in it only when a file was written, that is, when
# Lawnchair has not yet started for that user (the module then makes it
# that user's home app; lib/antumbra.sh, "The launcher").
set -u
PKG=${1:-app.lawnchair}
U=${2:-0}
case $U in '' | *[!0-9]*)
	echo "lawnchair-prefs: bad user '$U'"
	exit 2
	;;
esac
ICONS=app.lawnchair.lawnicons
# ANTUMBRA_APP_DATA is for the tests only.
DATA=${ANTUMBRA_APP_DATA:-/data/user/$U}/$PKG
STORE=$DATA/files/datastore/preferences.preferences_pb
SHARED=$DATA/shared_prefs/com.android.launcher3.prefs.xml

if [ ! -d "$DATA" ]; then
	echo "lawnchair-prefs: $PKG is not installed for user $U"
	exit 1
fi
owner=$(stat -c %u "$DATA") || exit 1
label=$(stat -c %C "$DATA" 2>/dev/null)

# One byte, as an octal escape in printf's format (the point of it).
# shellcheck disable=SC2059
byte() { printf "\\$(printf %03o "$1")"; }
# A PreferenceMap (DataStore's preferences.proto): one field 1 per entry,
#   { 1: key, 2: Value { 1 (bool) | 3 (int32) | 5 (string) } }
# Every length and number here is under 128, so each fits in one byte.
str_entry() { # KEY VALUE
	byte 10; byte $((2 + ${#1} + 2 + 2 + ${#2}))
	byte 10; byte ${#1}; printf %s "$1"
	byte 18; byte $((2 + ${#2})); byte 42; byte ${#2}; printf %s "$2"
}
num_entry() { # KEY FIELD VALUE: bool (field 1) or int32 (field 3), 0 to 127
	byte 10; byte $((2 + ${#1} + 4))
	byte 10; byte ${#1}; printf %s "$1"
	byte 18; byte 2; byte $(($2 * 8)); byte "$3"
}
store() {
	str_entry hotseat_mode disabled
	num_entry enable_smartspace 1 0
	num_entry enable_feed 1 0
	num_entry drawer_columns 3 5
	str_entry search_algorithm appSearch
}
shared() {
	cat <<EOF
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <int name="pref_workspaceColumns" value="5" />
    <int name="pref_hotseatColumns" value="5" />
    <boolean name="themed_icons" value="true" />
    <boolean name="drawer_themed_icons" value="true" />
    <string name="pref_themedIconPackPackage">$ICONS</string>
    <boolean name="pref_searchResultStartPageSuggestion" value="false" />
</map>
EOF
}

# place FILE DIRMODE FILEMODE WRITER: FILE from WRITER, unless it exists.
# The folder under the app's (files, shared_prefs) is made 771, as
# Android makes them; FILE's own folder DIRMODE.
said='' stopped=''
place() {
	if [ -e "$1" ]; then
		said="$said ${1#"$DATA"/} already exists, left as it is;"
		return 0
	fi
	[ -n "$stopped" ] || { am force-stop --user "$U" "$PKG" 2>/dev/null; stopped=1; }
	dir=${1%/*}
	rel=${dir#"$DATA"/}
	top=$DATA/${rel%%/*}
	mkdir -p "$dir" && "$4" >"$1.antumbra" && mv "$1.antumbra" "$1" || return 1
	chown -R "$owner:$owner" "$top" && chmod 771 "$top" &&
		chmod "$2" "$dir" && chmod "$3" "$1" || return 1
	case $label in
	*:*) chcon -R "$label" "$top" || return 1 ;;
	esac
	said="$said wrote ${1#"$DATA"/} ($(stat -c %s "$1") bytes);"
}
place "$STORE" 700 600 store || { echo "lawnchair-prefs: could not write $STORE"; exit 1; }
place "$SHARED" 771 660 shared || { echo "lawnchair-prefs: could not write $SHARED"; exit 1; }
what=''
[ -z "$stopped" ] || what=": dock search bar, At a Glance and feed off; 5 columns; Lawnicons themed icons; drawer search on the device only"
echo "lawnchair-prefs:${said%;} (owner $owner, label ${label:-unread})$what"
