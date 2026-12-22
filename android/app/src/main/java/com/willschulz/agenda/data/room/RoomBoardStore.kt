package com.willschulz.agenda.data.room

import android.content.Context
import androidx.room.Dao
import androidx.room.Database
import androidx.room.Entity
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.PrimaryKey
import androidx.room.Query
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.room.withTransaction
import com.willschulz.agenda.contract.MutationCodec
import com.willschulz.agenda.data.BoardStore
import com.willschulz.agenda.data.OutboxEntry
import com.willschulz.agenda.data.StoredBoard
import com.willschulz.agenda.data.SyncIssue
import com.willschulz.agenda.model.BoardContent
import com.willschulz.agenda.model.BoardMeta
import com.willschulz.agenda.model.Note
import com.willschulz.agenda.model.ProjectRecord
import com.willschulz.agenda.model.TodoRecord
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.serializer

@Entity(tableName = "projects")
data class ProjectEntity(
    @PrimaryKey val id: String,
    val name: String,
    val category: String,
    val displayOrder: Int,
    val archived: Boolean,
    val northstarsJson: String,
    val notesJson: String,
    val revision: Int,
    val structureRevision: Int,
)

@Entity(tableName = "todos")
data class TodoEntity(
    @PrimaryKey val id: String,
    val projectId: String,
    val parentId: String?,
    val text: String,
    val number: Int?,
    val isBlocker: Boolean,
    val forLater: Boolean,
    val inProgress: Boolean,
    val flagged: Boolean,
    val awaitingReview: Boolean,
    val owner: String,
    val brief: String,
    val displayOrder: Int,
    val completed: Boolean,
    val completedAt: String?,
    val notesJson: String,
    val effort: Int?,
    val deadline: String?,
    val createdAt: String?,
    val revision: Int,
)

/** One queued change; [json] is the whole [OutboxEntry]. */
@Entity(tableName = "outbox")
data class OutboxEntity(@PrimaryKey val seq: Long, val json: String)

@Entity(tableName = "issues")
data class IssueEntity(@PrimaryKey val id: String, val createdAtMillis: Long, val json: String)

@Entity(tableName = "kv")
data class ValueEntity(@PrimaryKey val key: String, val value: String)

@Dao
interface BoardDao {
    @Query("SELECT * FROM projects") suspend fun projects(): List<ProjectEntity>
    @Query("SELECT * FROM todos") suspend fun todos(): List<TodoEntity>
    @Query("SELECT * FROM outbox ORDER BY seq") suspend fun outbox(): List<OutboxEntity>
    @Query("SELECT * FROM issues ORDER BY createdAtMillis") suspend fun issues(): List<IssueEntity>
    @Query("SELECT * FROM kv") suspend fun values(): List<ValueEntity>

    @Insert(onConflict = OnConflictStrategy.REPLACE) suspend fun putProjects(rows: List<ProjectEntity>)
    @Insert(onConflict = OnConflictStrategy.REPLACE) suspend fun putTodos(rows: List<TodoEntity>)
    @Insert(onConflict = OnConflictStrategy.REPLACE) suspend fun putOutbox(row: OutboxEntity)
    @Insert(onConflict = OnConflictStrategy.REPLACE) suspend fun putIssue(row: IssueEntity)
    @Insert(onConflict = OnConflictStrategy.REPLACE) suspend fun putValue(row: ValueEntity)

    @Query("DELETE FROM projects") suspend fun clearProjects()
    @Query("DELETE FROM todos") suspend fun clearTodos()
    @Query("DELETE FROM todos WHERE id IN (:ids)") suspend fun deleteTodos(ids: List<String>)
    @Query("DELETE FROM outbox WHERE seq IN (:seqs)") suspend fun deleteOutbox(seqs: List<Long>)
    @Query("DELETE FROM outbox") suspend fun clearOutbox()
    @Query("DELETE FROM issues WHERE id = :id") suspend fun deleteIssue(id: String)
    @Query("DELETE FROM issues") suspend fun clearIssues()
    @Query("DELETE FROM kv") suspend fun clearValues()
}

@Database(
    entities = [ProjectEntity::class, TodoEntity::class, OutboxEntity::class, IssueEntity::class, ValueEntity::class],
    version = 1,
    exportSchema = true,
)
abstract class AgendaDatabase : RoomDatabase() {
    abstract fun dao(): BoardDao

    companion object {
        fun open(context: Context, name: String = "agenda.db"): AgendaDatabase =
            Room.databaseBuilder(context, AgendaDatabase::class.java, name).build()
    }
}

class RoomBoardStore(private val db: AgendaDatabase) : BoardStore {
    private val dao = db.dao()
    private val json = MutationCodec.json
    private val notes = ListSerializer(Note.serializer())
    private val strings = ListSerializer(String.serializer())

    override suspend fun load(): StoredBoard {
        val values = dao.values().associate { it.key to it.value }
        val meta = values[META_KEY]?.let { runCatching { json.decodeFromString(BoardMeta.serializer(), it) }.getOrNull() }
            ?: BoardMeta()
        return StoredBoard(
            content = BoardContent(
                projects = dao.projects().map { it.toRecord() }.associateBy { it.id },
                todos = dao.todos().map { it.toRecord() }.associateBy { it.id },
            ),
            meta = meta,
            outbox = dao.outbox().mapNotNull {
                runCatching { json.decodeFromString(OutboxEntry.serializer(), it.json) }.getOrNull()
            },
            issues = dao.issues().mapNotNull {
                runCatching { json.decodeFromString(SyncIssue.serializer(), it.json) }.getOrNull()
            },
            values = values - META_KEY,
        )
    }

    override suspend fun replaceContent(content: BoardContent, meta: BoardMeta) {
        db.withTransaction {
            dao.clearProjects()
            dao.clearTodos()
            dao.putProjects(content.projects.values.map { it.toEntity() })
            dao.putTodos(content.todos.values.map { it.toEntity() })
            dao.putValue(ValueEntity(META_KEY, json.encodeToString(BoardMeta.serializer(), meta)))
        }
    }

    override suspend fun saveMeta(meta: BoardMeta) =
        dao.putValue(ValueEntity(META_KEY, json.encodeToString(BoardMeta.serializer(), meta)))

    override suspend fun upsert(
        projects: Collection<ProjectRecord>,
        todos: Collection<TodoRecord>,
        deletedTodoIds: Collection<String>,
    ) {
        db.withTransaction {
            if (deletedTodoIds.isNotEmpty()) dao.deleteTodos(deletedTodoIds.toList())
            if (projects.isNotEmpty()) dao.putProjects(projects.map { it.toEntity() })
            if (todos.isNotEmpty()) dao.putTodos(todos.map { it.toEntity() })
        }
    }

    override suspend fun putOutbox(entry: OutboxEntry) =
        dao.putOutbox(OutboxEntity(entry.seq, json.encodeToString(OutboxEntry.serializer(), entry)))

    override suspend fun deleteOutbox(seqs: Collection<Long>) = dao.deleteOutbox(seqs.toList())

    override suspend fun putIssue(issue: SyncIssue) =
        dao.putIssue(IssueEntity(issue.id, issue.createdAtMillis, json.encodeToString(SyncIssue.serializer(), issue)))

    override suspend fun deleteIssue(id: String) = dao.deleteIssue(id)

    override suspend fun putValue(key: String, value: String) = dao.putValue(ValueEntity(key, value))

    override suspend fun clear() {
        db.withTransaction {
            dao.clearProjects(); dao.clearTodos(); dao.clearOutbox(); dao.clearIssues(); dao.clearValues()
        }
    }

    private fun ProjectEntity.toRecord() = ProjectRecord(
        id, name, category, displayOrder, archived,
        json.decodeFromString(strings, northstarsJson), json.decodeFromString(notes, notesJson),
        revision, structureRevision,
    )

    private fun ProjectRecord.toEntity() = ProjectEntity(
        id, name, category, displayOrder, archived,
        json.encodeToString(strings, northstars), json.encodeToString(this@RoomBoardStore.notes, notes),
        revision, structureRevision,
    )

    private fun TodoEntity.toRecord() = TodoRecord(
        id = id, projectId = projectId, parentId = parentId, text = text, number = number,
        isBlocker = isBlocker, forLater = forLater, inProgress = inProgress, flagged = flagged,
        awaitingReview = awaitingReview, owner = owner, brief = brief, displayOrder = displayOrder,
        completed = completed, completedAt = completedAt, notes = json.decodeFromString(notes, notesJson),
        effort = effort, deadline = deadline, createdAt = createdAt, revision = revision,
    )

    private fun TodoRecord.toEntity() = TodoEntity(
        id = id, projectId = projectId, parentId = parentId, text = text, number = number,
        isBlocker = isBlocker, forLater = forLater, inProgress = inProgress, flagged = flagged,
        awaitingReview = awaitingReview, owner = owner, brief = brief, displayOrder = displayOrder,
        completed = completed, completedAt = completedAt,
        notesJson = json.encodeToString(this@RoomBoardStore.notes, notes),
        effort = effort, deadline = deadline, createdAt = createdAt, revision = revision,
    )

    private companion object {
        const val META_KEY = "board_meta"
    }
}
