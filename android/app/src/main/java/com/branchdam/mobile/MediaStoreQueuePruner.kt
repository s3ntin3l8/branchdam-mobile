package com.branchdam.mobile

import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import java.io.File
import java.security.MessageDigest

/**
 * Removes from queue.db everything keyed by a MediaStore URI, for when
 * MediaStore was rebuilt and renumbered its rows.
 *
 * What does not depend on that numbering stays, above all card imports
 * (`<document uri>#<size>-<mtime>`): the card may have been formatted since,
 * so their queued upload is the only way the photo reaches the server.
 *
 * Must only run while the engine is closed. The schema is owned by
 * `core/queue/schema.go`: a new table that holds local IDs has to be pruned
 * here too.
 */
internal object MediaStoreQueuePruner {
    private const val MEDIA_PREFIX = "content://media/"
    private const val IS_MEDIA = "LIKE '$MEDIA_PREFIX%'"

    /**
     * Prunes [dbFile] in one transaction and returns the `local_path` of
     * every upload row that stays. [cardRoots] are the directories holding
     * staged card copies.
     *
     * Throws [android.database.sqlite.SQLiteDatabaseCorruptException] for a
     * file that is not a readable database; the file is left in place.
     */
    fun prune(dbFile: File, cardRoots: List<File>): Set<String> {
        // The default handler deletes a database it finds corrupt. The
        // caller decides that instead.
        val db = SQLiteDatabase.openDatabase(
            dbFile.path,
            null,
            SQLiteDatabase.OPEN_READWRITE or
                SQLiteDatabase.ENABLE_WRITE_AHEAD_LOGGING or
                SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            DatabaseErrorHandler { },
        )
        try {
            db.beginTransaction()
            try {
                val kept = pruneTables(db, cardRoots.map { it.absolutePath + File.separator })
                db.setTransactionSuccessful()
                return kept
            } finally {
                db.endTransaction()
            }
        } finally {
            db.close()
        }
    }

    private fun pruneTables(db: SQLiteDatabase, cardPrefixes: List<String>): Set<String> {
        // An older database may not have every table yet.
        fun deleteWhere(table: String, where: String) {
            if (columns(db, table).isNotEmpty()) db.execSQL("DELETE FROM $table WHERE $where")
        }
        deleteWhere("local_media_state", "local_id $IS_MEDIA")
        deleteWhere("pending_import", "local_id $IS_MEDIA")
        deleteWhere("lineage_review", "parent_local_id $IS_MEDIA OR child_local_id $IS_MEDIA")
        deleteWhere("server_removal", "local_id $IS_MEDIA")
        // Payloads carry local IDs, translated only when the event is sent.
        deleteWhere("event_queue", "instr(payload_json, '$MEDIA_PREFIX') > 0")
        return pruneUploads(db, cardPrefixes)
    }

    /**
     * upload_queue has no local ID. A row stays when it reads a staged card
     * copy, or when a remaining item has the same content: the engine queues
     * identical bytes once, so a card import's only upload may read a
     * camera-roll copy.
     */
    private fun pruneUploads(db: SQLiteDatabase, cardPrefixes: List<String>): Set<String> {
        val columns = columns(db, "upload_queue")
        if (columns.isEmpty()) return emptySet()

        val remaining = HashMap<String, String>() // BLAKE3 -> local ID
        if (columns(db, "local_media_state").isNotEmpty()) {
            db.rawQuery("SELECT local_id, blake3_hash FROM local_media_state WHERE blake3_hash != ''", null).use {
                while (it.moveToNext()) remaining[it.getString(1)] = it.getString(0)
            }
        }

        val hasSourceHash = "source_path_hash" in columns
        val kept = HashSet<String>()
        val dropped = ArrayList<Long>()
        val owners = HashMap<Long, String>() // row id -> local ID
        db.rawQuery("SELECT id, local_path, blake3_hash FROM upload_queue", null).use {
            while (it.moveToNext()) {
                val id = it.getLong(0)
                val path = it.getString(1)
                val owner = remaining[it.getString(2)]
                if (owner != null || cardPrefixes.any(path::startsWith)) {
                    kept.add(path)
                    if (owner != null) owners[id] = owner
                } else {
                    dropped.add(id)
                }
            }
        }
        dropped.forEach { db.execSQL("DELETE FROM upload_queue WHERE id = ?", arrayOf<Any>(it)) }
        // The status lookups match this hash of a local ID, which for a kept
        // row may still be that of a MediaStore URI.
        if (hasSourceHash) {
            owners.forEach { (id, owner) ->
                db.execSQL(
                    "UPDATE upload_queue SET source_path_hash = ? WHERE id = ?",
                    arrayOf<Any>(sha256Hex(owner), id),
                )
            }
        }
        return kept
    }

    /** The columns of [table], empty when there is no such table. */
    private fun columns(db: SQLiteDatabase, table: String): Set<String> =
        db.rawQuery("PRAGMA table_info($table)", null).use { cursor ->
            buildSet { while (cursor.moveToNext()) add(cursor.getString(1)) }
        }

    private fun sha256Hex(value: String): String =
        MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
            .joinToString("") { "%02x".format(it) }
}
