package com.willschulz.agenda.ui.search

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.Screen
import com.willschulz.agenda.ui.components.SectionLabel
import com.willschulz.agenda.ui.components.collectAsStateOnMain
import com.willschulz.agenda.ui.theme.Agenda

/** Search projects and todos on this phone's copy of the board (nothing is sent anywhere). */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SearchScreen(vm: AgendaViewModel) {
    val board by vm.board.collectAsStateOnMain()
    val p = Agenda.palette
    var query by rememberSaveable { mutableStateOf("") }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
    val q = query.trim()
    val projects = if (q.isEmpty()) emptyList() else board.content.projects.values
        .filter { !it.archived && it.name.contains(q, ignoreCase = true) }.sortedBy { it.name.lowercase() }
    val todos = if (q.isEmpty()) emptyList() else board.content.todos.values
        .filter { it.text.contains(q, ignoreCase = true) && board.content.projects[it.projectId]?.archived == false }
        .sortedWith(compareBy({ it.completed }, { it.text.lowercase() }))
        .take(100)

    Scaffold(
        containerColor = p.background,
        topBar = {
            TopAppBar(
                navigationIcon = { IconButton(onClick = { vm.back() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") } },
                title = {
                    TextField(
                        value = query,
                        onValueChange = { query = it },
                        placeholder = { Text("Search todos and projects") },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                        modifier = Modifier.fillMaxWidth().focusRequester(focus),
                        colors = TextFieldDefaults.colors(
                            focusedContainerColor = Color.Transparent,
                            unfocusedContainerColor = Color.Transparent,
                        ),
                    )
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = p.background),
            )
        },
    ) { padding ->
        LazyColumn(Modifier.fillMaxSize().padding(padding), contentPadding = PaddingValues(16.dp)) {
            if (q.isNotEmpty() && projects.isEmpty() && todos.isEmpty()) {
                item { Text("Nothing matches “$q”.", color = p.muted) }
            }
            if (projects.isNotEmpty()) item { SectionLabel("Projects", Modifier.padding(bottom = 4.dp)) }
            items(projects, key = { "p-${it.id}" }) { project ->
                Text(
                    project.name,
                    style = MaterialTheme.typography.bodyLarge,
                    modifier = Modifier.fillMaxWidth().clickable { vm.back(); vm.open(Screen.Project(project.id)) }
                        .padding(vertical = 12.dp),
                )
                HorizontalDivider(color = p.softBorder)
            }
            if (todos.isNotEmpty()) item { SectionLabel("Todos", Modifier.padding(top = 16.dp, bottom = 4.dp)) }
            items(todos, key = { "t-${it.id}" }) { todo ->
                Column(
                    Modifier.fillMaxWidth().clickable { vm.back(); vm.open(Screen.Project(todo.projectId)) }
                        .padding(vertical = 10.dp),
                ) {
                    Text(
                        todo.text,
                        style = MaterialTheme.typography.bodyLarge,
                        color = if (todo.completed) p.muted else p.text,
                        textDecoration = if (todo.completed) TextDecoration.LineThrough else null,
                    )
                    Text(
                        listOfNotNull(
                            board.content.projects[todo.projectId]?.name,
                            if (todo.forLater) "Later" else null,
                            if (todo.completed) "Done" else null,
                        ).joinToString(" · "),
                        style = MaterialTheme.typography.bodySmall,
                        color = p.muted,
                    )
                }
                HorizontalDivider(color = p.softBorder)
            }
        }
    }
}
