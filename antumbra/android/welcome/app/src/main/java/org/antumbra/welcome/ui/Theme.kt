// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext

/*
 * The look: UI1's Material You colour (D14 first decided A), with UI3's
 * OxygenOS-style pages on top (D14 changed to B; see [pageColor]).
 *
 * Colour is Material You's: the dynamic scheme Android derives from the
 * wallpaper of the user Welcome runs in (each session's throwaway user, so
 * nothing is written to any settings), light or dark as the system is set.
 * Where Android offers no dynamic colour, the fallback schemes below are
 * used, both generated from the one seed colour [SEED].
 *
 * Text uses the system font through Material 3's default typography: no
 * font is bundled.
 */

/**
 * The fallback schemes' seed: Antumbra's purple. To change it, generate the
 * Material 3 "tonal spot" scheme (2021 spec, contrast 0) of the new seed,
 * light and dark, with material-color-utilities or a faithful port of it,
 * offline, and replace the values of [AntumbraLight] and [AntumbraDark];
 * keep res/values{,-night}/colors.xml's surface in step (the window behind
 * the first frame). Only the resulting values are kept in the app.
 */
const val SEED: Long = 0xFF4D2C9E

/**
 * The dark fallback: the tonal-spot dark scheme of [SEED], generated once,
 * offline, with material-color-utilities 0.3.0 (Apache-2.0). They are the
 * values of the archived theme (antumbra/config/rootfs/usr/share/antumbra/
 * theme/shell.css), completed with the roles that file did not need.
 */
val AntumbraDark = darkColorScheme(
    primary = Color(0xFFCEBDFE),
    onPrimary = Color(0xFF35275D),
    primaryContainer = Color(0xFF4C3E76),
    onPrimaryContainer = Color(0xFFE8DDFF),
    inversePrimary = Color(0xFF64558F),
    secondary = Color(0xFFCBC3DC),
    onSecondary = Color(0xFF332D41),
    secondaryContainer = Color(0xFF494458),
    onSecondaryContainer = Color(0xFFE8DEF8),
    tertiary = Color(0xFFEFB8C9),
    onTertiary = Color(0xFF492532),
    tertiaryContainer = Color(0xFF633B49),
    onTertiaryContainer = Color(0xFFFFD9E3),
    background = Color(0xFF141218),
    onBackground = Color(0xFFE6E1E9),
    surface = Color(0xFF141218),
    onSurface = Color(0xFFE6E1E9),
    surfaceVariant = Color(0xFF48454E),
    onSurfaceVariant = Color(0xFFCAC4CF),
    surfaceTint = Color(0xFFCEBDFE),
    inverseSurface = Color(0xFFE6E1E9),
    inverseOnSurface = Color(0xFF322F35),
    error = Color(0xFFFFB4AB),
    onError = Color(0xFF690005),
    errorContainer = Color(0xFF93000A),
    onErrorContainer = Color(0xFFFFDAD6),
    outline = Color(0xFF948F99),
    outlineVariant = Color(0xFF48454E),
    scrim = Color(0xFF000000),
    surfaceBright = Color(0xFF3B383E),
    surfaceDim = Color(0xFF141218),
    surfaceContainerLowest = Color(0xFF0F0D13),
    surfaceContainerLow = Color(0xFF1C1B20),
    surfaceContainer = Color(0xFF211F24),
    surfaceContainerHigh = Color(0xFF2B292F),
    surfaceContainerHighest = Color(0xFF36343A),
)

/**
 * The light fallback: the tonal-spot light scheme of [SEED] (2021 spec,
 * the spec of [AntumbraDark]), generated the same way, offline (the same
 * generator reproduces [AntumbraDark] value for value).
 */
val AntumbraLight = lightColorScheme(
    primary = Color(0xFF64558F),
    onPrimary = Color(0xFFFFFFFF),
    primaryContainer = Color(0xFFE8DDFF),
    onPrimaryContainer = Color(0xFF4C3E76),
    inversePrimary = Color(0xFFCEBDFE),
    secondary = Color(0xFF615B71),
    onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = Color(0xFFE8DEF8),
    onSecondaryContainer = Color(0xFF494458),
    tertiary = Color(0xFF7D5260),
    onTertiary = Color(0xFFFFFFFF),
    tertiaryContainer = Color(0xFFFFD9E3),
    onTertiaryContainer = Color(0xFF633B49),
    background = Color(0xFFFDF7FF),
    onBackground = Color(0xFF1C1B20),
    surface = Color(0xFFFDF7FF),
    onSurface = Color(0xFF1C1B20),
    surfaceVariant = Color(0xFFE6E0EC),
    onSurfaceVariant = Color(0xFF48454E),
    surfaceTint = Color(0xFF64558F),
    inverseSurface = Color(0xFF322F35),
    inverseOnSurface = Color(0xFFF5EFF7),
    error = Color(0xFFBA1A1A),
    onError = Color(0xFFFFFFFF),
    errorContainer = Color(0xFFFFDAD6),
    onErrorContainer = Color(0xFF93000A),
    outline = Color(0xFF79757F),
    outlineVariant = Color(0xFFCAC4CF),
    scrim = Color(0xFF000000),
    surfaceBright = Color(0xFFFDF7FF),
    surfaceDim = Color(0xFFDED8E0),
    surfaceContainerLowest = Color(0xFFFFFFFF),
    surfaceContainerLow = Color(0xFFF8F2FA),
    surfaceContainer = Color(0xFFF2ECF4),
    surfaceContainerHigh = Color(0xFFECE6EE),
    surfaceContainerHighest = Color(0xFFE6E1E9),
)

/**
 * The scheme for this composition: Material You's dynamic colour where
 * Android offers it (API 31 and later; Welcome's minSdk is 34), else the
 * fallback of [SEED]; light or dark as the system is set.
 */
@Composable
fun antumbraColorScheme(dark: Boolean = isSystemInDarkTheme()): ColorScheme {
    val context = LocalContext.current
    return remember(context, dark) {
        runCatching { if (dark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context) }
            .getOrElse { if (dark) AntumbraDark else AntumbraLight }
    }
}

/*
 * UI3, the OxygenOS-style look (D14 changed to B on 2026-12-11: the newer
 * OxygenOS look, from open parts, in Antumbra's own colours). Settings-style
 * pages: in light, white cards on a page one tone darker; in dark, a page
 * close to black with the cards lifted one tone. Both come from the scheme
 * in use (dynamic or the seed's), so the colours stay Antumbra's.
 */

/** The page behind the cards and under the bars. */
@Composable
fun pageColor(dark: Boolean = isSystemInDarkTheme()): Color =
    if (dark) MaterialTheme.colorScheme.surfaceContainerLowest else MaterialTheme.colorScheme.surfaceContainer

/** A card or a group of rows on [pageColor]. */
@Composable
fun cardColor(dark: Boolean = isSystemInDarkTheme()): Color =
    if (dark) MaterialTheme.colorScheme.surfaceContainer else MaterialTheme.colorScheme.surfaceContainerLowest

@Composable
fun AntumbraTheme(content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = antumbraColorScheme(), content = content)
}
