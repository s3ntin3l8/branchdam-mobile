package com.branchdam.mobile

import org.junit.Assert.assertEquals
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/** Neither cloud backup nor device-to-device transfer may take any app data. */
class DataExtractionRulesTest {

    private fun parse(rel: String): Element {
        // Gradle runs unit tests from the module directory (android/app).
        val file = listOf(File(rel), File("app/$rel"), File("android/app/$rel")).first { it.exists() }
        return DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).documentElement
    }

    private fun Element.children(tag: String): List<Element> {
        val nodes = getElementsByTagName(tag)
        return (0 until nodes.length).map { nodes.item(it) as Element }
    }

    @Test
    fun manifestUsesTheRules() {
        val application = parse("src/main/AndroidManifest.xml").children("application").single()
        assertEquals("@xml/data_extraction_rules", application.getAttribute("android:dataExtractionRules"))
        assertEquals("false", application.getAttribute("android:allowBackup"))
    }

    @Test
    fun everyDomainIsExcludedFromBothPaths() {
        val root = parse("src/main/res/xml/data_extraction_rules.xml")
        val domains = setOf(
            "root", "file", "database", "sharedpref", "external",
            "device_root", "device_file", "device_database", "device_sharedpref",
        )
        for (section in listOf("cloud-backup", "device-transfer")) {
            val rules = root.children(section).single()
            assertEquals(section, emptyList<Element>(), rules.children("include"))
            val excluded = rules.children("exclude").filter { it.getAttribute("path") == "." }
            assertEquals(section, domains, excluded.map { it.getAttribute("domain") }.toSet())
        }
    }
}
