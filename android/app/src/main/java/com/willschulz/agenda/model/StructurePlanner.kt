package com.willschulz.agenda.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/** One todo's place after a move, in the shape the Mac's structure edit takes. */
@Serializable
data class StructureUpdate(
    @SerialName("stable_id") val stableId: String,
    @SerialName("parent_stable_id") val parentStableId: String?,
    @SerialName("display_order") val displayOrder: Int,
    @SerialName("for_later") val forLater: Boolean,
)

/** Where a moved todo goes, relative to the list (iPhone: AgendaStructureDropIntent). */
@Serializable
sealed class DropIntent {
    @Serializable @SerialName("before")
    data class Before(val targetId: String) : DropIntent()

    @Serializable @SerialName("child_of")
    data class ChildOf(val parentId: String) : DropIntent()

    @Serializable @SerialName("root")
    data class Root(val forLater: Boolean) : DropIntent()
}

class StructurePlanException(val kind: Kind) : Exception(kind.message) {
    enum class Kind(val message: String) {
        MISSING_TODO("The todo no longer exists."),
        CROSS_PROJECT("Todos move within their own project."),
        SELF_PARENT("A todo can't be its own parent."),
        CYCLE("A todo can't move below one of its own sub-items."),
        NO_CHANGE("The todo is already there."),
    }
}

/**
 * Plans a move inside one project as the complete, normalized structure edit
 * the Mac accepts (todo_structure.apply_project_structure_edit). A port of the
 * iPhone's AgendaStructurePlanner: every sibling group the move touches is
 * renumbered 0, 10, 20…, and Later follows each todo's root.
 */
object StructurePlanner {
    private sealed class Group {
        data class Roots(val forLater: Boolean) : Group()
        data class Children(val parentId: String) : Group()
    }

    private data class State(
        val id: String,
        val projectId: String,
        var parentId: String?,
        var displayOrder: Int,
        var forLater: Boolean,
    ) {
        val group: Group get() = parentId?.let { Group.Children(it) } ?: Group.Roots(forLater)
    }

    fun plan(todos: List<TodoRecord>, movedId: String, intent: DropIntent): List<StructureUpdate> {
        val openIds = todos.filter { !it.completed }.map { it.id }.toSet()
        val moved = todos.firstOrNull { it.id == movedId }
        if (moved == null || movedId !in openIds) throw StructurePlanException(StructurePlanException.Kind.MISSING_TODO)
        val states = todos.associate { it.id to State(it.id, it.projectId, it.parentId, it.displayOrder, it.forLater) }
            .toMutableMap()
        val initial = states.mapValues { it.value.copy() }
        val oldGroup = states.getValue(movedId).group

        val newParent: String?
        var insertionTarget: String? = null
        var newRootLater: Boolean? = null
        when (intent) {
            is DropIntent.Before -> {
                if (intent.targetId == movedId) throw StructurePlanException(StructurePlanException.Kind.NO_CHANGE)
                val target = states[intent.targetId]
                if (target == null || intent.targetId !in openIds) {
                    throw StructurePlanException(StructurePlanException.Kind.MISSING_TODO)
                }
                if (target.projectId != moved.projectId) throw StructurePlanException(StructurePlanException.Kind.CROSS_PROJECT)
                newParent = target.parentId
                insertionTarget = intent.targetId
                newRootLater = if (target.parentId == null) target.forLater else null
            }
            is DropIntent.ChildOf -> {
                val parent = states[intent.parentId]
                if (parent == null || intent.parentId !in openIds) {
                    throw StructurePlanException(StructurePlanException.Kind.MISSING_TODO)
                }
                if (parent.projectId != moved.projectId) throw StructurePlanException(StructurePlanException.Kind.CROSS_PROJECT)
                if (intent.parentId == movedId) throw StructurePlanException(StructurePlanException.Kind.SELF_PARENT)
                newParent = intent.parentId
            }
            is DropIntent.Root -> {
                newParent = null
                newRootLater = intent.forLater
            }
        }

        states.getValue(movedId).parentId = newParent
        newRootLater?.let { states.getValue(movedId).forLater = it }
        validateAcyclic(states)

        val newGroup = states.getValue(movedId).group
        val touched = setOf(oldGroup, newGroup)
        var changed = oldGroup != newGroup
        for (group in touched) {
            val original = initial.values
                .filter { it.id in openIds && it.projectId == moved.projectId && it.group == group }
                .sortedWith(ORDER).map { it.id }
            val siblings = states.values
                .filter { it.id in openIds && it.projectId == moved.projectId && it.group == group }
                .sortedWith(ORDER).map { it.id }.toMutableList()
            siblings.remove(movedId)
            if (group == newGroup) {
                val index = insertionTarget?.let(siblings::indexOf) ?: -1
                if (index >= 0) siblings.add(index, movedId) else siblings.add(movedId)
            }
            changed = changed || siblings != original
            siblings.forEachIndexed { index, id -> states.getValue(id).displayOrder = index * 10 }
        }
        if (!changed) throw StructurePlanException(StructurePlanException.Kind.NO_CHANGE)

        val rootLater = rootLaterValues(states)
        for ((id, state) in states) state.forLater = rootLater[id] ?: false

        return states.values
            .filter { it.id in openIds && it.projectId == moved.projectId && it.group in touched }
            .map { StructureUpdate(it.id, it.parentId, it.displayOrder, it.forLater) }
            .sortedWith(compareBy<StructureUpdate>({ it.parentStableId ?: "" }, { it.displayOrder }, { it.stableId }))
    }

    /** Applies planned updates to a list of todos (what the phone shows before the Mac confirms). */
    fun apply(todos: Map<String, TodoRecord>, updates: List<StructureUpdate>): Map<String, TodoRecord> {
        val result = todos.toMutableMap()
        for (update in updates) {
            val todo = result[update.stableId] ?: continue
            result[update.stableId] = todo.copy(
                parentId = update.parentStableId,
                displayOrder = update.displayOrder,
                forLater = update.forLater,
            )
        }
        // Completed descendants follow their root's Later, as on the Mac.
        val later = HashMap<String, Boolean>()
        fun rootLater(id: String, seen: MutableSet<String> = mutableSetOf()): Boolean {
            later[id]?.let { return it }
            val todo = result[id] ?: return false
            val parent = todo.parentId
            val value = if (parent == null || parent !in result || !seen.add(id)) todo.forLater else rootLater(parent, seen)
            later[id] = value
            return value
        }
        for (id in result.keys.toList()) {
            val todo = result.getValue(id)
            val value = rootLater(id)
            if (todo.forLater != value) result[id] = todo.copy(forLater = value)
        }
        return result
    }

    /**
     * Why the Mac would refuse this structure edit, or null if it takes it: the
     * same checks as todo_structure.apply_project_structure_edit.
     */
    fun contractViolation(updates: List<StructureUpdate>, todos: List<TodoRecord>): String? {
        if (updates.isEmpty()) return "no updates"
        val byId = todos.associateBy { it.id }
        val editable = todos.filter { !it.completed }.map { it.id }.toSet()
        val parent = byId.mapValues { it.value.parentId }.toMutableMap()
        val order = byId.mapValues { it.value.displayOrder }.toMutableMap()
        val later = byId.mapValues { it.value.forLater }.toMutableMap()
        val updated = mutableSetOf<String>()
        for (update in updates) {
            val id = update.stableId
            val current = byId[id]
            if (id !in editable || current == null) return "todo is missing or outside target project"
            if (!updated.add(id)) return "duplicate todo update"
            update.parentStableId?.let { newParent ->
                if (byId[newParent] == null || (newParent !in editable && newParent != current.parentId)) {
                    return "parent is missing or outside target project"
                }
                if (newParent == id) return "todo cannot parent itself"
            }
            if (update.displayOrder < 0 || update.displayOrder % 10 != 0) return "display order must use non-negative 10s"
            parent[id] = update.parentStableId
            order[id] = update.displayOrder
            later[id] = update.forLater
        }
        for (start in parent.keys) {
            val seen = mutableSetOf<String>()
            var current: String? = start
            while (current != null) {
                if (!seen.add(current)) return "cycle"
                current = parent[current]
            }
        }
        fun group(p: String?, l: Boolean) = p?.let { "c:$it" } ?: if (l) "r:later" else "r:main"
        val touched = mutableSetOf<String>()
        for (id in updated) {
            touched += group(byId[id]?.parentId, byId[id]?.forLater ?: false)
            touched += group(parent[id], later[id] ?: false)
        }
        val required = editable.filter {
            group(byId[it]?.parentId, byId[it]?.forLater ?: false) in touched ||
                group(parent[it], later[it] ?: false) in touched
        }
        if (!updated.containsAll(required)) return "affected sibling groups are incomplete"
        val groups = mutableMapOf<String, MutableList<Int>>()
        for (id in editable) {
            val key = group(parent[id], later[id] ?: false)
            if (key in touched) groups.getOrPut(key) { mutableListOf() } += order[id] ?: 0
        }
        for (orders in groups.values) {
            if (orders.sorted() != orders.indices.map { it * 10 }) return "sibling order must be normalized"
        }
        fun root(id: String): String {
            var current = id
            val seen = mutableSetOf<String>()
            while (true) {
                val next = parent[current] ?: return current
                if (!seen.add(current)) return current
                current = next
            }
        }
        for (id in updated) {
            if (later[id] != later[root(id)]) return "descendants must inherit the projected root for_later value"
        }
        return null
    }

    private val ORDER = compareBy<State>({ it.displayOrder }, { it.id })

    private fun validateAcyclic(states: Map<String, State>) {
        for (start in states.keys) {
            val seen = mutableSetOf<String>()
            var current: String? = start
            while (current != null) {
                if (!seen.add(current)) throw StructurePlanException(StructurePlanException.Kind.CYCLE)
                current = states[current]?.parentId
            }
        }
    }

    private fun rootLaterValues(states: Map<String, State>): Map<String, Boolean> {
        val result = HashMap<String, Boolean>()
        for (start in states.keys) {
            val seen = mutableSetOf<String>()
            var current = start
            while (true) {
                val parent = states[current]?.parentId ?: break
                if (!seen.add(current)) throw StructurePlanException(StructurePlanException.Kind.CYCLE)
                current = parent
            }
            result[start] = states[current]?.forLater ?: false
        }
        return result
    }
}
