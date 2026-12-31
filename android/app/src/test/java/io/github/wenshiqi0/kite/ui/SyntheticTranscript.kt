package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ToolInfo
import io.github.wenshiqi0.kite.core.ToolPhase
import java.util.Locale

/**
 * Deterministic fixed-seed SplitMix64 generator matching macOS `LongTranscriptBenchmarkTests.swift`
 * for reproducible 5k/20k long-transcript JVM benchmarks.
 */
internal object SyntheticTranscript {
    const val DEFAULT_SEED: ULong = 0x4B49_5445_2026_0001uL
    const val STREAMING_SEED_XOR: ULong = 0x5354_5245_414DuL

    internal class SplitMix64(private var state: ULong) {
        fun next(): ULong {
            state += 0x9E37_79B9_7F4A_7C15uL
            var z = state
            z = (z xor ((z.toLong() ushr 30).toULong())) * 0xBF58_476D_1CE4_E5B9uL
            z = (z xor ((z.toLong() ushr 27).toULong())) * 0x94D0_49BB_1331_11EBuL
            return z xor ((z.toLong() ushr 31).toULong())
        }

        fun nextInt(upperBound: Int): Int {
            if (upperBound <= 1) return 0
            return (next() % upperBound.toULong()).toInt()
        }
    }

    private val userPrompts = listOf(
        "请排查长对话切换和向上翻页时的滚动锚点漂移，顺便核对 20k 行下的内存占用。",
        "Compare incremental Markdown layout time against full reparse during 400 chars/s streaming.",
        "帮我回归一遍中英文混排、代码块缩进与 GFM 表格在 1100x900 窗口中的布局表现。",
        "Verify that prepending older history pages keeps the top visible message anchored cleanly.",
        "检查最近一轮 CI 日志里的布局热点，汇总 P50 与 P95 帧间隔以及常驻内存。",
    )

    private val topics = listOf(
        "视口虚拟化",
        "增量解析缓存",
        "行高估算收敛",
        "历史分页锚点",
        "流式尾行对齐",
    )

    private val toolNames = listOf(
        ActivityKind.RUN to "exec_command",
        ActivityKind.READ to "read_file",
        ActivityKind.SEARCH to "search_code",
        ActivityKind.SCREENSHOT to "MCP Tool desktop_screenshot",
    )

    /**
     * Generates [count] deterministic mixed [ItemInfo] records: every 9 items contain
     * 1 user prompt, 3 consecutive tool calls, and 5 assistant/periodic-error replies.
     */
    fun makeItems(count: Int, seed: ULong = DEFAULT_SEED): List<ItemInfo> {
        if (count <= 0) return emptyList()
        val rng = SplitMix64(seed)
        val items = ArrayList<ItemInfo>(count)

        for (index in 0 until count) {
            val phase = index % 9
            when {
                phase == 0 -> {
                    val prompt = userPrompts[rng.nextInt(userPrompts.size)]
                    val text = "[Turn ${index / 9}] $prompt"
                    items.add(
                        ItemInfo(
                            id = String.format(Locale.ROOT, "bench-item-%05d", index),
                            role = ItemRole.USER,
                            blocks = listOf(BlockInfo.Text(text)),
                            intermediate = false,
                            origin = null,
                        ),
                    )
                }
                phase in 1..3 -> {
                    val (kind, name) = toolNames[rng.nextInt(toolNames.size)]
                    val failed = rng.nextInt(37) == 0
                    val ms = 4 + rng.nextInt(42)
                    val tool = ToolInfo(
                        kind = kind,
                        intent = "Step $index: inspect transcript batch",
                        target = "step_$index",
                        detail = null,
                        phase = if (failed) ToolPhase.FAILED else ToolPhase.COMPLETED,
                        waitsFor = null,
                        hidden = false,
                        name = name,
                        arguments = "{\"cmd\":\"cargo test --bench step_$index\",\"cwd\":\"/workspace/Kite\"}",
                        output = if (failed) {
                            "exit status 1: transient check mismatch at item $index"
                        } else {
                            "ok ($ms ms): verified batch $index"
                        },
                        complete = true,
                        failed = failed,
                        computer = false,
                    )
                    items.add(
                        ItemInfo(
                            id = String.format(Locale.ROOT, "bench-item-%05d", index),
                            role = ItemRole.TOOL,
                            blocks = listOf(BlockInfo.Tool(tool)),
                            intermediate = false,
                            origin = null,
                        ),
                    )
                }
                phase == 8 && rng.nextInt(16) == 0 -> {
                    items.add(
                        ItemInfo(
                            id = String.format(Locale.ROOT, "turn-error-bench-%05d", index),
                            role = ItemRole.ERROR,
                            blocks = listOf(
                                BlockInfo.Text("server_overloaded: Synthetic transient overload at turn $index."),
                            ),
                            intermediate = false,
                            origin = null,
                        ),
                    )
                }
                else -> {
                    val topic = topics[rng.nextInt(topics.size)]
                    val latencyMs = 2 + rng.nextInt(18)
                    val hitRate = 60 + rng.nextInt(40)
                    val rich = phase == 4 || phase == 7
                    val body = if (rich) {
                        """
                        ## ${topic}分析 #$index

                        已完成**基线采样。**以下汇总覆盖 `ChatViewport` 与增量 Markdown 渲染：

                        - [x] 验证第 $index 条记录顺序与身份稳定
                        - [ ] 对比 P95 帧间隔（当前 `${latencyMs}ms`，缓存命中 `${hitRate}%`）

                        ```kotlin
                        val rowCount = timeline.rows.size
                        val revision = ${index}uL
                        ```

                        | 指标 | 数值 | 状态 |
                        | :--- | ---: | :--- |
                        | 延迟 | ${latencyMs}ms | 通过 |
                        | 缓存 | ${hitRate}% | 稳定 |
                        """.trimIndent()
                    } else {
                        "第 $index 条补充说明：**$topic** 在增量更新下仅刷新受影响尾行，实测耗时 `${latencyMs}ms`。"
                    }
                    items.add(
                        ItemInfo(
                            id = String.format(Locale.ROOT, "bench-item-%05d", index),
                            role = ItemRole.ASSISTANT,
                            blocks = listOf(BlockInfo.Text(body)),
                            intermediate = phase == 5,
                            origin = null,
                        ),
                    )
                }
            }
        }
        return items
    }

    /**
     * Generates deterministic [ItemInfo] records whose [chatEntries] projection contains exactly
     * [targetRowCount] folded rows, preserving complete tool groups and ending with a fixed
     * plain assistant tail row (`bench-latest-row`).
     */
    fun makeItemsForExactRows(targetRowCount: Int, seed: ULong = DEFAULT_SEED): List<ItemInfo> {
        if (targetRowCount <= 0) return emptyList()
        // Each 9-item cycle produces 7 projected rows (1 user + 1 collapsed 3-tool work group + 5 assistant/error).
        val estimatedItems = ((targetRowCount * 9) / 7) + 32
        val raw = makeItems(count = estimatedItems, seed = seed)
        val projected = chatEntries(raw)
        val prefixEntries = projected.take((targetRowCount - 1).coerceAtLeast(0))

        val items = ArrayList<ItemInfo>(estimatedItems)
        expandEntriesInto(prefixEntries, items)
        items.add(
            ItemInfo(
                id = "bench-latest-row",
                role = ItemRole.ASSISTANT,
                blocks = listOf(
                    BlockInfo.Text("## 基准尾行\n\n已完成 **$targetRowCount 行** 合成长对话装载与尾行对齐。"),
                ),
                intermediate = false,
                origin = null,
            ),
        )
        return items
    }

    /** Expands folded [ChatEntry] rows back into ordered [ItemInfo] records, preserving complete tool groups. */
    fun expandEntriesToItems(entries: List<ChatEntry>): List<ItemInfo> {
        val items = ArrayList<ItemInfo>(entries.size)
        expandEntriesInto(entries, items)
        return items
    }

    private fun expandEntriesInto(entries: List<ChatEntry>, destination: MutableList<ItemInfo>) {
        for (entry in entries) {
            when (entry) {
                is ChatEntry.Message -> destination.add(entry.message)
                is ChatEntry.Work -> destination.addAll(entry.messages)
            }
        }
    }

    /**
     * Generates a deterministic multi-section BMP/LF Markdown reply of at least [targetCharacters]
     * characters using `seed xor 0x53545245414DuL`.
     */
    fun makeStreamingMarkdown(targetCharacters: Int = 6_000, seed: ULong = DEFAULT_SEED): String {
        val rng = SplitMix64(seed xor STREAMING_SEED_XOR)
        val sections = ArrayList<String>()
        var totalChars = 0
        var sectionIndex = 1

        while (totalChars < targetCharacters) {
            val topic = topics[rng.nextInt(topics.size)]
            val p50 = 2 + rng.nextInt(6)
            val p95 = p50 + 3 + rng.nextInt(9)
            val heap = 180 + rng.nextInt(90)
            val section = """
                ## 第 $sectionIndex 节：${topic}回归结论

                在 **20,000 行长对话。**持续滚动与流式输出场景下，通过分段缓存与增量行高刷新，可以把主线程单帧解析控制在可控范围内。以下为第 $sectionIndex 轮采样的结构化记录，涵盖 `MarkdownDocumentCache`、`ChatViewport` 以及 `ChatTimelineState` 三个核心路径。

                - [x] 已验证第 $sectionIndex 轮 CJK 标点规范化与未闭合加粗防抖
                - [x] 已核对折叠工具组在历史分页 prepend 后的身份稳定
                - [ ] 待与优化分支合流后复测 P95 与堆内存基线

                ```kotlin
                data class BenchSample$sectionIndex(
                    val p50Ms: Double = $p50.0,
                    val p95Ms: Double = $p95.0,
                    val heapMiB: Double = $heap.0,
                ) {
                    fun withinBudget(): Boolean = p95Ms <= 16.7
                }
                ```

                | 阶段 | P50 (ms) | P95 (ms) | Heap (MiB) | 结论 |
                | :--- | ---: | ---: | ---: | :--- |
                | 首屏装载 #$sectionIndex | $p50.2 | $p95.4 | $heap | 达标 |
                | 流式追加 #$sectionIndex | $p50.1 | $p95.1 | ${heap + 4} | 稳定 |
            """.trimIndent()
            sections.add(section)
            totalChars += section.length + 2
            sectionIndex += 1
        }
        return sections.joinToString("\n\n")
    }

    /** Splits [source] into [chunkCount] cumulative prefixes along `ceil(chars * step / chunkCount)` boundaries. */
    fun streamingPrefixes(source: String, chunkCount: Int): List<String> {
        if (chunkCount <= 0 || source.isEmpty()) return emptyList()
        val total = source.length
        val prefixes = ArrayList<String>(chunkCount)
        for (step in 1..chunkCount) {
            var end = minOf(total, maxOf(1, (total * step + chunkCount - 1) / chunkCount))
            if (end < total && Character.isHighSurrogate(source[end - 1]) && Character.isLowSurrogate(source[end])) {
                end++
            }
            prefixes.add(source.substring(0, end))
        }
        return prefixes
    }
}
