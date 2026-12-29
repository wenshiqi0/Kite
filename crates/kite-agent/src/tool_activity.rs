//! Only explicit purpose metadata and stable activity keys reach the chat header.
//! Provider arguments, tool names and results remain available in the detail view.
use crate::Tool;
use serde_json::Value;

pub struct ToolActivity {
    pub action: &'static str,
    pub summary: String,
}

impl Tool {
    // Antigravity ACP has used both titles. Keep the original call, including
    // its complete request and result, for inspection and history reconciliation.
    fn mcp_action(&self) -> Option<&str> {
        if let Some(action) = self.name.strip_prefix("Run mcp_") {
            return Some(action);
        }
        let (prefix, action) = self.name.split_at_checked("MCP Tool ".len())?;
        if !prefix.eq_ignore_ascii_case("MCP Tool ") {
            return None;
        }
        Some(if action.eq_ignore_ascii_case("result") {
            ""
        } else {
            action
        })
    }

    /// Parse once per rendered tool. The label is an action key localized by
    /// the client, and the optional free text is supplied by the model.
    pub fn activity(&self) -> ToolActivity {
        let args = serde_json::from_str::<Value>(&self.arguments).unwrap_or_default();
        ToolActivity {
            action: self.action(&args),
            summary: self.purpose(&args),
        }
    }

    fn action(&self, args: &Value) -> &'static str {
        if let Some(action) = self.mcp_action() {
            let name = if action.is_empty() {
                args["ToolName"].as_str().unwrap_or_default()
            } else {
                action
            };
            return match name {
                "desktop_screenshot" => "desktop_screenshot",
                "desktop_type" | "desktop_key" => "desktop_type",
                "desktop_click" => "desktop_click",
                "desktop_status" => "desktop_status",
                "kite_kite_desktop" => "kite_kite_desktop",
                "kite_acp_kite_session_title" | "kite_session_title" => "title",
                _ => "MCP",
            };
        }
        if self.computer {
            return "computer";
        }
        let name = self.name.strip_prefix("Run ").unwrap_or(&self.name);
        match name.rsplit("__").next().unwrap_or(name) {
            "Bash" | "bash" | "exec_command" | "shell_command" | "shell" | "run_command" => {
                command_activity(command(args).unwrap_or(&self.arguments))
            }
            "exec" | "functions.exec" | "js" => command(args)
                .map(command_activity)
                .unwrap_or_else(|| script_activity(self.script(args))),
            "python" | "python3" => "python",
            "Read" | "read" | "read_file" | "view_file" => "read",
            "Edit"
            | "Write"
            | "MultiEdit"
            | "edit"
            | "write"
            | "apply_patch"
            | "edit_file"
            | "write_file"
            | "replace_file_content"
            | "multi_replace_file_content" => "edit",
            "Glob" | "Grep" | "grep_search" | "find_by_name" | "code_search" | "search" => "search",
            "LS" | "ls" | "list_dir" | "list_directory" => "list",
            "sleep" | "wait" | "write_stdin" | "command_status" | "kite_session_wait_any" => "wait",
            "WebFetch" | "WebSearch" | "webSearch" | "web_search" | "search_web"
            | "read_url_content" => "web",
            "view_image" | "open_image" => "image",
            "update_plan" | "TodoWrite" => "plan",
            "kite_session_title" => "title",
            _ if name.starts_with("mcp__") => "MCP",
            _ => "tool",
        }
    }

    fn script<'a>(&'a self, args: &'a Value) -> &'a str {
        // Compact history keeps the leading comment in the text preview.
        args["code"]
            .as_str()
            .or_else(|| args["text"].as_str())
            .unwrap_or(&self.arguments)
    }

    fn purpose(&self, args: &Value) -> String {
        // Only a known tool contract makes an overloaded field activity metadata.
        // TaskCreate.description, for instance, is the actual task body.
        let name = self.name.as_str();
        let shell =
            matches!(name, "Bash" | "exec_command") || (name == "exec" && command(args).is_some());
        let script = matches!(name, "exec" | "functions.exec");
        let browser = matches!(name, "mcp__cua_repl__js" | "mcp__cua_repl.js");
        let cmd = command(args).and_then(|cmd| cmd.trim().lines().next());
        [
            args["toolSummary"].as_str(),
            args["tool_summary"].as_str(),
            args["description"].as_str().filter(|_| shell),
            if script {
                script_purpose(self.script(args))
            } else {
                None
            },
            args["title"].as_str().filter(|_| browser),
            args["toolAction"].as_str(),
        ]
        .into_iter()
        .flatten()
        .filter_map(|s| s.trim().lines().next())
        .map(str::trim)
        .find(|s| {
            !s.is_empty()
                && *s != self.name
                && Some(*s) != cmd
                && !s.eq_ignore_ascii_case("MCP tool result")
                && !s.contains(['{', '}', '`', '|', ';'])
                && !["&&", "=>", "$(", "tools.", "*** Begin Patch"]
                    .iter()
                    .any(|code| s.contains(code))
                && !s.chars().any(char::is_control)
        })
        .unwrap_or_default()
        .chars()
        .take(120)
        .collect()
    }
}

fn command(args: &Value) -> Option<&str> {
    ["command", "cmd", "CommandLine"]
        .iter()
        .find_map(|key| args[key].as_str())
}

// These are classifications, never excerpts. Only a recognizable command at
// the start of a call can determine its action.
fn command_activity(input: &str) -> &'static str {
    let mut words = input.split_whitespace();
    let program = words
        .next()
        .unwrap_or_default()
        .rsplit('/')
        .next()
        .unwrap_or_default();
    let command = words.next().unwrap_or_default();
    match (program, command) {
        ("python" | "python3", _) => "python",
        ("node" | "nodejs", _) => "script",
        ("cat" | "head" | "tail" | "less" | "bat", _) | ("sed", "-n") => "read",
        ("rg" | "grep" | "find" | "fd" | "ag", _) | ("git", "grep") => "search",
        ("ls" | "tree" | "pwd", _) => "list",
        ("git", "diff" | "show" | "log" | "status") => "changes",
        ("cargo" | "go" | "bun" | "npm" | "pnpm" | "yarn" | "dotnet", "test")
        | ("pytest" | "jest" | "vitest", _) => "test",
        ("cargo" | "go" | "bun" | "dotnet", "build") | ("make", _) => "build",
        ("npm" | "pnpm" | "bun", "run") => match words.next() {
            Some("build") => "build",
            Some("test") => "test",
            _ => "Bash",
        },
        _ => "Bash",
    }
}

fn script_purpose(script: &str) -> Option<&str> {
    script
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && !line.starts_with("// @exec:"))?
        .strip_prefix("// Purpose:")
}

fn script_activity(script: &str) -> &'static str {
    let prefix = &script[..script.floor_char_boundary(512)];
    if prefix.contains("tools.mcp__kite_acp__kite_session_title(") {
        "title"
    } else if prefix.contains("tools.apply_patch(") {
        "edit"
    } else if prefix.contains("tools.view_image(") {
        "image"
    } else if prefix.contains("tools.web__run(") {
        "web"
    } else if let Some((_, params)) = prefix.split_once("tools.exec_command(") {
        let cmd = params
            .trim_start()
            .strip_prefix('{')
            .map(str::trim_start)
            .and_then(|s| s.strip_prefix("cmd").or_else(|| s.strip_prefix("\"cmd\"")))
            .and_then(|s| s.trim_start().strip_prefix(':'))
            .and_then(|s| s.trim_start().strip_prefix(['"', '\'', '`']))
            .and_then(|s| s.split(['"', '\'', '`']).next());
        command_activity(cmd.unwrap_or_default())
    } else {
        "script"
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn call(name: &str, arguments: impl ToString) -> Tool {
        Tool {
            name: name.into(),
            arguments: arguments.to_string(),
            output: "private result".into(),
            ..Default::default()
        }
    }

    #[test]
    fn uses_human_purpose_and_preserves_inspectable_details() {
        let shell = call(
            "Bash",
            json!({"command":"cargo test --quiet","description":"验证会话恢复\ninternal note"}),
        );
        assert_eq!(shell.activity().summary, "验证会话恢复");
        assert_eq!(shell.activity().action, "test");
        assert!(shell.arguments.contains("cargo test --quiet"));
        assert_eq!(shell.output, "private result");
        let agy = call(
            "Run run_command",
            json!({"CommandLine":"git status","toolSummary":"检查未提交改动","toolAction":"Inspect"}),
        );
        assert_eq!(agy.activity().summary, "检查未提交改动");
        assert_eq!(agy.activity().action, "changes");
        let browser = call(
            "mcp__cua_repl__js",
            json!({"title":"查看移动端布局","code":"await tab.getState()"}),
        );
        assert_eq!(browser.activity().summary, "查看移动端布局");
        let description = "验".repeat(180);
        assert_eq!(
            call("Bash", json!({"description":description}))
                .activity()
                .summary
                .chars()
                .count(),
            120
        );
    }

    #[test]
    fn business_fields_are_not_activity_metadata() {
        let payload = json!({"subject":"跟进","description":"客户要求周五前提供内部报价","Description":"内部报价","title":"内部事项"});
        for name in [
            "TaskCreate",
            "TaskUpdate",
            "CreateIssue",
            "js",
            "other_cua_repl",
            "mcp__cua_repl__create",
            "mcp__other__Bash",
        ] {
            assert!(call(name, &payload).activity().summary.is_empty(), "{name}");
        }
        for text in ["内部报价".to_owned(), "内部报价".repeat(500)] {
            let message = json!({"type":"assistant","uuid":"a","message":{"content":[{
                "type":"tool_use","id":"t","name":"TaskCreate","input":{"subject":"跟进","description":text}
            }]}});
            let items = crate::parse_history("claude", message.to_string().as_bytes());
            let tool = items.iter().find_map(|item| item.tool()).unwrap();
            assert!(tool.activity().summary.is_empty());
            assert!(tool.arguments.contains(&text));
        }
    }

    #[test]
    fn codex_script_purpose_works_in_full_and_deferred_history() {
        let line = "// Purpose: 核对跨平台文案";
        let input = format!(
            "// @exec: {{\"yield_time_ms\":500}}\n{line}\ntext(await tools.exec_command({{cmd:'rg title'}}))"
        );
        for script in [
            call("exec", &input),
            call("exec", json!({"text":line})),
            call("functions.exec", json!({"code":input})),
        ] {
            assert_eq!(script.activity().summary, "核对跨平台文案");
        }
        assert_eq!(call("exec", &input).activity().action, "search");
    }

    #[test]
    fn unannotated_tools_only_publish_actions() {
        for (name, arguments, action) in [
            ("exec_command", r#"{"cmd":"cargo test -p private"}"#, "test"),
            ("Bash", r#"{"command":"cat /private"}"#, "read"),
            ("Bash", r#"{"command":"python3 /private.py"}"#, "python"),
            ("MCP Tool echo private", r#"{"text":"private"}"#, "MCP"),
            (
                "Run run_command",
                r#"{"CommandLine":"npm run build"}"#,
                "build",
            ),
            (
                "exec",
                r#"text(await tools.exec_command({cmd:"git diff"}))"#,
                "changes",
            ),
            ("exec", "await tools.apply_patch('private')", "edit"),
            ("exec", "const secret = 'private'", "script"),
            ("apply_patch", "*** Begin Patch\n+private", "edit"),
            (
                "mcp__notes__create",
                r#"{"title":"private","description":"private","text":"private"}"#,
                "MCP",
            ),
            (
                "custom",
                r#"{"cmd":"private","action":"private","text":"private","code":"private"}"#,
                "tool",
            ),
            ("Run printf private", "unparsed input", "tool"),
            (
                "Bash",
                r#"{"command":"echo private","description":"echo private"}"#,
                "Bash",
            ),
            (
                "Bash",
                r#"{"toolSummary":"await tools.exec_command({cmd:'private'})"}"#,
                "Bash",
            ),
        ] {
            let tool = call(name, arguments);
            assert_eq!(tool.activity().action, action, "{name}");
            assert!(tool.activity().summary.is_empty(), "{name}");
        }
    }
}
