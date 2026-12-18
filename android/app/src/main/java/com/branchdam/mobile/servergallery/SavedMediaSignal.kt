package com.branchdam.mobile.servergallery

import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow

/** Tells the local Gallery that a server asset was just saved to the phone, so it reloads. */
object SavedMediaSignal {
    private val _saved = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
    val saved: SharedFlow<Unit> = _saved

    fun notifySaved() {
        _saved.tryEmit(Unit)
    }
}
