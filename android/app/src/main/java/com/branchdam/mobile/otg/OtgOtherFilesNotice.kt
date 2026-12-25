package com.branchdam.mobile.otg

import android.content.res.Resources
import com.branchdam.mobile.R

/** The notice shown to the user, or null when nothing is left out. */
fun OtgOtherFiles.notice(resources: Resources): String? = when {
    count <= 0 -> null
    extensions.isEmpty() -> resources.getQuantityString(R.plurals.otg_other_files, count, count)
    else -> resources.getQuantityString(R.plurals.otg_other_files_with_types, count, count, extensionList)
}
