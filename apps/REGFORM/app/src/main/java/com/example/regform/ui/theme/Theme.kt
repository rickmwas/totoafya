package com.example.regform.ui.theme

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.platform.LocalContext

// We enforce the Premium Dark Theme across the board to maintain the strict art direction requested.
private val PremiumDarkScheme = darkColorScheme(
    primary = AccentBlue,
    onPrimary = TextPrimary,
    primaryContainer = AccentBlueGlow,
    onPrimaryContainer = TextPrimary,
    secondary = AccentBlueLight,
    onSecondary = TextPrimary,
    background = PremiumBackground,
    onBackground = TextPrimary,
    surface = PremiumSurface,
    onSurface = TextPrimary,
    surfaceVariant = PremiumSurfaceRaised,
    onSurfaceVariant = TextSecondary,
    outline = PremiumBorder,
    outlineVariant = PremiumBorderHover,
    error = ErrorRed
)

@Composable
fun REGFORMTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    dynamicColor: Boolean = false, // Disabled to guarantee the premium bespoke palette
    content: @Composable () -> Unit
) {
    MaterialTheme(
        colorScheme = PremiumDarkScheme,
        typography = Typography, // Assume Typography is clean SansSerif
        content = content
    )
}
