# RFC 0040：项目级 Git Worktree 工作区与命名多 Display Slot 架构

> 编号：0040 · 状态：Layer A 已实现 / Layer B 草案 · 创建：2026-12-08
> 相关：[RFC 0030](0030-network-acp-and-shared-workspaces.md)、[RFC 0033](0033-cross-provider-async-session-control.md)、[RFC 0034](0034-resource-aware-session-placement.md)

## 背景

Kite 用户在同一台 Linux / macOS 开发主机上经常并行推进多个仓库与多条功能分支（例如同时让 Codex、Claude 与 Antigravity 在不同分支修改代码，或让桌面代理操作浏览器与 GUI 应用）。在 Wave 1 之前，系统在“代码工作目录”与“图形桌面上下文”两个维度都缺少一等抽象：

1. **会话列表扁平且缺少 Git Worktree 治理**：会话仅保存裸路径 `cwd`，无法将同一主仓库及其多个 linked worktree 归组为同一个“项目”；创建/清理并行分支 worktree 必须手动切回终端执行 `git worktree`，容易误删仍在运行会话或含未提交修改的目录。
2. **多代理并发操作 GUI 冲突**：当前主机桌面（Linux `DISPLAY=:10`）仅暴露单个默认显示会话。多个代理同时截图、点击或运行有界面浏览器时会互相抢占焦点、光标与窗口，甚至干扰用户正在操作的桌面；同时，禁止随意拉起未托管的孤儿 Xvfb 进程也使得并行 GUI 隔离缺乏标准化机制。

## 目标

本 RFC 将工作区隔离拆分为可独立演进的两层：

- **Layer A（Wave 2 已实现）：项目级 Git Worktree 工作区**
  - 定义主机白名单配置 `~/.config/kite/workspaces.json`（`0600` 权限，支持兼容回退至 `kite-acp.service` 的 `--workspace` 参数），并提供 `kite-setup workspaces {status|add|remove}`；
  - 提供只读与受保护变更主机 API：`kite-node worktrees {list|create|remove}`，通过 `realpath` + `within()` 严格约束路径边界、分支校验与每仓库 `flock` 串行化；
  - 在 `session-facts` / `notification-facts` 中补充可选的 `git_workspace` 元数据（统一归属到主仓库 `repo_root` / `repo_name`），供客户端实现“按项目分组”与分支/写锁徽章展示。
- **Layer B（规划设计）：命名多 Display Slot**
  - 为 Linux 主机提供声明式、受托管的命名虚拟显示槽位（如 `primary` -> `:10`、`slot-1` -> `:11`、`slot-2` -> `:12`），支持会话级租约绑定、独立 `XAUTHORITY`、按槽位 `desktop-handoff` 与 Sunshine 流式切换；
  - 严格保护宿主机既有主桌面（如 `:10`），默认不自动派生额外 Display，仅在显式配置与授权下按需启用。

**不做的事：**

- 不在未配置白名单工作区根路径的情况下扫描整个 `$HOME` 或 `/` 文件系统；
- 不允许通过 worktree API 删除主仓库根目录、仍有未归档活跃会话的工作区，或未显式传入 `force: true` 的脏工作区；
- 不在普通工具调用路径中隐式启动非托管 Xvfb 进程，也不篡改用户既有主桌面会话配置。

## 设计

### Layer A：项目级 Git Worktree 工作区（已实现）

#### 1. 工作区根路径真源（`~/.config/kite/workspaces.json`）

- 文件路径：`~/.config/kite/workspaces.json`，必须为非符号链接常规文件，权限严格校验 `0600`（权限放宽时 fail-closed 拒绝加载）。
- 格式（最多 32 个绝对路径，禁止包含 `..` 或控制字符）：
  ```json
  {
    "version": 1,
    "roots": ["/home/user/workspace/project-a", "/home/user/workspace/org"]
  }
  ```
- 回退策略：若 `workspaces.json` 不存在，只读解析 `~/.config/systemd/user/kite-acp.service` 中 `ExecStart=` 的 `--workspace <DIR>` 参数作为有效根路径；若二者均不存在则返回空列表。
- 管理命令：`kite-setup workspaces status`、`kite-setup workspaces add <DIR>`、`kite-setup workspaces remove <DIR>`，原子写入 `0600` 并返回结构化诊断 JSON。

#### 2. 主机 Wire 契约（`kite-node worktrees`）

`kite-node version` 与 `kite-node status`（`api-version`）通过 `"worktreeApi": 1` 声明能力支持。

1. **列出仓库与 Worktree**：`kite-node worktrees list [--repo <ABS_PATH>]`（空 stdin，stdout 上限 `1 MiB`）
   ```json
   {
     "roots": ["/home/user/workspace"],
     "repos": [
       {
         "repo_root": "/home/user/workspace/Kite",
         "repo_name": "Kite",
         "worktrees": [
           {
             "path": "/home/user/workspace/Kite",
             "branch": "main",
             "head_sha": "e494561...",
             "linked": false,
             "dirty": false,
             "active_session_ids": ["..."],
             "write_locked_by": null
           }
         ]
       }
     ]
   }
   ```
   - 通过 `git rev-parse --path-format=absolute --show-toplevel --git-common-dir` 将所有 linked worktree 归一到主仓库 `repo_root`（`dirname(common_dir)`），确保主仓与所有 worktree 合并在同一 `repo_name` 项目下。
   - 遍历深度上限为配置根目录下 2 层、仓库上限 64 个，跳过符号链接及 `.git` / `node_modules` / `target` / `.venv` 等目录。
2. **创建 Worktree**：`kite-node worktrees create`（stdin 单行 JSON `<= 16 KiB`）
   - 请求：`{ "repo_root": "...", "branch": "feat/x", "base_ref?": "main", "path?": "...", "create_branch?": true }`
   - 响应：`{ "worktree": WorktreeInfo }`
   - 校验：Rust 边界与 Bun 后端双重拦截非法选项注入（前导 `-`）、`..` 路径穿越、超出白名单根路径、`git check-ref-format --branch` 失败与非法 `base_ref`；执行阶段按 `sha256(repo_root)` 获取私有 `flock` 串行化。
3. **删除 Worktree**：`kite-node worktrees remove`（stdin 单行 JSON `<= 16 KiB`）
   - 请求：`{ "path": "...", "force?": false }`
   - 响应：`{ "removed": true, "path": "..." }`
   - 保护闸门：禁止删除主仓库或非 linked worktree；禁止删除被任意未归档 Kite 会话 `cwd` 占用的 worktree；存在未提交变更时拒绝删除，除非显式传入 `force: true`。

#### 3. 会话事实增强（`session-facts`）

`packages/providers/src/lifecycle.ts` 在生成 `session-facts` / `notification-facts` 时按 `cwd` 做单次扫描内记忆化（memoization），为位于 Git 仓库中的会话附加可选字段：

```json
"git_workspace": {
  "repo_name": "Kite",
  "repo_root": "/home/user/workspace/Kite",
  "branch": "feat/wave2-host",
  "linked": true,
  "write_locked": false
}
```

非 Git 目录或缺少 `cwd` 时省略该字段，完全兼容既有消费方。

---

### Layer B：命名多 Display Slot 架构（规划草案）

#### 1. 核心概念与非侵入原则

引入声明式配置 `~/.config/kite/displays.json`（`0600`），将宿主机图形环境建模为一组具名槽位（Display Slot）：

```json
{
  "version": 1,
  "slots": [
    {
      "id": "primary",
      "display": ":10",
      "xauthority": "/home/user/.Xauthority",
      "managed": false,
      "sunshine_port": 47989
    },
    {
      "id": "browser-1",
      "display": ":11",
      "xauthority": "/home/user/.local/state/kite/displays/browser-1.Xauthority",
      "managed": true,
      "geometry": "1920x1080",
      "unit": "kite-display@browser-1.service",
      "sunshine_port": 47999
    }
  ]
}
```

- `managed: false` 槽位（例如主桌面 `:10`）代表宿主机既有常驻 X11/Xfce 会话：Kite 仅观察与按显式指令操作，绝不停止、重建或修改其分辨率/进程树。
- `managed: true` 槽位由 `kite-setup displays add <id>` 显式注册为 systemd 用户单元（基于受管 Xorg dummy / Xtigervnc，具备独立 `0600` `XAUTHORITY` cookie 与 `kite-displays.slice` 内存上限），默认关闭，按租约启动。

#### 2. 会话租约（Display Lease）与并发互斥

- 引入私有租约账本 `~/.local/state/kite/node/display-leases.json`（`0600`）：
  `{ slot_id, session_id, acquired_ms, expires_ms, mode: "exclusive" | "shared_read" }`
- 同一 `managed` 槽位同时只允许一个持有 `exclusive` 写/输入租约的活跃会话；其他会话可申请 `shared_read` 观察截图，或在创建任务时自动分配空闲槽位。
- 当绑定会话归档（`archived: true`）或删除（`session-delete`）时，主机生命周期扫描自动释放租约；空闲超过阈值（默认 15 分钟）的 `managed` 槽位可由主机自动停止以回收显存与内存。

#### 3. 桌面操作、Chat↔Desktop Handoff 与串流集成

- `kite-node desktop` 与 `kite-node desktop-handoff` 新增可选参数 `slot?: string`（默认 `"primary"`，向后兼容 Wave 1 契约）：
  - 返回的 `DesktopHandoffSnapshot` 增加可选 `slot_id` 字段，并将 `display` 绑定到对应槽位的 `DISPLAY` / `XAUTHORITY`；
  - 仍强制执行 `<= 2 MiB` PNG 上限、不泄漏环境变量/凭据、macOS 或缺失显示服务时返回 `available: false`。
- Sunshine / Moonlight 串流集成：
  - 方案 1（独立端口）：为每个高优先级 `managed` 槽位绑定独立端口段（步长 +10，避开默认 47989 端口组），移动端可在主机面板直接切换“主桌面 / Slot 1”；
  - 方案 2（动态虚拟输出，适用于支持多虚拟显示器的 Xorg/Wayland 驱动）：在单一 Sunshine 实例下通过 `output_name` 切换。Layer B 优先采用方案 1 以保持 Linux X11 主机的确定性与故障隔离。

#### 4. 安全边界

- `displays.json` 严格校验 `0600` 与非符号链接；`slot_id` 仅允许 `^[a-z0-9][a-z0-9_-]{0,31}$`，`display` 仅允许 `^:[0-9]{1,3}$`；
- 禁止通过远端 RPC 创建任意未在 `displays.json` 声明的 Display 号，避免资源耗尽攻击；
- `kite-node status` 仅暴露槽位 ID、可用状态、分辨率与当前租约 `session_id`，不返回 `XAUTHORITY` 文件内容或 cookie。

## 备选方案

- **Layer A 直接将 worktree 列表塞进 `catalog-read`**：会拖慢高频会话列表同步，并把 Git I/O 混入会话目录锁；拆分为按需调用的 `kite-node worktrees` + 单次扫描记忆化的 `git_workspace` 摘要更轻量且不阻塞。
- **Layer B 为每个代理进程按需起无头 Xvfb**：会违背桌面观测/可恢复性要求，且进程退出时容易残留孤儿 Xvfb；采用受管 systemd 命名槽位 + 显式租约可观测、可限额、可串流接管。

## 对 SPEC 的影响

- Layer A 已对齐 `SPEC.md` 边界原则（只读扫描 + 有界输入输出 + 私有 `0600` 配置 + 双端边界校验）；
- Layer B 进入实现阶段前将补充 `docs/spec/host-and-operations.md` 中的 `displays.json` schema 与 `kite-node desktop --slot` 契约章节。
