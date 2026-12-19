#!/usr/bin/env python3

import functools
import ipaddress
import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote_plus


TOOL_NAMES = r"codex|openai|chatgpt|claude|anthropic|gemini|copilot|cursor"
ATTRIBUTION = re.compile(
    rf"co-authored-by:.{{0,80}}({TOOL_NAMES})"
    rf"|assisted-by:.{{0,80}}({TOOL_NAMES})"
    r"|noreply@(openai|chatgpt|anthropic)\.com"
    rf"|generated\s+(with|by)\s+[\[*_`]*(https?://)?(www\.)?({TOOL_NAMES})"
    r"|claude\.ai/code|claude\.com/(claude-)?code|chatgpt\.com/codex"
    r"|\]\(https?://(www\.)?(cursor\.(com|sh)|claude\.(ai|com)|chatgpt\.com)/?\)"
    r"|github\.com/features/copilot|copilot\.microsoft\.com|githubcopilot\.com"
    r"|\U0001f916|\\ud83e\\udd16",
    re.IGNORECASE | re.DOTALL,
)
# Cursor and Gemini are ordinary words, so they only count as a whole path segment.
TOOL_BRANCH = re.compile(
    r"(?:^|[/_.-])(codex|openai|chatgpt|claude|anthropic|copilot)(?:$|[/_.-])|(?:^|/)(cursor|gemini)(?:$|/)",
    re.IGNORECASE,
)
# Besides identity, these point git at config this hook never reads, which can set identity, aliases and push refspecs.
GIT_ENVIRONMENT = re.compile(
    r"GIT_(AUTHOR|COMMITTER)_(NAME|EMAIL|DATE)"
    r"|EMAIL|GIT_CONFIG(_GLOBAL|_SYSTEM|_COUNT|_PARAMETERS|_KEY_\d+|_VALUE_\d+)?|HOME|XDG_CONFIG_HOME",
    re.IGNORECASE,
)
ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\+?=")
VARIABLE = re.compile(r"\$\{(\w+)\}|\$(\w+)")
DECLARATIONS = {"declare", "export", "local", "readonly", "typeset"}
READ_ACTION = re.compile(r"(?i:fetch|get|list|read|search|view|find)(?:[_A-Z-]|$)")
OUTBOUND_MENTION = re.compile(r"(?<![\w.-])(git|gh|curl|wget)(?![\w.-])")
GIT_OUTBOUND = {"am", "apply", "cherry-pick", "commit", "notes", "push", "rebase", "revert", "send-email", "tag"}
GH_MUTATIONS = {
    "close",
    "comment",
    "create",
    "delete",
    "edit",
    "lock",
    "merge",
    "ready",
    "reopen",
    "review",
    "unlock",
    "update",
}
SHELLS = {"bash", "dash", "ksh", "sh", "zsh"}
KEYWORDS = {"!", "{", "do", "elif", "else", "if", "then", "until", "while"}
WRAPPERS = {
    "builtin": set(),
    "command": set(),
    "env": {"-C", "-P", "-S", "-u", "--chdir", "--split-string", "--unset"},
    "exec": {"-a"},
    "nice": {"-n", "--adjustment"},
    "nohup": set(),
    "sudo": {"-C", "-D", "-g", "-h", "-p", "-r", "-t", "-U", "-u"},
    "time": set(),
    "timeout": {"-k", "-s", "--kill-after", "--signal"},
}
# Deep enough for any real script; bounded so crafted nesting cannot exhaust the stack.
MAX_DEPTH = 20
GUARD = Path(__file__).resolve()
POLICY_PATHS = {GUARD, (GUARD.parents[2] / "sbx/codex-kit/files/home/.codex/AGENTS.md").resolve()}


def block(reason):
    print(f"Blocked: {reason}", file=sys.stderr)
    raise SystemExit(2)


def contains_attribution(value):
    return bool(ATTRIBUTION.search(value))


def git_environment(word):
    return bool(GIT_ENVIRONMENT.fullmatch(word.split("=", 1)[0]))


def is_read_tool(tool):
    name = tool.split("__", 2)[-1] if tool.startswith("mcp__") else tool.removeprefix("app__")
    return bool(READ_ACTION.match(name))


def is_policy_path(path, cwd):
    candidate = Path(path).expanduser()
    if not candidate.is_absolute():
        candidate = Path(cwd) / candidate
    return candidate.resolve() in POLICY_PATHS


def patch_sections(patch):
    headers = list(
        re.finditer(r"^\*\*\* (?:Add|Update|Delete) File: (.+)$", patch, re.MULTILINE)
    )
    sections = []
    for index, header in enumerate(headers):
        end = headers[index + 1].start() if index + 1 < len(headers) else len(patch)
        section = patch[header.start() : end]
        moved = re.search(r"^\*\*\* Move to: (.+)$", section, re.MULTILINE)
        path = moved.group(1).strip() if moved else header.group(1).strip()
        added = "\n".join(line[1:] for line in section.splitlines() if line.startswith("+"))
        sections.append((path, added))
    return sections


def scan_file_write(tool_input, cwd):
    if not isinstance(tool_input, dict):
        if contains_attribution(json.dumps(tool_input, ensure_ascii=False)):
            block("file content contains prohibited tool attribution")
        return

    path = str(tool_input.get("file_path") or tool_input.get("path") or "")
    patch = str(
        tool_input.get("patch")
        or tool_input.get("command")
        or tool_input.get("input")
        or ""
    )
    if patch and "*** Begin Patch" in patch:
        sections = patch_sections(patch)
        if not sections:
            if contains_attribution(patch):
                block("patch content contains prohibited tool attribution")
            return
        for section_path, added in sections:
            if not is_policy_path(section_path, cwd) and contains_attribution(added):
                block(f"added lines for {section_path} contain prohibited tool attribution")
        return

    if not is_policy_path(path, cwd) and contains_attribution(
        json.dumps(tool_input, ensure_ascii=False)
    ):
        block("file content contains prohibited tool attribution")


def parse_js_string(source, start):
    quote = source[start]
    if quote not in "'\"`":
        block("wrapped tool input is not a static string")

    escapes = {
        "b": "\b",
        "f": "\f",
        "n": "\n",
        "r": "\r",
        "t": "\t",
        "v": "\v",
        "0": "\0",
    }
    value = []
    index = start + 1
    while index < len(source):
        character = source[index]
        if character == quote:
            return "".join(value), index + 1
        if quote == "`" and character == "$" and index + 1 < len(source) and source[index + 1] == "{":
            block("wrapped tool input uses dynamic template interpolation")
        if character != "\\":
            value.append(character)
            index += 1
            continue
        if index + 1 >= len(source):
            block("wrapped tool input contains an incomplete string escape")
        escaped = source[index + 1]
        if escaped in "\n\r":
            index += 2
            if escaped == "\r" and index < len(source) and source[index] == "\n":
                index += 1
            continue
        if escaped == "x":
            digits = source[index + 2 : index + 4]
            if len(digits) != 2 or not all(character in "0123456789abcdefABCDEF" for character in digits):
                block("wrapped tool input contains an invalid hexadecimal escape")
            value.append(chr(int(digits, 16)))
            index += 4
            continue
        if escaped == "u":
            if index + 2 < len(source) and source[index + 2] == "{":
                end = source.find("}", index + 3)
                digits = source[index + 3 : end] if end != -1 else ""
                if not digits or not all(character in "0123456789abcdefABCDEF" for character in digits):
                    block("wrapped tool input contains an invalid Unicode escape")
                value.append(chr(int(digits, 16)))
                index = end + 1
                continue
            digits = source[index + 2 : index + 6]
            if len(digits) != 4 or not all(character in "0123456789abcdefABCDEF" for character in digits):
                block("wrapped tool input contains an invalid Unicode escape")
            value.append(chr(int(digits, 16)))
            index += 6
            continue
        value.append(escapes.get(escaped, escaped))
        index += 2
    block("wrapped tool input contains an unterminated string")


def wrapped_calls(source):
    calls = []
    references = []
    dynamic = False
    pattern = re.compile(r"\btools\.([A-Za-z_$][A-Za-z0-9_$]*)")
    index = 0
    while index < len(source):
        if source[index] in "'\"`":
            _, index = parse_js_string(source, index)
            continue
        if source.startswith("//", index):
            newline = source.find("\n", index + 2)
            index = len(source) if newline == -1 else newline + 1
            continue
        if source.startswith("/*", index):
            end = source.find("*/", index + 2)
            if end == -1:
                block("wrapped tool script contains an unterminated comment")
            index = end + 2
            continue
        if source.startswith("tools", index) and re.match(r"tools\s*\[", source[index:]):
            dynamic = True
        match = pattern.match(source, index)
        if not match:
            index += 1
            continue
        tool = match.group(1)
        if tool in {"exec_command", "apply_patch"}:
            references.append(tool)
        open_paren = match.end()
        while open_paren < len(source) and source[open_paren].isspace():
            open_paren += 1
        if open_paren >= len(source) or source[open_paren] != "(":
            index = match.end()
            continue
        depth = 1
        cursor = open_paren + 1
        start = cursor
        while cursor < len(source) and depth:
            character = source[cursor]
            if character in "'\"`":
                _, cursor = parse_js_string(source, cursor)
                continue
            if source.startswith("//", cursor):
                newline = source.find("\n", cursor + 2)
                cursor = len(source) if newline == -1 else newline + 1
                continue
            if source.startswith("/*", cursor):
                end = source.find("*/", cursor + 2)
                if end == -1:
                    block(f"wrapped {tool} call contains an unterminated comment")
                cursor = end + 2
                continue
            if character == "(":
                depth += 1
            elif character == ")":
                depth -= 1
                if depth == 0:
                    calls.append((tool, source[start:cursor]))
                    break
            cursor += 1
        if depth:
            block(f"wrapped {tool} call is not balanced")
        index = open_paren + 1
    return calls, references, dynamic


def js_property_string(arguments, name):
    match = re.search(
        rf"(?:^|[,{{])\s*(?:{re.escape(name)}|['\"]{re.escape(name)}['\"])\s*:\s*",
        arguments,
    )
    if not match or match.end() >= len(arguments):
        block(f"wrapped tool call has no static {name} property")
    return parse_js_string(arguments, match.end())[0]


def js_strings(source):
    values = []
    index = 0
    while index < len(source):
        if source[index] in "'\"`":
            value, index = parse_js_string(source, index)
            values.append(value)
        else:
            index += 1
    return values


def static_js_data(source):
    if "..." in source:
        return False
    parts = []
    index = 0
    while index < len(source):
        if source[index] in "'\"`":
            _, index = parse_js_string(source, index)
            parts.append("")
        else:
            parts.append(source[index])
            index += 1
    remainder = "".join(parts)
    remainder = re.sub(r"\b[A-Za-z_$][A-Za-z0-9_$]*\s*:", "", remainder)
    remainder = re.sub(r"\b(?:true|false|null)\b", "", remainder)
    remainder = re.sub(r"-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?", "", remainder)
    return not re.search(r"[^\s{}\[\],:]", remainder)


def scan_wrapped(source, cwd):
    calls, references, dynamic = wrapped_calls(source)
    if dynamic:
        block("wrapped tool selection cannot be inspected safely")

    guarded = {"exec_command", "apply_patch"}
    direct = [name for name, _ in calls if name in guarded]
    if len(references) != len(direct):
        block("wrapped command or patch call is not directly inspectable")

    for tool, arguments in calls:
        if tool == "exec_command":
            scan_script(js_property_string(arguments, "cmd"), cwd)
        elif tool == "apply_patch":
            stripped = arguments.lstrip()
            if not stripped:
                block("wrapped patch input is empty")
            patch = parse_js_string(stripped, 0)[0]
            scan_file_write({"command": patch}, cwd)
        elif tool.startswith(("mcp__", "app__")):
            values = js_strings(arguments)
            lower_tool = tool.lower()
            if any(name in lower_tool for name in ("create_branch", "update_ref")) and any(
                TOOL_BRANCH.search(value) for value in values
            ):
                block("tool names are forbidden in branch names")
            if not is_read_tool(tool) and not static_js_data(arguments):
                block("outbound wrapped tool input cannot be inspected safely")
            scan_external_tool(tool, {"values": values})


def closing_quote(script, start):
    quote = script[start]
    escapes = quote == '"' or script[start - 1 : start] == "$"
    cursor = start + 1
    while cursor < len(script) and script[cursor] != quote:
        cursor += 2 if escapes and script[cursor] == "\\" else 1
    return min(cursor + 1, len(script))


def substitution_end(script, start):
    depth = 1
    cursor = start
    while cursor < len(script):
        character = script[cursor]
        if character in "'\"":
            cursor = closing_quote(script, cursor)
            continue
        if character == "\\":
            cursor += 2
            continue
        if character == "(":
            depth += 1
        elif character == ")":
            depth -= 1
            if depth == 0:
                return cursor + 1
        cursor += 1
    return len(script)


def strip_script(script):
    text = []
    bodies = []
    substitutions = []
    pending = []
    boundary = True
    index = 0
    length = len(script)
    while index < length:
        character = script[index]
        if character == "\n":
            text.append(";")
            index += 1
            boundary = True
            for delimiter, tabs, expands in pending:
                lines = []
                while index < length:
                    end = script.find("\n", index)
                    end = length if end == -1 else end
                    line = script[index:end]
                    index = end + 1
                    if (line.lstrip("\t") if tabs else line) == delimiter:
                        break
                    lines.append(line)
                bodies.append(("\n".join(lines), expands))
            pending = []
        elif character == "\\":
            if script[index + 1 : index + 2] != "\n":
                text.append(script[index : index + 2])
                boundary = False
            index += 2
        elif character == "#" and boundary:
            end = script.find("\n", index)
            index = length if end == -1 else end
        elif character == "'":
            end = closing_quote(script, index)
            text.append(script[index:end])
            index = end
            boundary = False
        elif character == '"':
            cursor = index + 1
            while cursor < length and script[cursor] != '"':
                if script[cursor] == "\\":
                    cursor += 2
                elif script.startswith("$(", cursor):
                    end = substitution_end(script, cursor + 2)
                    substitutions.append(script[cursor + 2 : end - 1])
                    cursor = end
                elif script[cursor] == "`":
                    end = script.find("`", cursor + 1)
                    end = length if end == -1 else end
                    substitutions.append(script[cursor + 1 : end])
                    cursor = end + 1
                else:
                    cursor += 1
            end = min(cursor + 1, length)
            text.append(script[index:end])
            index = end
            boundary = False
        elif character == "`":
            # An unquoted backtick starts a command of its own.
            text.append(";")
            index += 1
            boundary = True
        elif script.startswith(("((", "$[", "${"), index):
            # Arithmetic and parameter expansion can contain "<<" that is not a heredoc.
            opening = script[index + 1] if character == "$" else "("
            closing = {"(": ")", "[": "]", "{": "}"}[opening]
            depth = 0
            cursor = index
            while cursor < length:
                if script[cursor] == opening:
                    depth += 1
                elif script[cursor] == closing:
                    depth -= 1
                    if depth == 0:
                        cursor += 1
                        break
                cursor += 1
            text.append(script[index:cursor].replace("\n", ";"))
            index = cursor
            boundary = False
        elif script.startswith("<<<", index):
            text.append("<<<")
            index += 3
            boundary = True
        elif script.startswith("<<", index):
            cursor = index + 2
            tabs = script.startswith("-", cursor)
            cursor += tabs
            while cursor < length and script[cursor] in " \t":
                cursor += 1
            delimiter = []
            expands = True
            while cursor < length and script[cursor] not in " \t\n;&|()<>":
                if script[cursor] in "'\"":
                    end = closing_quote(script, cursor)
                    delimiter.append(script[cursor + 1 : end - 1])
                    expands = False
                    cursor = end
                elif script[cursor] == "\\":
                    delimiter.append(script[cursor + 1 : cursor + 2])
                    expands = False
                    cursor += 2
                else:
                    delimiter.append(script[cursor])
                    cursor += 1
            if not delimiter:
                text.append("<<")
                index += 2
                boundary = True
                continue
            pending.append(("".join(delimiter), tabs, expands))
            text.append(script[index:cursor])
            index = cursor
            boundary = False
        else:
            text.append(character)
            boundary = character in " \t;&|()<>"
            index += 1
    return "".join(text), bodies, substitutions


def expand_braces(word):
    pending = [word]
    expanded = []
    while pending:
        current = pending.pop()
        alternatives = []
        for start, character in enumerate(current):
            if character != "{":
                continue
            depth = 0
            bounds = [start]
            for end in range(start, len(current)):
                if current[end] == "{":
                    depth += 1
                elif current[end] == "}":
                    depth -= 1
                    if depth == 0:
                        break
                elif current[end] == "," and depth == 1:
                    bounds.append(end)
            if depth == 0 and len(bounds) > 1:
                bounds.append(end)
                alternatives = [
                    current[:start] + current[left + 1 : right] + current[end + 1 :]
                    for left, right in zip(bounds, bounds[1:])
                ]
                break
        if alternatives:
            pending.extend(reversed(alternatives))
        else:
            expanded.append(current)
        # Nested groups multiply; past this size the word is crafted, not a real command.
        if len(pending) + len(expanded) > 1000:
            block("brace expansion is too large to inspect safely")
    return expanded


def parse_script(script):
    text, bodies, substitutions = strip_script(script)
    mentioned = bool(OUTBOUND_MENTION.search(re.sub(r"[\"'\\]", "", text)))
    if mentioned and any(contains_attribution(body) for body, _ in bodies):
        block("heredoc content contains prohibited tool attribution")
    try:
        lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|()")
        lexer.whitespace_split = True
        lexer.commenters = ""
        tokens = list(lexer)
    except ValueError as error:
        # Prose with a stray apostrophe is harmless unless it could reach git or the network.
        if mentioned:
            block(f"shell command could not be parsed safely: {error}")
        tokens = []

    segments = []
    current = []
    for token in tokens:
        if token and all(character in ";&|()" for character in token):
            if current:
                segments.append(current)
                current = []
        else:
            current.append(token)
    if current:
        segments.append(current)
    return segments, bodies, substitutions


def read_input_file(path, cwd):
    candidate = Path(path)
    if not candidate.is_absolute():
        candidate = Path(cwd) / candidate
    try:
        return candidate.read_text()
    except (OSError, UnicodeError) as error:
        block(f"outbound content file could not be inspected: {candidate}: {error}")


def option_values(arguments, options):
    values = []
    for index, argument in enumerate(arguments):
        if argument in options:
            if index + 1 < len(arguments):
                values.append(arguments[index + 1])
            continue
        for option in options:
            if option.startswith("--") and argument.startswith(option + "="):
                values.append(argument[len(option) + 1 :])
            elif len(option) == 2 and argument.startswith(option) and len(argument) > 2:
                values.append(argument[2:].removeprefix("="))
    return values


def scan_files(paths, cwd):
    for path in paths:
        if path == "-":
            block("outbound content from stdin cannot be inspected safely")
        if contains_attribution(read_input_file(path, cwd)):
            block(f"outbound content file contains prohibited tool attribution: {path}")


def check_config_key(key):
    key = key.lower()
    if key in {"user.name", "user.email"} or key.startswith(("author.", "committer.")):
        block("Git author or committer identity overrides are forbidden")
    if key == "include.path" or (key.startswith("includeif.") and key.endswith(".path")):
        block("Git config includes cannot be inspected safely")


def git_context(arguments, cwd):
    repo = Path(cwd)
    options_with_values = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env"}
    global_flags = {
        "-v",
        "--version",
        "-h",
        "--help",
        "-p",
        "--paginate",
        "-P",
        "--no-pager",
        "--html-path",
        "--man-path",
        "--info-path",
        "--no-replace-objects",
        "--no-lazy-fetch",
        "--no-optional-locks",
        "--no-advice",
        "--bare",
        "--literal-pathspecs",
        "--glob-pathspecs",
        "--noglob-pathspecs",
        "--icase-pathspecs",
    }
    index = 0
    while index < len(arguments):
        argument = arguments[index]
        option = argument.split("=", 1)[0]
        if option in options_with_values:
            if "=" in argument:
                value = argument.split("=", 1)[1]
            elif index + 1 < len(arguments):
                value = arguments[index + 1]
                index += 1
            else:
                block(f"Git global option requires a value: {option}")
            if "$" in value or "`" in value:
                block("Git global option values cannot be inspected safely")
            if option == "-C":
                candidate = Path(value)
                repo = candidate if candidate.is_absolute() else repo / candidate
            if option in {"-c", "--config-env"}:
                key = value.split("=", 1)[0].lower()
                check_config_key(key)
                if key.startswith("alias."):
                    block("Git alias overrides cannot be inspected safely")
                if key.startswith("remote.") and key.endswith((".push", ".mirror")):
                    block("Git push refspec and mirror overrides are forbidden")
            index += 1
        elif option == "--exec-path" or option == "--list-cmds":
            index += 1
        elif argument in global_flags:
            index += 1
        elif argument.startswith("-"):
            block(f"Git global option cannot be inspected safely: {argument}")
        else:
            if "$" in argument or "`" in argument:
                block("Git subcommand cannot be inspected safely")
            return repo, argument, arguments[index + 1 :]
    return repo, "", []


def branch_names(command, arguments):
    if command == "branch":
        positionals = [argument for argument in arguments if not argument.startswith("-")]
        short = {
            flag
            for argument in arguments
            if argument.startswith("-") and not argument.startswith("--")
            for flag in argument[1:]
        }
        long = [argument[2:].split("=", 1)[0] for argument in arguments if argument.startswith("--")]

        def mode(letters, names):
            return bool(short & set(letters)) or any(
                option.startswith(name) for name in long if name for option in names
            )

        if mode("mMcC", ("move", "copy")):
            return positionals[-1:]
        listing = (
            "delete", "list", "all", "remotes", "show-current", "edit-description", "set-upstream-to",
            "unset-upstream", "contains", "no-contains", "merged", "no-merged", "points-at", "verbose",
        )
        if mode("dDlarvu", listing):
            return []
        return positionals[:1]
    if command in {"checkout", "switch"}:
        return option_values(arguments, {"-b", "-B", "-c", "-C", "--orphan", "--create", "--force-create"})
    if command == "push":
        return [refspec.lstrip("+").split(":", 1)[-1] for refspec in parse_push(arguments)[2]]
    return []


def run_git(repo, *arguments):
    # Repo config is writable by the agent, so the hook's own git calls switch off settings that run programs.
    overrides = [
        "core.fsmonitor=false",
        "core.hooksPath=/dev/null",
        "log.showSignature=false",
        "diff.external=",
        "diff.submodule=short",
        "protocol.file.allow=never",
    ]
    return subprocess.run(
        ["git", "--no-pager", *(flag for value in overrides for flag in ("-c", value)), "-C", str(repo), *arguments],
        capture_output=True,
        text=True,
        check=False,
        # Lazy fetch would run the repo's upload-pack or ssh command; replace refs and grafts would show
        # git log different commits from the ones push sends.
        env={**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": "/dev/null"},
    )


def git_output(repo, *arguments):
    result = run_git(repo, *arguments)
    return result.stdout.strip() if result.returncode == 0 else ""


def push_remote(repo, requested):
    remotes = git_output(repo, "remote").splitlines()
    if requested:
        if requested in remotes:
            return requested
        for remote in remotes:
            if requested == git_output(repo, "remote", "get-url", remote):
                return remote
        return ""

    branch = git_output(repo, "symbolic-ref", "--quiet", "--short", "HEAD")
    candidates = []
    if branch:
        candidates.extend(
            (
                git_output(repo, "config", "--get", f"branch.{branch}.pushRemote"),
                git_output(repo, "config", "--get", "remote.pushDefault"),
                git_output(repo, "config", "--get", f"branch.{branch}.remote"),
            )
        )
    candidates.extend(remotes if len(remotes) == 1 else [])
    return next((candidate for candidate in candidates if candidate), "")


def local_branches(repo):
    output = git_output(repo, "for-each-ref", "--format=%(refname)", "refs/heads")
    return output.splitlines() if output else []


def matching_branches(repo, remote):
    if not remote:
        return local_branches(repo)
    remote_names = {
        ref.removeprefix(f"refs/remotes/{remote}/")
        for ref in git_output(
            repo, "for-each-ref", "--format=%(refname)", f"refs/remotes/{remote}"
        ).splitlines()
    }
    return [
        ref
        for ref in local_branches(repo)
        if ref.removeprefix("refs/heads/") in remote_names
    ]


def parse_push(arguments):
    options_with_values = {"--exec", "--push-option", "--receive-pack", "--repo", "-o"}
    flags = set()
    positionals = []
    repository_option = ""
    index = 0
    while index < len(arguments):
        argument = arguments[index]
        option = argument.split("=", 1)[0]
        if option in options_with_values:
            flags.add(option)
            if option == "--repo":
                repository_option = (
                    argument.split("=", 1)[1]
                    if "=" in argument
                    else arguments[index + 1] if index + 1 < len(arguments) else ""
                )
            index += 1 if "=" in argument else 2
        elif argument.startswith("-"):
            flags.add(option)
            index += 1
        else:
            positionals.append(argument)
            index += 1

    requested_remote = repository_option or (positionals[0] if positionals else "")
    refspecs = positionals if repository_option else positionals[1:] if positionals else []
    return flags, requested_remote, refspecs


def push_scope(repo, flags, remote, refspecs):
    if "--delete" in flags:
        return [], []

    commits = []
    tags = []
    if "--all" in flags or "--branches" in flags:
        commits = local_branches(repo)
    elif refspecs:
        if refspecs[0] == "tag" and len(refspecs) >= 2:
            tag = f"refs/tags/{refspecs[1]}"
            commits = [tag]
            tags = [tag]
        else:
            for refspec in refspecs:
                source = refspec.lstrip("+").split(":", 1)[0]
                if not source:
                    continue
                commits.append(source)
                resolved = git_output(repo, "rev-parse", "--symbolic-full-name", source)
                if resolved.startswith("refs/tags/"):
                    tags.append(resolved)
    else:
        mode = git_output(repo, "config", "--get", "push.default") or "simple"
        if mode == "matching":
            commits = matching_branches(repo, remote)
        elif mode != "nothing":
            commits = ["HEAD"]

    if "--tags" in flags:
        tag_refs = git_output(repo, "for-each-ref", "--format=%(refname)", "refs/tags")
        tags.extend(tag_refs.splitlines() if tag_refs else [])
        commits.extend(tag_refs.splitlines() if tag_refs else [])
    if "--follow-tags" in flags:
        for commit in commits or ["HEAD"]:
            tag_refs = git_output(repo, "tag", "--merged", commit)
            tags.extend(f"refs/tags/{tag}" for tag in tag_refs.splitlines() if tag)
    return list(dict.fromkeys(commits)), list(dict.fromkeys(tags))


def network_remotes(repo):
    names = []
    for name in git_output(repo, "remote").splitlines():
        # get-url applies insteadOf, which could otherwise dress a local path up as a network URL.
        url = git_output(repo, "remote", "get-url", name)
        match = re.match(r"(?:https?|ssh|git)://(?:[^@/]*@)?(\[[^\]/]+\]|[^/:]+)", url) or re.match(
            r"(?:[^@/]+@)?(\[[^\]/]+\]|[^/:\[\]]+):(?!//)", url
        )
        if not match:
            continue
        host = match[1].strip("[]").lower()
        try:
            loopback = ipaddress.ip_address(host).is_loopback or host == "0.0.0.0"
        except ValueError:
            loopback = host == "localhost"
        if not loopback:
            names.append(name)
    return names


def scan_push_history(repo, arguments):
    flags, requested_remote, refspecs = parse_push(arguments)
    # Each refspec costs a git call, and the hook must finish inside Codex's 30 second timeout.
    if len(refspecs) > 256:
        block(f"a push naming {len(refspecs)} refspecs is too large to inspect; push at most 256 at a time")
    remote = push_remote(repo, requested_remote)
    if remote:
        if git_output(repo, "config", "--bool", "--get", f"remote.{remote}.mirror") == "true":
            block("force and mirror pushes are forbidden")
        configured = git_output(repo, "config", "--get-all", f"remote.{remote}.push").splitlines()
        if not refspecs and any(refspec.startswith("+") for refspec in configured):
            block("force and mirror pushes are forbidden")
    commits, tags = push_scope(repo, flags, remote, refspecs)
    if not commits and not tags:
        return

    log_arguments = ["log", *commits]
    published = [name for name in network_remotes(repo) if name != remote]
    if remote or published:
        log_arguments.append("--not")
        log_arguments.extend(f"--remotes={name}" for name in [remote, *published] if name)
    log_arguments.append("--format=%an%x1f%ae%x1f%cn%x1f%ce%x1f%B%x1e")
    log = run_git(repo, *log_arguments)
    tag_messages = ""
    if tags:
        tag_result = run_git(repo, "for-each-ref", "--format=%(contents)", *tags)
        if tag_result.returncode != 0:
            block(f"Git tag scope could not be inspected safely: {repo}")
        tag_messages = tag_result.stdout
    if log.returncode != 0:
        block(f"Git push scope could not be inspected safely: {repo}")
    identity = (
        git_output(repo, "config", "--get", "user.name"),
        git_output(repo, "config", "--get", "user.email"),
    )
    for record in log.stdout.split("\x1e"):
        fields = record.lstrip("\n").split("\x1f", 4)
        if len(fields) == 5 and (tuple(fields[:2]) != identity or tuple(fields[2:4]) != identity):
            block(
                "a commit selected for push has an author or committer other than the configured "
                "user.name and user.email"
            )
    if contains_attribution(log.stdout) or contains_attribution(tag_messages):
        block("a commit or tag selected for push contains prohibited tool attribution")


@functools.cache
def git_aliases(repo):
    output = run_git(repo, "config", "--null", "--get-regexp", r"^alias\.").stdout
    return dict(entry.split("\n", 1) for entry in output.split("\0") if "\n" in entry)


def scan_alias(name, expansion, arguments, repo, env_override, depth, seen_aliases):
    if expansion.startswith("!"):
        scan_script(expansion[1:] + " " + shlex.join(arguments), str(repo), depth + 1)
        return
    try:
        alias_arguments = shlex.split(expansion)
    except ValueError as error:
        block(f"Git alias could not be inspected safely: {name}: {error}")
    scan_git(alias_arguments + arguments, str(repo), env_override, depth, seen_aliases)


def scan_git(arguments, cwd, env_override, depth, seen_aliases=None):
    repo, command, command_arguments = git_context(arguments, cwd)
    seen_aliases = set() if seen_aliases is None else seen_aliases
    if env_override or any("=" in argument and git_environment(argument) for argument in arguments):
        block("Git identity or config overrides through the environment are forbidden")

    if command == "commit":
        # Git accepts any unambiguous prefix of a long option.
        long = [argument[2:].split("=", 1)[0] for argument in command_arguments if argument[:2] == "--"]
        long = [name for name in long if name]
        # --author only overrides identity on commit; on log/shortlog it is a
        # read-only filter. An alias for commit reaches this via expansion below.
        if any("author".startswith(name) for name in long):
            block("Git author or committer identity overrides are forbidden")
        reuse = any(
            len(name) >= 3 and ("reuse-message".startswith(name) or "reedit-message".startswith(name))
            for name in long
        )
        for argument in command_arguments:
            if argument.startswith("-") and argument[:2] != "--":
                for flag in argument[1:]:
                    reuse = reuse or flag in "Cc"
                    if flag in "CcmFtSu":
                        break
        if reuse and not any(len(name) >= 3 and "reset-author".startswith(name) for name in long):
            block("reusing another commit's authorship is forbidden; add --reset-author")

    if command == "config":
        for index, argument in enumerate(command_arguments[:-1]):
            value = command_arguments[index + 1]
            if value.startswith("-"):
                continue
            key = argument.lower()
            check_config_key(key)
            if key.startswith("remote.") and (
                (key.endswith(".push") and value.startswith("+"))
                or (key.endswith(".mirror") and value.lower() in {"true", "yes", "on", "1"})
            ):
                block("force and mirror pushes are forbidden")
            # Aliases are read before this write lands, so a later command in the same call would use it unseen.
            if key.startswith("alias."):
                scan_alias(key, value, [], repo, env_override, depth, seen_aliases)

    # A push mirror force-updates every ref, and it does not exist yet when a later push in this call is checked.
    if command == "remote" and command_arguments[:1] == ["add"]:
        for argument in command_arguments[1:]:
            name, _, mode = argument[2:].partition("=")
            if argument[:2] == "--" and len(name) >= 2 and "mirror".startswith(name) and mode != "fetch":
                block("force and mirror pushes are forbidden")

    if command == "rebase":
        for script in option_values(command_arguments, {"-x", "--exec"}):
            scan_script(script, str(repo), depth + 1)

    expansion = git_aliases(str(repo)).get(f"alias.{command.lower()}")
    if command and expansion and command not in seen_aliases:
        seen_aliases.add(command)
        scan_alias(command, expansion, command_arguments, repo, env_override, depth, seen_aliases)
        return

    for branch in branch_names(command, command_arguments):
        if TOOL_BRANCH.search(branch):
            block("tool names are forbidden in branch names")

    if command in {"push", "send-pack"}:
        if any("$" in argument or "`" in argument for argument in command_arguments):
            block("Git push arguments cannot be inspected safely")
        long = [argument[2:].split("=", 1)[0] for argument in command_arguments if argument[:2] == "--"]
        if any(
            argument.startswith("+")
            or (argument.startswith("-") and not argument.startswith("--") and "f" in argument[1:])
            for argument in command_arguments
        ) or any(
            name.startswith("force") or "force".startswith(name) or "mirror".startswith(name)
            for name in long
            if name
        ):
            block("force and mirror pushes are forbidden")
        if command == "push":
            scan_push_history(repo, command_arguments)

    if command in GIT_OUTBOUND:
        if command in {"commit", "notes", "tag"} and any(
            "$(" in argument or "`" in argument for argument in command_arguments
        ):
            block("Git metadata substitution cannot be inspected safely")
        if contains_attribution(" ".join(command_arguments)):
            block("Git command contains prohibited tool attribution")
        scan_files(option_values(command_arguments, {"-F", "--file"}), str(repo))


def gh_is_mutation(arguments):
    if not arguments:
        return False
    if arguments[0] == "api":
        method = ""
        for index, argument in enumerate(arguments):
            if argument in {"-X", "--method"} and index + 1 < len(arguments):
                method = arguments[index + 1].upper()
            elif argument.startswith("--method="):
                method = argument.split("=", 1)[1].upper()
        return method not in {"", "GET"} or any(
            argument in {"-f", "-F", "--field", "--raw-field", "--input"}
            or argument.startswith(("-f=", "-F=", "--field=", "--raw-field=", "--input="))
            for argument in arguments
        )
    return any(argument in GH_MUTATIONS for argument in arguments[:3])


def scan_gh(arguments, cwd):
    if arguments and arguments[0] == "alias" and any(
        argument in {"set", "import"} for argument in arguments[1:3]
    ):
        block("gh alias creation is forbidden; run the underlying gh command directly")
    if arguments[:2] == ["repo", "sync"] and any(
        argument == "--force" or argument.lower() in {"--force=true", "--force=1"} for argument in arguments
    ):
        block("force-syncing a repository overwrites its history; this is forbidden")
    if not gh_is_mutation(arguments):
        return
    text = " ".join(arguments)
    if "$(" in text or "`" in text:
        block("outbound GitHub content substitution cannot be inspected safely")
    if contains_attribution(text):
        block("GitHub command contains prohibited tool attribution")

    api = arguments[0] == "api"
    branches = []
    if arguments[:2] == ["pr", "create"]:
        branches = [head.rsplit(":", 1)[-1] for head in option_values(arguments, {"--head", "-H"})]
    elif api:
        for field in option_values(arguments, {"-f", "-F", "--field", "--raw-field"}):
            key, _, value = field.partition("=")
            if key in {"ref", "new_name"}:
                branches.append(value)
    if any(TOOL_BRANCH.search(branch) for branch in branches):
        block("tool names are forbidden in branch names")

    paths = option_values(arguments, {"--body-file", "--notes-file", "--file", "--input"})
    # gh api reads a file only for "-F key=@path"; elsewhere -F is --body-file.
    if api:
        fields = option_values(arguments, {"-F", "--field"})
        paths += [field.split("=@", 1)[1] for field in fields if "=@" in field]
    else:
        paths += option_values(arguments, {"-F"})
    scan_files(paths, cwd)


def scan_http(arguments, cwd):
    if contains_attribution(" ".join(arguments)):
        block("outbound HTTP command contains prohibited tool attribution")
    data_options = {"-d", "--data", "--data-binary", "--data-ascii", "--data-urlencode", "-F", "--form", "-T", "--upload-file"}
    file_options = {"--post-file", "--body-file"}
    for index, argument in enumerate(arguments):
        value = None
        forced_file = False
        if argument in file_options and index + 1 < len(arguments):
            value, forced_file = arguments[index + 1], True
        elif argument in data_options and index + 1 < len(arguments):
            value = arguments[index + 1]
        else:
            for option in file_options:
                if argument.startswith(option + "="):
                    value, forced_file = argument.split("=", 1)[1], True
            for option in data_options:
                if argument.startswith(option + "="):
                    value = argument.split("=", 1)[1]
        if value is None:
            continue
        path = value if forced_file else None
        if path is None and "=@" in value:
            path = value.split("=@", 1)[1]
        elif path is None and value.startswith("@"):
            path = value[1:]
        if not path:
            continue
        candidate = Path(path)
        if not candidate.is_absolute():
            candidate = Path(cwd) / candidate
        try:
            content = candidate.read_text()
        except (OSError, UnicodeError):
            # An unreadable or binary upload target is not inspectable text;
            # inline attribution is already caught above.
            continue
        if contains_attribution(content):
            block(f"outbound content file contains prohibited tool attribution: {path}")


def scan_script(script, cwd, depth=0):
    if depth > MAX_DEPTH:
        block("shell command nesting is too deep to inspect safely")
    segments, bodies, substitutions = parse_script(script)
    for body, expands in bodies:
        if expands and ("$(" in body or "`" in body):
            scan_script(body, cwd, depth + 1)
    for substitution in substitutions:
        scan_script(substitution, cwd, depth + 1)
    exported = any(
        DECLARATIONS & set(segment) and any(git_environment(word) for word in segment) for segment in segments
    )

    current_cwd = Path(cwd)
    variables = {}
    for segment in segments:
        words = []
        for word in segment:
            expanded = VARIABLE.sub(lambda match: variables.get(match[1] or match[2], match[0]), word)
            words.extend(expanded.split() if VARIABLE.fullmatch(word) else expand_braces(expanded))
        segment = words

        index = 0
        override = exported
        assignments = []
        while index < len(segment):
            word = segment[index]
            wrapper = Path(word).name
            if word in KEYWORDS:
                index += 1
            elif word == "function":
                index += 2
            elif word in {"case", "for", "select"}:
                index = len(segment)
            elif ASSIGNMENT.match(word):
                override = override or git_environment(word)
                assignments.append(word)
                index += 1
            elif wrapper in WRAPPERS:
                index += 1
                while index < len(segment) and segment[index].startswith("-") and segment[index] != "-":
                    option = segment[index]
                    index += 1
                    if option == "--":
                        break
                    if wrapper == "env" and option.startswith(("-S", "--split-string")):
                        if option in {"-S", "--split-string"}:
                            value = segment[index] if index < len(segment) else ""
                            index += 1
                        else:
                            value = option.split("=", 1)[1] if option.startswith("--") else option[2:]
                        try:
                            segment = shlex.split(value) + segment[index:]
                        except ValueError as error:
                            block(f"env -S command could not be parsed safely: {error}")
                        index = 0
                        break
                    if option in WRAPPERS[wrapper]:
                        index += 1
                if wrapper == "timeout":
                    index += 1
            else:
                break

        declaration = index < len(segment) and segment[index] in DECLARATIONS
        if index >= len(segment) or declaration:
            if declaration:
                assignments = [word for word in segment[index + 1 :] if ASSIGNMENT.match(word)]
            for assignment in assignments:
                name, _, value = assignment.partition("=")
                if name.endswith("+"):
                    name = name[:-1]
                    value = variables.get(name, "") + value
                variables[name] = value
            continue

        executable = Path(segment[index]).name
        arguments = segment[index + 1 :]
        if executable == "cd" and arguments:
            candidate = Path(arguments[0])
            current_cwd = candidate if candidate.is_absolute() else current_cwd / candidate
        elif executable in SHELLS:
            for option_index, option in enumerate(arguments):
                if "c" in option.lstrip("-") and option.startswith("-") and option_index + 1 < len(arguments):
                    scan_script(arguments[option_index + 1], str(current_cwd), depth + 1)
                    break
            else:
                # Without a script operand the shell runs whatever arrives on stdin, heredocs included.
                if "-s" in arguments or all(re.match(r"-|\d*[<>]", argument) for argument in arguments):
                    for body, _ in bodies:
                        scan_script(body, str(current_cwd), depth + 1)
        elif executable == "eval":
            scan_script(" ".join(arguments), str(current_cwd), depth + 1)
        elif executable in {"su", "runuser"}:
            for command in option_values(arguments, {"-c", "--command"}):
                scan_script(command, str(current_cwd), depth + 1)
        elif executable == "find":
            for position, argument in enumerate(arguments):
                if argument in {"-exec", "-execdir", "-ok", "-okdir"}:
                    end = next(
                        (offset for offset in range(position + 1, len(arguments)) if arguments[offset] in {";", "+"}),
                        len(arguments),
                    )
                    scan_script(shlex.join(arguments[position + 1 : end]), str(current_cwd), depth + 1)
        elif executable == "xargs" and any(Path(argument).name == "git" for argument in arguments):
            git_index = next(
                offset for offset, argument in enumerate(arguments) if Path(argument).name == "git"
            )
            scan_git(arguments[git_index + 1 :], str(current_cwd), override, depth)
        elif executable == "git":
            scan_git(arguments, str(current_cwd), override, depth)
        elif executable == "gh":
            scan_gh(arguments, str(current_cwd))
        elif executable in {"curl", "wget"}:
            scan_http(arguments, str(current_cwd))


def scan_external_tool(tool, tool_input):
    lower_tool = tool.lower()
    serialized = unquote_plus(json.dumps(tool_input, ensure_ascii=False))
    branch_tool = any(name in lower_tool for name in ("create_branch", "update_ref"))
    branch_values = []
    if isinstance(tool_input, dict):
        branch_values = [
            str(value)
            for key, value in tool_input.items()
            if "branch" in str(key).lower() or str(key).lower() in {"ref", "head"}
        ]
    if branch_tool and any(TOOL_BRANCH.search(value) for value in branch_values):
        block("tool names are forbidden in branch names")

    read_only = is_read_tool(tool)
    if lower_tool.startswith("mcp__codex_apps__") and read_only:
        return
    if read_only and not any(name in lower_tool for name in ("browser", "http", "web")):
        return
    if contains_attribution(serialized):
        block("outbound tool input contains prohibited tool attribution")


def main():
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, UnicodeDecodeError) as error:
        block(f"hook input is not valid JSON: {error}")

    tool = str(payload.get("tool_name") or "")
    tool_input = payload.get("tool_input") or {}
    lower_tool = tool.lower()
    cwd = str(payload.get("cwd") or os.getcwd())

    if lower_tool == "functions.exec":
        if not isinstance(tool_input, str):
            block("wrapped tool input is not a script")
        scan_wrapped(tool_input, cwd)
        return

    if tool == "apply_patch" or lower_tool in {"edit", "write", "notebookedit"}:
        scan_file_write(tool_input, cwd)
        return

    command = ""
    if isinstance(tool_input, dict):
        raw_command = tool_input.get("command") or tool_input.get("cmd") or ""
        if isinstance(raw_command, list):
            command = shlex.join(str(part) for part in raw_command)
        else:
            command = str(raw_command)
    if command:
        scan_script(command, cwd)
        return

    if tool.startswith("mcp__") or tool.startswith("app__"):
        scan_external_tool(tool, tool_input)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        # Codex may run the tool when a hook crashes, so any failure to inspect must block.
        block(f"guard could not inspect this tool call ({type(error).__name__})")
