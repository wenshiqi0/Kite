package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.AccountUsageInfo
import io.github.wenshiqi0.kite.core.HostAccountUsageInfo
import io.github.wenshiqi0.kite.core.HostAccountUsageStatus

internal data class UsageSource(val hostId: String, val host: String)

/** Equal observations share a rendered row, without asserting account identity or adding quotas. */
internal data class UsageObservation(val usage: AccountUsageInfo, val sources: List<UsageSource>) {
    val key: List<String> get() = sources.map { it.hostId }
}

internal data class UsageService(val provider: String, val observations: List<UsageObservation>)

internal fun workspaceUsageServices(hosts: List<HostAccountUsageInfo>): List<UsageService> {
    val services = linkedMapOf<String, LinkedHashMap<AccountUsageInfo, UsageObservation>>()
    for (host in hosts) {
        for (profile in host.providers) {
            val usage = if (host.status == HostAccountUsageStatus.READY) profile.usage
                else profile.usage.copy(stale = true)
            val observations = services.getOrPut(profile.provider) { linkedMapOf() }
            // Collection time is not a quota value. All other facts, including
            // stale/error state and resets, must match before rendering once.
            val reading = usage.copy(updatedMs = null)
            val previous = observations[reading]
            val source = UsageSource(host.hostId, host.host)
            val sources = previous?.sources.orEmpty().filterNot { it.hostId == host.hostId } + source
            val latest = if ((previous?.usage?.updatedMs ?: Long.MIN_VALUE) > (usage.updatedMs ?: Long.MIN_VALUE)) previous!!.usage else usage
            observations[reading] = UsageObservation(latest, sources)
        }
    }
    return services.map { (provider, observations) -> UsageService(provider, observations.values.toList()) }
        .sortedWith(compareBy<UsageService> { when (it.provider) { "codex" -> 0; "antigravity" -> 1; else -> 2 } }.thenBy { it.provider })
}

internal fun isAntigravitySharedPool(provider: String?, id: String): Boolean =
    provider == "antigravity" && (id == "3p" || id.startsWith("3p-"))
