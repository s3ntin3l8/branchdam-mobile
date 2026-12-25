package com.branchdam.mobile.otg

import android.content.Context

/**
 * What survives of a running import: enough to tell the user how far it
 * got if it never finishes.
 */
data class OtgImportSession(
    val id: String,
    val total: Int,
    val done: Int = 0,
    val failed: Int = 0,
) {
    fun interrupted() = OtgState.Interrupted(importedCount = done, totalFiles = total, failedCount = failed)
}

/**
 * Persistence for the import in progress, and for the folder grant taken
 * for it. A session still stored when the process starts was interrupted.
 */
interface OtgSessionStore {
    fun load(): OtgImportSession?
    fun save(session: OtgImportSession)
    fun clear()

    /** The tree URI this app persisted a read grant for, or null. */
    var grantUri: String?
}

/** Store for a manager built without a Context (JVM tests). */
class InMemoryOtgSessionStore : OtgSessionStore {
    private var session: OtgImportSession? = null
    override var grantUri: String? = null

    override fun load() = session
    override fun save(session: OtgImportSession) {
        this.session = session
    }
    override fun clear() {
        session = null
    }
}

class PrefsOtgSessionStore(context: Context) : OtgSessionStore {
    private val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    override fun load(): OtgImportSession? {
        val id = prefs.getString(KEY_ID, null) ?: return null
        return OtgImportSession(
            id = id,
            total = prefs.getInt(KEY_TOTAL, 0),
            done = prefs.getInt(KEY_DONE, 0),
            failed = prefs.getInt(KEY_FAILED, 0),
        )
    }

    // commit(), not apply(): the record is only useful if it is on disk
    // when the process is killed.
    override fun save(session: OtgImportSession) {
        prefs.edit()
            .putString(KEY_ID, session.id)
            .putInt(KEY_TOTAL, session.total)
            .putInt(KEY_DONE, session.done)
            .putInt(KEY_FAILED, session.failed)
            .commit()
    }

    override fun clear() {
        prefs.edit().remove(KEY_ID).remove(KEY_TOTAL).remove(KEY_DONE).remove(KEY_FAILED).commit()
    }

    override var grantUri: String?
        get() = prefs.getString(KEY_GRANT, null)
        set(value) {
            prefs.edit().putString(KEY_GRANT, value).commit()
        }

    private companion object {
        const val PREFS_NAME = "branchdam_otg_import"
        const val KEY_ID = "id"
        const val KEY_TOTAL = "total"
        const val KEY_DONE = "done"
        const val KEY_FAILED = "failed"
        const val KEY_GRANT = "grant_uri"
    }
}
