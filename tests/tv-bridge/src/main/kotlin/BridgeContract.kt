import com.savoo.scclient.compat.JSONObject
import com.savoo.scclient.player.TVRemoteSession
import com.savoo.scclient.player.tvQueueStart
import com.savoo.scclient.player.canSendTo
import com.savoo.scclient.data.model.Track
import com.savoo.scclient.player.QueueEntry
import com.savoo.scclient.player.playableQueue
import com.savoo.scclient.player.indexOfSlot

fun main() {
    val repeated = Track(id = 42L)
    val playlist = listOf(repeated, Track(id = 43L), Track(id = 44L), repeated)
    val (playable, start) = playableQueue(playlist, 3) { it.id != 43L }
    check(start == 2 && playable[start] == repeated)
    check(playableQueue(playlist, 1) { it.id != 43L }.second == 0)
    val entries = playable.mapIndexed { i, track -> QueueEntry(i.toLong(), track) }
    val chosen = entries[start].id
    check(entries.reversed().indexOfSlot(chosen) == 0)
    check(entries.dropLast(1).indexOfSlot(chosen) == -1)
    for (size in listOf(1, 25, 99, 100, 101, 600)) for (index in 0 until size) {
        val start = tvQueueStart(index, size)
        check(start >= 0 && start + minOf(size, 100) <= size && index in start until start + 100)
    }
    check(tvQueueStart(50, 500) == 40)
    val commands = mutableListOf<JSONObject>()
    TVRemoteSession.send = { commands.add(JSONObject(it)) }
    val one = """{"id":"slot-a","sourceId":"42","title":"First","artist":"Eva Vrijdag","artworkUrl":"https://example.org/a.jpg","duration":120}"""
    val two = """{"id":"slot-b","sourceId":"42","title":"Duplicate source","artist":"Eva Vrijdag","duration":120}"""
    fun state(queue: String = "$one,$two", revision: Int = 7, track: String = one) = """{"active":true,"online":true,"state":"playing","track":$track,"queue":[$queue],"index":0,"queueRevision":$revision,"position":17,"duration":120}"""
    TVRemoteSession.update(state())
    var current = TVRemoteSession.state.value
    val session = current.copy(queueVersion = "0123456789abcdef:7:1")
    check(session.canSendTo(session.copy(queueVersion = "0123456789abcdef:7:2")))
    check(!session.canSendTo(session.copy(queueVersion = "1123456789abcdef:7:1")))
    check(!session.canSendTo(session.copy(queueRevision = 8)))
    check(!session.canSendTo(session.copy(online = false)))
    check(current.track!!.id == 42L && current.track.user.username == "Eva Vrijdag")
    check(current.positionMs == 17000L && current.durationMs == 120000L)
    val ids = current.slots.map { it.entry.id }
    check(ids.size == 2 && ids.toSet().size == 2) // Duplicate songs remain distinct slots.
    TVRemoteSession.update(state())
    check(TVRemoteSession.state.value.slots.map { it.entry.id } == ids)
    check(TVRemoteSession.queueCommand("queue-play", 1))
    check(commands.last().getString("trackId") == "slot-b" && commands.last().getLong("queueRevision") == 7L)
    TVRemoteSession.reorder(ids.reversed(), 7)
    check(commands.last().getJSONArray("ids").getString(0) == "slot-b")
    TVRemoteSession.update(state("$two,$one", 8, two))
    check(TVRemoteSession.state.value.slots.map { it.entry.id } == ids.reversed())
    TVRemoteSession.update("""{"active":true,"online":false,"message":"Reconnecting"}""")
    current = TVRemoteSession.state.value
    check(current.active && !current.online && current.track!!.title == "Duplicate source")
    check(current.slots.size == 2 && current.positionMs == 17000L)
    check(TVRemoteSession.command("play")) // Still consumed by TV routing, never a local fallback.
    check(commands.last().getString("type") == "play")
    // Restarted receivers can reuse a numeric revision. Never retain the old queue.
    TVRemoteSession.update(state(one, 8, one).dropLast(1) + ""","queueVersion":"new:8:0","generation":19}""")
    check(TVRemoteSession.state.value.slots.single().key == "slot-a")
    val cached = TVRemoteSession.state.value.slots
    TVRemoteSession.update("""{"active":true,"online":true,"queueRevision":8,"queueVersion":"new:8:0","position":29.5}""")
    check(TVRemoteSession.state.value.slots === cached && TVRemoteSession.state.value.positionMs == 29500L)
    TVRemoteSession.update("""{"active":true,"online":true,"queueRevision":9,"queueVersion":"other:9:0","position":99}""")
    check(TVRemoteSession.state.value.positionMs == 29500L)
    check(TVRemoteSession.command("seek", 32100L))
    check(commands.last().getLong("generation") == 19L && commands.last().getString("trackId") == "slot-a")
    check(commands.last().getDouble("position") == 32.1)
    TVRemoteSession.update(state("", 9, "null"))
    check(TVRemoteSession.state.value.track == null && TVRemoteSession.state.value.slots.isEmpty())
    TVRemoteSession.update("""{"active":false}""")
    val count = commands.size
    check(!TVRemoteSession.command("play") && commands.size == count)
    check(!TVRemoteSession.state.value.active)
    TVRemoteSession.send = null
    println("PASS: real Kotlin TV bridge metadata, duplicate identities, queue commands, reconnect, stop and explicit local routing")
}
