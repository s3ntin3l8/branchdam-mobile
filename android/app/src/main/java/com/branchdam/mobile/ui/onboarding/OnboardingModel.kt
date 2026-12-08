package com.branchdam.mobile.ui.onboarding

/** Ordered pages of the onboarding pager. */
enum class OnboardingPage {
    WELCOME,
    SECURITY,
    ACCESS,
    AUTO_IMPORT,
    PAIR,
    ;

    val isLast: Boolean
        get() = ordinal == entries.lastIndex

    fun nextOrNull(): OnboardingPage? = entries.getOrNull(ordinal + 1)

    companion object {
        val count: Int
            get() = entries.size

        fun fromIndex(index: Int): OnboardingPage = entries[index]

        fun autoAdvanceTargetAfterAccess(): OnboardingPage =
            requireNotNull(ACCESS.nextOrNull())
    }
}

/** User-selectable automatic import choices shown during onboarding. */
enum class AutoImportChoice(val autoImportEnabled: Boolean) {
    AUTOMATIC(autoImportEnabled = true),
    ASK_EACH_TIME(autoImportEnabled = false),
}

/** Invokes [onChoice] only when a concrete [choice] has been selected. */
fun dispatchAutoImportChoice(choice: AutoImportChoice?, onChoice: (Boolean) -> Unit) {
    if (choice != null) {
        onChoice(choice.autoImportEnabled)
    }
}
