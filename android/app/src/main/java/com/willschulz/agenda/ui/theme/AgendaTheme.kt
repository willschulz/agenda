package com.willschulz.agenda.ui.theme

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color

/** Agenda's palette, the same values as the iPhone (AgendaPalette) and the web board. */
@Immutable
data class AgendaPalette(
    val background: Color,
    val elevated: Color,
    val row: Color,
    val border: Color,
    val softBorder: Color,
    val text: Color,
    val muted: Color,
    val faint: Color,
    val accent: Color,
    val blocker: Color,
    val inProgress: Color,
    val flagged: Color,
    val running: Color,
    val review: Color,
    val hover: Color,
    val accentSoft: Color,
    val green: Color,
    val inProgressBackground: Color,
    val flaggedBackground: Color,
    val reviewBackground: Color,
    val reviewBar: Color,
    val blockerBackground: Color,
    val runningBackground: Color,
    val touchedBackground: Color,
    val touchedDot: Color,
) {
    companion object {
        val Light = AgendaPalette(
            background = Color(0xFFFBF9F4), elevated = Color(0xFFFFFFFF), row = Color(0xFFFAFAF7),
            border = Color(0xFFE3DFD5), softBorder = Color(0xFFEDE9DF), text = Color(0xFF1C1B18),
            muted = Color(0xFF6B6964), faint = Color(0xFF9B988F), accent = Color(0xFF8A3324),
            blocker = Color(0xFFC0473A), inProgress = Color(0xFF7C4DAA), flagged = Color(0xFFC25A00),
            running = Color(0xFF0A9999), review = Color(0xFFA07800), hover = Color(0xFFF1EEE5),
            accentSoft = Color(0xFFF5E7E3), green = Color(0xFF4A8A3A),
            inProgressBackground = Color(0xFFF4EEFA), flaggedBackground = Color(0xFFFFF4EC),
            reviewBackground = Color(0xFFFDF6E0), reviewBar = Color(0xFFC09400),
            blockerBackground = Color(0xFFFFF3EF), runningBackground = Color(0xFFE8F8F8),
            touchedBackground = Color(0xFFF0F0F0), touchedDot = Color(0xFF6B6964),
        )
        val Dark = AgendaPalette(
            background = Color(0xFF161614), elevated = Color(0xFF1F1E1B), row = Color(0xFF1A1916),
            border = Color(0xFF34322D), softBorder = Color(0xFF2A2925), text = Color(0xFFE9E6DD),
            muted = Color(0xFFA09C92), faint = Color(0xFF6B6862), accent = Color(0xFFD99A8B),
            blocker = Color(0xFFD4604F), inProgress = Color(0xFFB88DE0), flagged = Color(0xFFE07830),
            running = Color(0xFF3BBFBF), review = Color(0xFFD4A020), hover = Color(0xFF292723),
            accentSoft = Color(0xFF3A2622), green = Color(0xFF7CB96A),
            inProgressBackground = Color(0xFF2A1B38), flaggedBackground = Color(0xFF2E1A0A),
            reviewBackground = Color(0xFF2A2008), reviewBar = Color(0xFFC49020),
            blockerBackground = Color(0xFF2E1C19), runningBackground = Color(0xFF0D2424),
            touchedBackground = Color(0xFF161513), touchedDot = Color(0xFF6B6862),
        )
    }
}

val LocalAgendaPalette = staticCompositionLocalOf { AgendaPalette.Light }

/** Material 3 with Agenda's own colours (no dynamic colour: the board looks the same everywhere). */
@Composable
fun AgendaTheme(dark: Boolean, content: @Composable () -> Unit) {
    val p = if (dark) AgendaPalette.Dark else AgendaPalette.Light
    val scheme = if (dark) {
        darkColorScheme(
            primary = p.accent, onPrimary = Color(0xFF1C1B18), primaryContainer = p.accentSoft,
            onPrimaryContainer = p.text, secondary = p.muted, onSecondary = p.background,
            secondaryContainer = p.hover, onSecondaryContainer = p.text, tertiary = p.inProgress,
            background = p.background, onBackground = p.text, surface = p.background, onSurface = p.text,
            surfaceVariant = p.hover, onSurfaceVariant = p.muted, surfaceContainerLowest = p.background,
            surfaceContainerLow = p.row, surfaceContainer = p.elevated, surfaceContainerHigh = p.elevated,
            surfaceContainerHighest = p.hover, outline = p.border, outlineVariant = p.softBorder,
            error = p.blocker, onError = Color.White, inverseSurface = p.text, inverseOnSurface = p.background,
        )
    } else {
        lightColorScheme(
            primary = p.accent, onPrimary = Color.White, primaryContainer = p.accentSoft,
            onPrimaryContainer = p.text, secondary = p.muted, onSecondary = Color.White,
            secondaryContainer = p.hover, onSecondaryContainer = p.text, tertiary = p.inProgress,
            background = p.background, onBackground = p.text, surface = p.background, onSurface = p.text,
            surfaceVariant = p.hover, onSurfaceVariant = p.muted, surfaceContainerLowest = Color.White,
            surfaceContainerLow = p.row, surfaceContainer = p.elevated, surfaceContainerHigh = p.elevated,
            surfaceContainerHighest = p.hover, outline = p.border, outlineVariant = p.softBorder,
            error = p.blocker, onError = Color.White, inverseSurface = p.text, inverseOnSurface = p.background,
        )
    }
    CompositionLocalProvider(LocalAgendaPalette provides p) {
        MaterialTheme(colorScheme = scheme, content = content)
    }
}

object Agenda {
    val palette: AgendaPalette @Composable get() = LocalAgendaPalette.current
}
