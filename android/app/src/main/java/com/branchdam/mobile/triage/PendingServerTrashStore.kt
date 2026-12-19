package com.branchdam.mobile.triage

import android.content.SharedPreferences
import com.branchdam.mobile.BranchDamKeys

/** One photo deleted in another app that waits for "Also trash on server?". */
data class PendingServerTrash(val contentUri: String, val displayName: String)

/**
 * Photos deleted in the system gallery while the pairing's `deleteDefault`
 * is `ask`: [TrashSyncObserver] records them here instead of enqueueing a
 * delete event, and the gallery banner enqueues them with the user's scope.
 *
 * Persisted in SharedPreferences as one line per item (`uri<TAB>name`) so a
 * process restart keeps the question. It reads the preferences on every call
 * rather than caching, because the trash observer and the gallery's ViewModel
 * each hold their own instance; calls are serialized on a process-wide lock.
 */
class PendingServerTrashStore(
    private val prefs: SharedPreferences,
    private val maxEntries: Int = DEFAULT_MAX_ENTRIES,
) {
    fun items(): List<PendingServerTrash> = synchronized(LOCK) { load().values.toList() }

    operator fun contains(uri: String): Boolean = synchronized(LOCK) { uri in load() }

    /** Adds [items] (already pending ones keep their place) and persists once. */
    fun addAll(items: Collection<PendingServerTrash>) {
        if (items.isEmpty()) return
        synchronized(LOCK) {
            val map = load()
            for (item in items) if (item.contentUri !in map) map[item.contentUri] = item
            save(map)
        }
    }

    /** Drops [uris] from the list, e.g. once the user answered for them. */
    fun removeAll(uris: Collection<String>) {
        if (uris.isEmpty()) return
        synchronized(LOCK) {
            val map = load()
            if (map.keys.removeAll(uris.toSet())) save(map)
        }
    }

    /**
     * Keeps only the URIs still in the recycle bin ([stillTrashed]): an item
     * that was restored (or purged) needs no answer. Callers must pass the
     * full, successfully queried bin.
     */
    fun retainOnly(stillTrashed: Set<String>) {
        synchronized(LOCK) {
            val map = load()
            if (map.keys.retainAll(stillTrashed)) save(map)
        }
    }

    private fun load(): LinkedHashMap<String, PendingServerTrash> {
        val raw = prefs.getString(BranchDamKeys.TRASH_PENDING_SERVER, null).orEmpty()
        val map = LinkedHashMap<String, PendingServerTrash>()
        for (line in raw.split('\n')) {
            if (line.isEmpty()) continue
            val uri = line.substringBefore('\t')
            if (uri.isEmpty()) continue
            map[uri] = PendingServerTrash(uri, line.substringAfter('\t', ""))
        }
        return map
    }

    private fun save(map: LinkedHashMap<String, PendingServerTrash>) {
        val overflow = map.size - maxEntries
        if (overflow > 0) {
            val oldestFirst = map.keys.iterator()
            repeat(overflow) {
                oldestFirst.next()
                oldestFirst.remove()
            }
        }
        val text = map.values.joinToString("\n") { it.contentUri + "\t" + it.displayName.replace('\t', ' ').replace('\n', ' ') }
        prefs.edit().putString(BranchDamKeys.TRASH_PENDING_SERVER, text).apply()
    }

    companion object {
        const val DEFAULT_MAX_ENTRIES = 5_000
        private val LOCK = Any()
    }
}
