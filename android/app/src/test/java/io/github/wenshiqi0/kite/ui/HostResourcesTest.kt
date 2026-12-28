package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.HostMemoryPressure
import io.github.wenshiqi0.kite.core.HostResourcesInfo
import io.github.wenshiqi0.kite.core.MemoryWarningReason
import org.junit.Assert.*
import org.junit.Test

class HostResourcesTest {
    private fun sampleProfile(
        budgetSupported: Boolean = true,
        limitEnforced: Boolean = true,
        canStartAgents: Boolean = true,
    ) = HostResourcesInfo(
        available = true, problem = null, sampledAtMs = 1uL, cpuPercent = 12.0, cpuCores = 10u, cpuThreads = 10u,
        loadOne = 1.0, loadFive = 0.8, loadFifteen = 0.5, memoryTotalBytes = 16uL * 1073741824uL,
        memoryAvailableBytes = 8uL * 1073741824uL, swapTotalBytes = 0uL, swapUsedBytes = 0uL,
        memoryPressureSome = 0.0, memoryPressureFull = 0.0, agentMemoryUsedBytes = 256uL * 1048576uL,
        agentReclaimableBytes = 0uL, agentMemoryLimitBytes = if (budgetSupported) 10uL * 1073741824uL else 0uL,
        agentMigrationReservedBytes = 0uL, agentStartupReservedBytes = 0uL, agentKernelLimitBytes = 0uL,
        agentCpuPercent = 2.0, agentProcessCount = 2u, agentOomKills = 0uL,
        budgetSupported = budgetSupported, limitEnforced = limitEnforced,
        memoryPressure = HostMemoryPressure.NORMAL, reason = MemoryWarningReason.NONE,
        canStartAgents = canStartAgents, processes = emptyList(), powerProfile = null,
        cpuFreqMhz = null, cpuTempC = null, gpu = null, storageTempC = null, wifiTempC = null,
        packagePowerWatts = null, sensors = emptyList(), history = emptyList(),
    )

    @Test fun memoryBudgetsUseBinaryGiBAndRejectInvalidNumbers() {
        assertEquals(10uL * 1073741824uL, resourceBudgetBytes("10"))
        assertEquals(536870912uL, resourceBudgetBytes("0.5"))
        for (invalid in listOf("", "NaN", "Infinity", "-1", "0", "0.1", "2048", "1e400")) assertNull(invalid, resourceBudgetBytes(invalid))
    }
    @Test fun byteLabelsKeepHumanSizedUnitsAndStableDecimals() {
        assertEquals("10.0 GiB", resourceBytes(10uL * 1073741824uL))
        assertEquals("512 MiB", resourceBytes(512uL * 1024uL * 1024uL))
        assertEquals("0 MiB", resourceBytes(0uL))
        assertFalse(canStartResourceAgent(null))
        assertTrue(canStartResourceAgent(sampleProfile(budgetSupported = true, limitEnforced = true, canStartAgents = true)))
        assertFalse(canStartResourceAgent(sampleProfile(budgetSupported = true, limitEnforced = false, canStartAgents = true)))
        assertTrue(canStartResourceAgent(sampleProfile(budgetSupported = false, limitEnforced = false, canStartAgents = true)))
        assertFalse(canStartResourceAgent(sampleProfile(budgetSupported = false, limitEnforced = false, canStartAgents = false)))
    }
    @Test fun cpuTopologySeparatesPhysicalCoresAndLogicalThreads() {
        assertEquals(8 to 16, cpuTopologyCounts(8u, 16u))
        assertEquals(6 to 12, cpuTopologyCounts(6u, 12u))
        assertEquals(8 to null, cpuTopologyCounts(8u, 8u))
        assertEquals(16 to null, cpuTopologyCounts(16u, 0u))
    }
}
