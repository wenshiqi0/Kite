# Host health and SSH access

## SSH device authorization

A connection accepted by Tailscale SSH needs no device key. For public-key authentication, confirm the host address, port, login account and the SSH service that receives the connection. A Tailscale address can also serve regular SSH.

- For OpenSSH, check the account's effective [AuthorizedKeysFile](https://man.openbsd.org/sshd_config#AuthorizedKeysFile). The default includes `~/.ssh/authorized_keys`.
- For Dropbear started with [`-D DIR`](https://github.com/mkj/dropbear/blob/master/src/svr-runopts.c), use `DIR/authorized_keys`. Check the running service's options for the port in Kite.

Copy the connecting client's **Device key** public key. Append it to the effective file, preserving existing entries. Compare the new entry's fingerprint with the client key and verify the server fingerprint through a trusted channel before accepting it in Kite. Test a fresh connection from that client. Keep private keys on their original devices.

## Service health

Linux and macOS expose the same Node, session and MCP control protocol. Mac nodes use launchd and report `resourceApi=0`: Linux kernel memory budgets, process pause and X11 desktop MCP actions are unavailable there. Sunshine streaming remains separate. Mac setup and service controls: `kite-node host inspect|install|enable|update|disable`; local private logs live under `~/.local/lib/kite/macos/logs`.

`kite resources` reads CPU, available memory, Swap, pressure, top resident processes and the shared agent budget. `limit_enforced` is a kernel-verified fact; missing or stale data does not mean the host is healthy. The Android host detail exposes the same facts and budget editor.

On Linux, the local default budget is 10 GiB for actual memory used by managed agent runtimes and native child processes together. Displayed usage, warnings, startup admission and budget edits all exclude reclaimable unmapped file cache and reclaimable slab; resident file mappings, tmpfs and pending file writes remain charged. Cache is reported separately. `kite resource-limit --bytes 10737418240` applies and persists a requested budget. A shrink below actual use/reservations is rejected; a safe shrink reclaims cache before changing the kernel ceiling. New agent starts are paused under critical memory pressure or when quota enforcement is unavailable; existing work and history access remain available. Independent containers and external services are visible in host totals separately.

Linux's hard ceiling includes cache. Kite keeps that ceiling within the requested budget (less migration reservations); the kernel reclaims cache as resident allocations grow. It never raises the ceiling by the cache amount, so reclaiming cache cannot allow actual memory to exceed the requested budget.

`kite status` reads the Node version, identity, shared host configuration and observed service/desktop health. On Linux, `~/.config/kite/node.json` owns the host name, shared desktop environment, Herdr Core executable and Sunshine settings. An empty `machine` follows the current system hostname. Service launchers read this file directly and pass environment/arguments to their native processes. Android reads the same published configuration when connecting and opening the desktop. Status exposes allowlisted settings and credential paths while keeping provider secrets private.

`configuration.source` identifies the configuration file. `configuration.desktop`, `configuration.terminal` and `configuration.sunshine` show its effective shared settings. `desktop` and `sunshine` report bounded runtime probes. A configured Sunshine host is `ready` when its services, desktop and configured stream endpoint respond and the running Sunshine name matches the configured name. Configuration edits are reread by status and new commands. Restart a service to apply its startup settings.

`kite status --refresh` forces service inspection. `kite ensure all` starts configured inactive services; it preserves active external services. Closing the native panel affects only the GUI. Existing agent owners have their own lifetime.

Desktop availability is checked separately with `kite desktop status`. Docs are readable offline, so a documented feature may still be unavailable on this host. Service diagnostics: `systemctl --user status kite-node.service kite-node.socket` and the matching user journal. Never include keys, provider tokens or message bodies in reports.
