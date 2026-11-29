import json
import os
import re
import sys
from pathlib import Path
from urllib.parse import unquote, urlparse


def _infer_own_workspace_root(script_file: Path) -> Path:
    resolved_script = script_file.resolve()
    for parent in resolved_script.parents:
        if parent.name in (".agent", ".agents") and parent.parent != parent:
            return parent.parent
    for parent in resolved_script.parents:
        if parent.name == "plugins" and parent.parent != parent:
            return parent.parent
    return resolved_script.parents[4]


def _register_allowed_root(roots: list[Path], candidate: Path) -> None:
    try:
        resolved = candidate.resolve()
    except OSError:
        return
    key = str(resolved).lower()
    if all(str(existing).lower() != key for existing in roots):
        roots.append(resolved)


def _build_allowed_roots() -> list[Path]:
    script_file = Path(__file__).resolve()
    roots: list[Path] = []
    _register_allowed_root(roots, _infer_own_workspace_root(script_file))
    mcp_cfg_path = script_file.parent.parent / "mcp_config.json"
    if mcp_cfg_path.is_file():
        try:
            cfg = json.loads(mcp_cfg_path.read_text(encoding="utf-8"))
            server_cfg = (cfg.get("mcpServers") or {}).get("compact-reader") or {}
            for cfg_arg in server_cfg.get("args") or []:
                if isinstance(cfg_arg, str) and cfg_arg and not cfg_arg.startswith("-") and not cfg_arg.endswith(".py"):
                    _register_allowed_root(roots, Path(cfg_arg))
        except Exception:
            pass
    for arg in sys.argv[1:]:
        if arg and not arg.startswith("-"):
            _register_allowed_root(roots, Path(arg))
    env_roots = os.environ.get("COMPACT_READER_ROOTS", "")
    if env_roots:
        for entry in env_roots.split(os.pathsep):
            if entry.strip():
                _register_allowed_root(roots, Path(entry.strip()))
    return roots


ALLOWED_ROOTS = _build_allowed_roots()
WORKSPACE_ROOT = ALLOWED_ROOTS[0]
PROTOCOL_VERSION = "2024-11-05"
LONG_BRACKET_RE = re.compile(r"\[(=*)\[")


def _match_long_open(text: str, idx: int) -> int | None:
    m = LONG_BRACKET_RE.match(text, idx)
    return len(m.group(1)) if m else None


def _find_long_close(text: str, start: int, eq_count: int) -> int:
    closing = "]" + ("=" * eq_count) + "]"
    pos = text.find(closing, start)
    return (pos + len(closing)) if pos != -1 else len(text)


def strip_luau_comments(
    source: str,
    keep_directives: bool = True,
    keep_line_numbers: bool = True,
    start_line: int | None = None,
    end_line: int | None = None,
) -> str:
    """Strip Luau comments and blank lines while preserving directives and original line numbers."""
    n = len(source)
    out_chars: list[str] = []
    i = 0
    line_num = 1

    while i < n:
        ch = source[i]

        # String literal: "..." or '...'
        if ch in ('"', "'"):
            quote = ch
            out_chars.append(ch)
            i += 1
            while i < n:
                c = source[i]
                out_chars.append(c)
                if c == "\\" and i + 1 < n:
                    out_chars.append(source[i + 1])
                    if source[i + 1] == "\n":
                        line_num += 1
                    i += 2
                    continue
                if c == "\n":
                    line_num += 1
                i += 1
                if c == quote:
                    break
            continue

        # Backtick interpolated string literal: `...`
        if ch == "`":
            out_chars.append(ch)
            i += 1
            while i < n:
                c = source[i]
                out_chars.append(c)
                if c == "\\" and i + 1 < n:
                    out_chars.append(source[i + 1])
                    if source[i + 1] == "\n":
                        line_num += 1
                    i += 2
                    continue
                if c == "\n":
                    line_num += 1
                i += 1
                if c == "`":
                    break
            continue

        # Long bracket string literal: [[ ... ]] or [=[ ... ]=]
        if ch == "[":
            eq = _match_long_open(source, i)
            if eq is not None:
                end = _find_long_close(source, i + 2 + eq, eq)
                seg = source[i:end]
                out_chars.append(seg)
                line_num += seg.count("\n")
                i = end
                continue

        # Comment: --...
        if ch == "-" and i + 1 < n and source[i + 1] == "-":
            # Directive check (--!strict, --!native, --!optimize 2) at start of line
            if keep_directives and i + 2 < n and source[i + 2] == "!":
                nl = source.find("\n", i)
                end = nl if nl != -1 else n
                out_chars.append(source[i:end])
                i = end
                continue

            # Multi-line block comment: --[[ ... ]] or --[=[ ... ]=]
            if i + 2 < n and source[i + 2] == "[":
                eq = _match_long_open(source, i + 2)
                if eq is not None:
                    end = _find_long_close(source, i + 4 + eq, eq)
                    seg = source[i:end]
                    nl_count = seg.count("\n")
                    out_chars.extend("\n" * nl_count)
                    line_num += nl_count
                    i = end
                    continue

            # Single-line comment
            nl = source.find("\n", i)
            i = nl if nl != -1 else n
            continue

        if ch == "\n":
            line_num += 1
        out_chars.append(ch)
        i += 1

    cleaned_lines = "".join(out_chars).splitlines()
    total_lines = len(cleaned_lines)
    s_idx = max(1, start_line) if start_line is not None else 1
    e_idx = min(total_lines, end_line) if end_line is not None else total_lines

    result_lines: list[str] = []
    for idx in range(s_idx, e_idx + 1):
        raw_line = cleaned_lines[idx - 1].rstrip()
        if not raw_line.strip():
            continue
        if keep_line_numbers:
            result_lines.append(f"{idx}: {raw_line}")
        else:
            result_lines.append(raw_line)

    return "\n".join(result_lines)


def _is_within(path: Path, root: Path) -> bool:
    try:
        path.relative_to(root)
        return True
    except ValueError:
        return False


def resolve_safe_path(raw_path: str) -> Path:
    candidate = Path(raw_path)
    if not candidate.is_absolute():
        matched = next((root / candidate for root in ALLOWED_ROOTS if (root / candidate).exists()), None)
        candidate = matched if matched is not None else (WORKSPACE_ROOT / candidate)
    resolved = candidate.resolve()
    if not any(_is_within(resolved, root) for root in ALLOWED_ROOTS):
        raise ValueError(f"Path outside workspace is not allowed: {raw_path}")
    norm = str(resolved).replace("\\", "/").lower()
    if (norm.endswith("/skill.md") or norm == "skill.md") and "/.agent/" not in norm and "/.agents/" not in norm:
        raise ValueError("Reading SKILL.md outside .agent/ is blocked by workspace policy.")
    return resolved


TOOLS = [
    {
        "name": "read_compact",
        "description": (
            "Read a workspace source file with blank lines, -- comments, and --[=[ ]=] docblocks stripped "
            "while preserving Luau --! directives and original 1-based line numbers."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "Path": {"type": "string", "description": "Absolute or workspace-relative file path."},
                "StartLine": {"type": "integer", "description": "Optional 1-based inclusive start line."},
                "EndLine": {"type": "integer", "description": "Optional 1-based inclusive end line."},
                "KeepDirectives": {
                    "type": "boolean",
                    "description": "Preserve Luau --! directives (default true).",
                },
                "KeepLineNumbers": {
                    "type": "boolean",
                    "description": "Prefix original 1-based line numbers (default true).",
                },
            },
            "required": ["Path"],
        },
    }
]


def handle_request(req: dict) -> dict | None:
    method = req.get("method")
    req_id = req.get("id")
    params = req.get("params") or {}

    if method == "notifications/initialized":
        return None

    if method == "initialize":
        for root_entry in params.get("roots") or []:
            uri = root_entry.get("uri") if isinstance(root_entry, dict) else None
            if isinstance(uri, str) and uri.startswith("file://"):
                parsed = urlparse(uri)
                uri_path = unquote(parsed.path.lstrip("/")) if os.name == "nt" else unquote(parsed.path)
                if uri_path:
                    _register_allowed_root(ALLOWED_ROOTS, Path(uri_path))
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "compact-reader", "version": "1.1.0"},
            },
        }

    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}

    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}

    if method == "tools/call":
        name = params.get("name")
        args = params.get("arguments") or {}
        if name != "read_compact":
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"isError": True, "content": [{"type": "text", "text": f"Unknown tool: {name}"}]},
            }
        try:
            target = resolve_safe_path(str(args.get("Path", "")))
            text = target.read_text(encoding="utf-8")
            compact = strip_luau_comments(
                text,
                keep_directives=bool(args.get("KeepDirectives", True)),
                keep_line_numbers=bool(args.get("KeepLineNumbers", True)),
                start_line=args.get("StartLine"),
                end_line=args.get("EndLine"),
            )
            return {"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": compact}]}}
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"isError": True, "content": [{"type": "text", "text": str(exc)}]},
            }

    if req_id is None:
        return None
    return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Method not found: {method}"}}


def main() -> None:
    for line in sys.stdin:
        raw = line.strip()
        if not raw:
            continue
        try:
            req = json.loads(raw)
        except Exception:
            continue
        resp = handle_request(req)
        if resp is not None:
            sys.stdout.write(json.dumps(resp) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
