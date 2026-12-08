package com.branchdam.mobile

import com.branchdam.mobile.ui.onboarding.AutoImportChoice
import com.branchdam.mobile.ui.onboarding.OnboardingPage
import com.branchdam.mobile.ui.onboarding.dispatchAutoImportChoice
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

/** Page ordering and auto-import choice mapping for onboarding. */
class OnboardingModelTest {

    @Test
    fun hasFivePagesWithAutoImportBetweenAccessAndPairing() {
        assertEquals(5, OnboardingPage.count)
        assertEquals(
            listOf(
                OnboardingPage.WELCOME,
                OnboardingPage.SECURITY,
                OnboardingPage.ACCESS,
                OnboardingPage.AUTO_IMPORT,
                OnboardingPage.PAIR,
            ),
            OnboardingPage.entries,
        )
        assertEquals(OnboardingPage.AUTO_IMPORT, OnboardingPage.ACCESS.nextOrNull())
        assertEquals(OnboardingPage.PAIR, OnboardingPage.AUTO_IMPORT.nextOrNull())
    }

    @Test
    fun pairingIsLastAndHasNoNextPage() {
        assertEquals(OnboardingPage.PAIR, OnboardingPage.entries.last())
        assertNull(OnboardingPage.PAIR.nextOrNull())
        for (page in OnboardingPage.entries.filter { it != OnboardingPage.PAIR }) {
            assertNotNull("$page should have a next page", page.nextOrNull())
        }
    }

    @Test
    fun autoAdvanceAfterAccessTargetsAutoImportQuestion() {
        assertEquals(OnboardingPage.AUTO_IMPORT, OnboardingPage.autoAdvanceTargetAfterAccess())
    }

    @Test
    fun autoImportChoicesMapToExpectedBooleans() {
        val automaticValues = mutableListOf<Boolean>()
        dispatchAutoImportChoice(AutoImportChoice.AUTOMATIC) { automaticValues += it }
        assertEquals(listOf(true), automaticValues)

        val askValues = mutableListOf<Boolean>()
        dispatchAutoImportChoice(AutoImportChoice.ASK_EACH_TIME) { askValues += it }
        assertEquals(listOf(false), askValues)
    }

    @Test
    fun noChoiceInvokesNoCallback() {
        var called = false
        dispatchAutoImportChoice(null) { called = true }
        assertFalse(called)
    }
}
