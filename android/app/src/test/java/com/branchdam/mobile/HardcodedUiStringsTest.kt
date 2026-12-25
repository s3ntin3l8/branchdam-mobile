package com.branchdam.mobile

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Guards the string extraction: the screens below take every user-facing
 * text from res/values/strings.xml, so a new hard-coded literal in a Text,
 * a content description or a title/label argument fails here instead of
 * shipping untranslatable.
 *
 * The message sources (view models, notifications, the card import) build
 * their text outside a composable, so there every literal that reads as a
 * sentence or phrase fails, except logs and the listed non-UI literals.
 * OtgIngestManager, which JVM tests build without a Context, keeps English
 * fallbacks in `const val`s, exempt in that file only;
 * OtgIngestManagerFallbackTest pins each to its resource.
 */
class HardcodedUiStringsTest {

    private val extractedScreens = listOf(
        "ui/AuditQueueScreen.kt",
        "ui/components/ConnectionActionPrompt.kt",
        "ui/components/VideoPlayerSurface.kt",
        "ui/OtgCardAccess.kt",
        "ui/OtgImportConfirmationDialog.kt",
        "ui/gallery/GalleryScreen.kt",
        "ui/gallery/GalleryBanners.kt",
        "ui/gallery/GalleryItemCard.kt",
        "ui/gallery/GalleryFilterSheet.kt",
        "ui/gallery/GalleryDateScrubber.kt",
        "ui/gallery/GalleryDetailScreen.kt",
        "ui/lineage/LineageScreen.kt",
        "ui/navigation/NavigationItems.kt",
        "ui/navigation/NavigationSuite.kt",
        "ui/onboarding/OnboardingScreen.kt",
        "ui/qrscan/QrScanScreen.kt",
        "ui/safespace/SafeSpaceScreen.kt",
        "ui/servergallery/ServerGalleryScreen.kt",
        "ui/servergallery/ServerGalleryDetailScreen.kt",
        "ui/settings/AdvancedSettingsScreen.kt",
        "ui/settings/AppearanceSettingsScreen.kt",
        "ui/settings/ConnectionSettingsScreen.kt",
        "ui/settings/ImportSettingsScreen.kt",
        "ui/settings/SettingsScreen.kt",
        "ui/settings/SyncSettingsScreen.kt",
        "ui/sync/PendingImportsCard.kt",
        "ui/sync/SyncStatusScreen.kt",
    )

    private val messageSources = listOf(
        "ConnectionErrors.kt",
        "otg/OtgCardScanner.kt",
        "otg/OtgIngestManager.kt",
        "receiver/UsbOtgReceiver.kt",
        "service/SyncNotificationHelper.kt",
        "triage/SafeSpaceManager.kt",
        "ui/gallery/GalleryViewModel.kt",
        "ui/safespace/SafeSpaceViewModel.kt",
        "ui/settings/SettingsViewModel.kt",
    )

    /** Phrases in [messageSources] that are matched against or logged, never shown. */
    private val notShown = setOf(
        "reclaim ineligible: ",
        "local state lookup",
        "local flag set failed",
        "offloaded flag rollback failed: ${'$'}{candidate.uri}",
        """\bhttp error (\d{3})$""",
    )

    /** A log call, or a constant in [fallbackSource]: its literals are not UI text. */
    private val logCall = Regex("""\b(?:Log\.[vdiwe]|SyncLogger\.log)\(""")
    private val fallbackConstant = Regex("""\bconst val \w+ =\s*"(?:[^"\\\n]|\\.)*"""")
    private val stringLiteral = Regex(""""((?:[^"\\\n]|\\.)*)"""")

    private fun withoutLogCalls(source: String): String {
        val out = StringBuilder(source)
        for (match in logCall.findAll(source)) {
            var depth = 0
            var index = match.range.last
            while (index < source.length) {
                if (source[index] == '(') depth++
                if (source[index] == ')') depth--
                if (depth == 0) break
                index++
            }
            for (i in match.range.first..minOf(index, source.lastIndex)) {
                if (out[i] != '\n') out.setCharAt(i, ' ')
            }
        }
        return out.toString()
    }

    /** The only file whose `const val` literals a test pins to resources. */
    private val fallbackSource = "otg/OtgIngestManager.kt"

    /** The literals in [source], read from [path], that hold a word and a space. */
    private fun shownPhrases(path: String, source: String): List<String> {
        val code = source
            .replace(Regex("""(?s)/\*.*?\*/"""), "")
            .lines().joinToString("\n") { it.substringBefore("//") }
        val logless = withoutLogCalls(code)
        val checked = if (path == fallbackSource) logless.replace(fallbackConstant, "") else logless
        return stringLiteral.findAll(checked)
            .map { it.groupValues[1] }
            .filter { it !in notShown }
            .filter {
                val text = interpolation.replace(it, "").trim()
                Regex("[A-Za-z]{2}").containsMatchIn(text) && text.any(Char::isWhitespace)
            }
            .toList()
    }

    @Test
    fun messageSourcesHaveNoHardcodedUserFacingStrings() {
        val root = sourceRoot()
        val offenders = messageSources.flatMap { path ->
            val file = File(root, path)
            assertTrue("missing $file", file.isFile)
            shownPhrases(path, file.readText()).map { "$path: \"$it\"" }
        }
        assertTrue(
            "hard-coded user-facing strings (move them to strings.xml):\n" + offenders.joinToString("\n"),
            offenders.isEmpty(),
        )
    }

    @Test
    fun theMessageGuardCatchesAPhrase() {
        val other = "service/SyncNotificationHelper.kt"
        assertTrue(shownPhrases(other, """finish("Nothing was removed.")""").isNotEmpty())
        assertTrue(shownPhrases(other, """?: "Server unreachable"""").isNotEmpty())
        assertTrue(shownPhrases(other, """Log.w(TAG, "upload failed (${'$'}{e.message})")""").isEmpty())
        assertTrue(shownPhrases(other, """getString(R.string.sync_now)""").isEmpty())
        val constant = """const val COPY_FAILED = "Copy failed""""
        assertTrue(shownPhrases(fallbackSource, constant).isEmpty())
        assertTrue(shownPhrases(other, constant).isNotEmpty())
    }

    /** A string literal passed where the user will see or hear it. */
    private val literalArgument = Regex(
        """(?:\bText\(\s*|contentDescription\s*=\s*|\b(?:title|subtitle|description|label|text)\s*=\s*|NavigationItem\(|SettingsCategoryHeader\(|SettingsSubHeader\(|DetailRow\(\s*(?:label\s*=\s*)?)"((?:[^"\\]|\\.)*)"""",
    )
    private val interpolation = Regex("""\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*""")

    /**
     * True when [code] passes a literal with words in it. Interpolated
     * values are ignored ("$roleLabel • $formatBadge" only joins values),
     * and so are lowercase identifiers without spaces, which are animation
     * or semantics labels ("sync_button_content"), not text.
     */
    private fun hasUserFacingLiteral(code: String): Boolean =
        literalArgument.findAll(code).any { match ->
            val text = interpolation.replace(match.groupValues[1], "")
            Regex("[A-Za-z]{2}").containsMatchIn(text) && (text.any { it.isUpperCase() } || text.any { it.isWhitespace() })
        }

    private fun sourceRoot(): File {
        // Gradle runs unit tests from the module directory (android/app).
        val candidates = listOf("src/main/java/com/branchdam/mobile", "app/src/main/java/com/branchdam/mobile")
        return candidates.map(::File).firstOrNull { it.isDirectory }
            ?: error("source root not found from ${File(".").absolutePath}")
    }

    @Test
    fun extractedScreensHaveNoHardcodedUserFacingStrings() {
        val root = sourceRoot()
        val offenders = mutableListOf<String>()
        for (path in extractedScreens) {
            val file = File(root, path)
            assertTrue("missing $file", file.isFile)
            file.readLines().forEachIndexed { index, line ->
                val code = line.substringBefore("//")
                if (hasUserFacingLiteral(code)) {
                    offenders += "$path:${index + 1}: ${line.trim()}"
                }
            }
        }
        assertTrue(
            "hard-coded user-facing strings (move them to strings.xml):\n" + offenders.joinToString("\n"),
            offenders.isEmpty(),
        )
    }

    @Test
    fun theGuardCatchesALiteral() {
        assertTrue(hasUserFacingLiteral("""Text("Sync Now")"""))
        assertTrue(hasUserFacingLiteral("""contentDescription = "Back""""))
        assertTrue(hasUserFacingLiteral("""title = "Connection","""))
        assertTrue(hasUserFacingLiteral("""text = "Item ${'$'}{a.index} of ${'$'}{a.total}","""))
        assertTrue(!hasUserFacingLiteral("""Text(stringResource(R.string.sync_now))"""))
        assertTrue(!hasUserFacingLiteral("""label = "sync_button_content""""))
        assertTrue(!hasUserFacingLiteral("""text = "${'$'}roleLabel • ${'$'}formatBadge","""))
    }
}
