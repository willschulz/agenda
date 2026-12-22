package com.willschulz.agenda.feedback

import com.willschulz.agenda.data.BoardData
import com.willschulz.agenda.ui.Screen

/** The screen's name as feedback reports it: "Board", "Project: Reading group", "Settings"… */
fun screenName(screen: Screen?, board: BoardData): String = when (screen) {
    null, Screen.Board -> "Board"
    is Screen.Project -> "Project: " + (board.content.projects[screen.projectId]?.name ?: screen.projectId)
    Screen.Search -> "Search"
    Screen.Settings -> "Settings"
    Screen.Issues -> "Needs a decision"
    Screen.Meetings -> "Meetings"
    is Screen.Meeting -> if (screen.meetingId == null) "Meeting: recording" else "Meeting"
    else -> screen::class.simpleName ?: "Screen"
}
