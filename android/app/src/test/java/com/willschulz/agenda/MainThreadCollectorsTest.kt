package com.willschulz.agenda

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The UI reads flows with collectAsStateOnMain(), never plain
 * collectAsState(): see ui/components/MainThreadState.kt for why (a
 * collector off the main thread under the UI tests).
 */
class MainThreadCollectorsTest {
    @Test fun theUiCollectsFlowsOnTheMainThread() {
        val sources = File("src/main/java").takeIf { it.isDirectory } ?: File("app/src/main/java")
        val files = sources.walkTopDown().filter { it.isFile && it.extension == "kt" }.toList()
        assertTrue("no sources found at ${sources.absolutePath}", files.size > 20)
        val offenders = files.asSequence()
            .filter { it.name != "MainThreadState.kt" }
            .flatMap { file ->
                file.readLines().mapIndexedNotNull { i, line ->
                    if (Regex("""\.collectAsState(WithLifecycle)?\(""").containsMatchIn(line)) "${file.name}:${i + 1}" else null
                }
            }
            .toList()
        assertEquals("use collectAsStateOnMain() instead", emptyList<String>(), offenders)
    }
}
