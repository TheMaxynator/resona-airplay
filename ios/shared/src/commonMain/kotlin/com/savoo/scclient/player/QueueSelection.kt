package com.savoo.scclient.player

import com.savoo.scclient.data.model.Track

// Keep the occurrence the listener tapped, even if an earlier row has the
// same SoundCloud ID. Non-exact starts fall back to the first playable row.
internal inline fun playableQueue(
    source: List<Track>, selected: Int, available: (Track) -> Boolean,
): Pair<List<Track>, Int> {
    val tracks = ArrayList<Track>(source.size)
    var start = 0
    source.forEachIndexed { index, candidate ->
        if (available(candidate)) {
            if (index == selected) start = tracks.size
            tracks.add(candidate)
        }
    }
    return tracks to start
}

internal fun List<QueueEntry>.indexOfSlot(slotId: Long): Int = indexOfFirst { it.id == slotId }
