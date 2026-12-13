package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.*
import org.junit.Assert.*
import org.junit.Test

class WorkspaceUsagePresentationTest {
    private fun usage(updated: Long = 1000) = AccountUsageInfo(
        UsageStatus.READY, UsageUnavailable.NONE, false, false, "pro",
        listOf(UsageBucketInfo("codex", null, UsageWindowInfo(73u, 300uL, 9000),
            UsageWindowInfo(52u, 10080uL, 18000), null, false, false)),
        true, null, updated,
    )

    private fun host(
        id: String,
        provider: String,
        usage: AccountUsageInfo,
        status: HostAccountUsageStatus = HostAccountUsageStatus.READY,
        accountLabel: String? = null,
    ) = HostAccountUsageInfo(id, "machine-$id", status, listOf(ProviderAccountUsageInfo(provider, accountLabel, usage)))

    @Test fun equalReadoutsRenderOnceAcrossHostsWithoutAddingAllowances() {
        val older = usage(1000)
        val newer = usage(2000)
        val services = workspaceUsageServices(listOf(host("a", "codex", older), host("b", "codex", newer)))
        assertEquals(1, services.size)
        val observation = services.single().observations.single()
        assertEquals(listOf("a", "b"), observation.sources.map { it.hostId })
        assertEquals(73u, observation.usage.buckets.single().primary!!.remainingPercent)
        assertEquals(52u, observation.usage.buckets.single().secondary!!.remainingPercent)
        assertEquals(2000L, observation.usage.updatedMs)
        assertEquals(1000L, older.updatedMs)
    }

    @Test fun providerIdentityAlwaysSeparatesCodexFromAntigravity() {
        val value = usage()
        val services = workspaceUsageServices(listOf(host("a", "antigravity", value), host("b", "codex", value)))
        assertEquals(listOf("codex", "antigravity"), services.map { it.provider })
        assertTrue(services.all { it.observations.size == 1 && it.observations.single().sources.size == 1 })
    }

    @Test fun differentQuotaFactsOrStatusRemainSeparateEvenOnTheSamePlan() {
        val original = usage()
        val bucket = original.buckets.single()
        val changed = listOf(
            original.copy(buckets = listOf(bucket.copy(primary = bucket.primary!!.copy(remainingPercent = 12u)))),
            original.copy(buckets = listOf(bucket.copy(primary = bucket.primary!!.copy(resetsAt = 9001)))),
            original.copy(buckets = listOf(bucket.copy(credits = UsageCreditsInfo(true, false, "42")))),
            original.copy(resetCredits = UsageResetCreditsInfo(2uL, 9000, true)),
            original.copy(plan = "team"),
            original.copy(stale = true),
            original.copy(status = UsageStatus.FAILED),
            original.copy(ordinaryUsageAllowed = false),
        )
        for (value in changed) {
            val observations = workspaceUsageServices(listOf(host("a", "codex", original), host("b", "codex", value))).single().observations
            assertEquals(2, observations.size)
            assertEquals(original, observations.first().usage)
            assertEquals(value, observations.last().usage)
        }
    }

    @Test fun cachedOfflineReadoutCannotLookFreshOrHideItsSource() {
        val original = usage()
        val observations = workspaceUsageServices(listOf(host("a", "codex", original),
            host("b", "codex", original, HostAccountUsageStatus.OFFLINE))).single().observations
        assertEquals(2, observations.size)
        assertTrue(observations.last().usage.stale)
        assertEquals("b", observations.last().sources.single().hostId)
        assertFalse(original.stale)
    }

    @Test fun repeatingTheSameSourceDoesNotCreateDuplicateSourceLabels() {
        val row = host("a", "codex", usage())
        assertEquals(1, workspaceUsageServices(listOf(row, row)).single().observations.single().sources.size)
        assertTrue(workspaceUsageServices(emptyList()).isEmpty())
    }

    @Test fun thirdPartySharedPoolIsOnlyAnAntigravityBucket() {
        assertTrue(isAntigravitySharedPool("antigravity", "3p"))
        assertTrue(isAntigravitySharedPool("antigravity", "3p-2"))
        assertFalse(isAntigravitySharedPool("codex", "3p"))
        assertFalse(isAntigravitySharedPool("claude", "3p"))
        assertFalse(isAntigravitySharedPool("antigravity", "gemini"))
    }

    @Test fun distinctAccountLabelsStaySeparateAndClaudeOrdersAfterAntigravity() {
        val shared = usage()
        val services = workspaceUsageServices(
            listOf(
                host("a", "claude", shared.copy(status = UsageStatus.UNAVAILABLE, unavailable = UsageUnavailable.NO_DATA, buckets = emptyList(), plan = "max"), accountLabel = "personal"),
                host("b", "codex", shared, accountLabel = "work"),
                host("c", "codex", shared, accountLabel = "personal"),
                host("d", "antigravity", shared),
            ),
        )
        assertEquals(listOf("codex", "antigravity", "claude"), services.map { it.provider })
        val codex = services.first { it.provider == "codex" }
        assertEquals(2, codex.observations.size)
        assertEquals(listOf("work", "personal"), codex.observations.map { it.accountLabel })
        assertEquals("personal", services.last().observations.single().accountLabel)
    }
}
