#!/usr/bin/env bash
set -euo pipefail

config=/etc/system76-scheduler/config.kdl
backup=/etc/system76-scheduler/config.kdl.bottles-native-arch.backup
unit=com.system76.Scheduler.service

kdl_helper() {
  python3 - "$1" "$2" <<'PY'
import os
import stat
import sys
import tempfile


def _skip_line_comment(text: str, i: int) -> int:
    end = text.find("\n", i)
    return len(text) if end == -1 else end


def _skip_block_comment(text: str, i: int) -> int:
    depth = 1
    i += 2
    n = len(text)
    while i < n and depth > 0:
        if text.startswith("/*", i):
            depth += 1
            i += 2
        elif text.startswith("*/", i):
            depth -= 1
            i += 2
        else:
            i += 1
    if depth != 0:
        raise ValueError("Unterminated block comment in KDL config.")
    return i


def _skip_quoted(text: str, i: int) -> int:
    if text.startswith('"""', i):
        i += 3
        n = len(text)
        while i < n:
            if text[i] == "\\":
                i += 2
            elif text.startswith('"""', i):
                return i + 3
            else:
                i += 1
        raise ValueError("Unterminated multiline string in KDL config.")
    i += 1
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "\\":
            i += 2
        elif ch == '"':
            return i + 1
        else:
            i += 1
    raise ValueError("Unterminated string in KDL config.")


def _raw_string_end(text: str, i: int) -> int | None:
    n = len(text)
    start = i
    if text[i] == "r":
        i += 1
    hashes = 0
    while i < n and text[i] == "#":
        hashes += 1
        i += 1
    if text[start] == "#" and hashes == 0:
        return None
    if i >= n or text[i] != '"':
        return None
    if start == i:
        return None
    if text[start] == "r" and start > 0 and (text[start - 1].isalnum() or text[start - 1] in "_-"):
        return None
    closing = '"' + ("#" * hashes)
    if text.startswith('"""', i):
        closing = '"""' + ("#" * hashes)
        end = text.find(closing, i + 3)
    else:
        end = text.find(closing, i + 1)
    if end == -1:
        raise ValueError("Unterminated raw string in KDL config.")
    return end + len(closing)


def _skip_braced(text: str, i: int) -> int:
    depth = 1
    i += 1
    n = len(text)
    while i < n and depth > 0:
        if text.startswith("//", i):
            i = _skip_line_comment(text, i)
        elif text.startswith("/*", i):
            i = _skip_block_comment(text, i)
        elif text[i] in ("r", "#") and (raw_end := _raw_string_end(text, i)) is not None:
            i = raw_end
        elif text[i] == '"':
            i = _skip_quoted(text, i)
        elif text[i] == "{":
            depth += 1
            i += 1
        elif text[i] == "}":
            depth -= 1
            i += 1
        else:
            i += 1
    if depth != 0:
        raise ValueError("Unbalanced brace in KDL pipewire node.")
    return i


def _is_ident_boundary(ch: str) -> bool:
    return ch in " \t\r\n;{}\\/"


def _consume_node_end(text: str, i: int) -> tuple[int, bool]:
    """Advance past a node's arguments and optional child block."""
    n = len(text)
    continued = False
    while i < n:
        ch = text[i]
        if ch in " \t":
            i += 1
        elif ch == "\\":
            continued = True
            i += 1
        elif ch == "\r":
            i += 1
        elif ch == "\n":
            if continued:
                continued = False
                i += 1
            else:
                return i, False
        elif text.startswith("//", i):
            end = _skip_line_comment(text, i)
            if continued:
                continued = False
                i = end + (1 if end < n else 0)
            else:
                return end, False
        elif text.startswith("/*", i):
            i = _skip_block_comment(text, i)
        elif ch == ";":
            return i + 1, True
        elif ch == "{":
            i = _skip_braced(text, i)
            while i < n and text[i] in " \t":
                i += 1
            if i < n and text[i] == ";":
                return i + 1, True
            return i, False
        elif ch == "}":
            return i, True
        elif ch in ("r", "#") and (raw_end := _raw_string_end(text, i)) is not None:
            i = raw_end
            continued = False
        elif ch == '"':
            i = _skip_quoted(text, i)
            continued = False
        else:
            i += 1
            continued = False
    return i, False


def _find_pipewire_spans(text: str) -> list[tuple[int, int]]:
    spans: list[tuple[int, int]] = []
    path_stack: list[str] = []
    current_node: str | None = None
    n = len(text)
    i = 0
    at_node_start = True
    slashdash = False
    while i < n:
        ch = text[i]
        if ch in " \t\r":
            i += 1
        elif ch == "\\":
            j = i + 1
            while j < n and text[j] in " \t\r":
                j += 1
            if j < n and text[j] == "\n":
                i = j + 1
            else:
                i += 1
        elif ch == "\n":
            at_node_start = True
            current_node = None
            i += 1
        elif text.startswith("//", i):
            i = _skip_line_comment(text, i)
        elif text.startswith("/*", i):
            i = _skip_block_comment(text, i)
        elif text.startswith("/-", i):
            slashdash = True
            i += 2
        elif ch == ";":
            at_node_start = True
            current_node = None
            slashdash = False
            i += 1
        elif ch == "{":
            if slashdash:
                i = _skip_braced(text, i)
                slashdash = False
            else:
                path_stack.append(current_node or "")
                current_node = None
                at_node_start = True
                i += 1
        elif ch == "}":
            if path_stack:
                path_stack.pop()
            current_node = None
            at_node_start = True
            slashdash = False
            i += 1
        elif ch in ("r", "#") and (raw_end := _raw_string_end(text, i)) is not None:
            i = raw_end
            at_node_start = False
            slashdash = False
        elif ch == '"':
            i = _skip_quoted(text, i)
            at_node_start = False
            slashdash = False
        elif at_node_start:
            start = i
            while i < n and not _is_ident_boundary(text[i]):
                i += 1
            ident = text[start:i]
            if slashdash:
                end, _inline_delim = _consume_node_end(text, i)
                i = end
                slashdash = False
                current_node = None
                at_node_start = True
                continue
            in_monitor_scope = not path_stack or path_stack[-1] == "assignments"
            if ident == "pipewire" and in_monitor_scope:
                end, inline_delim = _consume_node_end(text, i)
                span_start = start
                span_end = end
                line_start = span_start
                while line_start > 0 and text[line_start - 1] in " \t":
                    line_start -= 1
                only_leading_ws = line_start == 0 or text[line_start - 1] == "\n"
                tail = span_end
                while tail < n and text[tail] in " \t":
                    tail += 1
                only_trailing_ws = tail == n or text[tail] in "\r\n"
                if only_leading_ws and only_trailing_ws and not inline_delim:
                    span_start = line_start
                    span_end = tail
                    if span_end < n and text[span_end] == "\r":
                        span_end += 1
                    if span_end < n and text[span_end] == "\n":
                        span_end += 1
                spans.append((span_start, span_end))
                i = end
                current_node = None
                at_node_start = True
            else:
                current_node = ident
                at_node_start = False
        else:
            i += 1
            slashdash = False
    return spans


def remove_pipewire_nodes(text: str) -> tuple[str, int]:
    spans = _find_pipewire_spans(text)
    if not spans:
        return text, 0
    parts: list[str] = []
    cursor = 0
    for start, end in spans:
        if start < cursor:
            continue
        parts.append(text[cursor:start])
        cursor = end
    parts.append(text[cursor:])
    updated = "".join(parts)
    if _find_pipewire_spans(updated):
        raise ValueError("Could not disable all active pipewire nodes.")
    return updated, len(spans)


def _write_atomic(path: str, content: str) -> None:
    st = os.stat(path)
    directory = os.path.dirname(path) or "."
    fd, tmp_path = tempfile.mkstemp(prefix=".config.kdl.", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp_path, stat.S_IMODE(st.st_mode))
        try:
            os.chown(tmp_path, st.st_uid, st.st_gid)
        except PermissionError:
            pass
        os.replace(tmp_path, path)
    finally:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)


def main(argv: list[str]) -> int:
    action, path = argv[1], argv[2]
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except OSError as error:
        print(f"Could not read {path}: {error}", file=sys.stderr)
        return 2
    try:
        if action == "status":
            return 0 if _find_pipewire_spans(text) else 1
        if action == "disable":
            updated, count = remove_pipewire_nodes(text)
            if count == 0:
                return 3
            _write_atomic(path, updated)
            return 0
    except ValueError as error:
        print(f"Could not safely update {path}: {error}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
PY
}

case ${1:-} in
  status)
    [[ -f ${config} ]] && kdl_helper status "${config}"
    ;;
  disable)
    if [[ ${EUID} -ne 0 ]]; then
      printf '%s\n' 'Disabling the monitor requires sudo or Polkit.' >&2
      exit 1
    fi
    if [[ ! -f ${config} ]]; then
      printf 'System76 Scheduler config was not found: %s\n' "${config}" >&2
      exit 1
    fi
    check_status=0
    kdl_helper status "${config}" || check_status=$?
    if [[ ${check_status} -eq 1 ]]; then
      printf '%s\n' 'System76 Scheduler PipeWire monitoring is already disabled.'
      exit 0
    elif [[ ${check_status} -ne 0 ]]; then
      exit 1
    fi
    if [[ ! -e ${backup} ]]; then
      cp --archive -- "${config}" "${backup}"
    fi
    pre_edit=$(mktemp)
    trap 'rm -f -- "${pre_edit}"' EXIT
    cp --archive -- "${config}" "${pre_edit}"
    status=0
    kdl_helper disable "${config}" || status=$?
    if [[ ${status} -eq 3 ]]; then
      printf '%s\n' 'System76 Scheduler PipeWire monitoring is already disabled.'
      exit 0
    elif [[ ${status} -ne 0 ]]; then
      exit 1
    fi
    if systemctl is-active --quiet "${unit}"; then
      if ! systemctl restart "${unit}"; then
        cp --archive -- "${pre_edit}" "${config}"
        systemctl restart "${unit}" || true
        printf '%s\n' 'Failed to restart System76 Scheduler; restored the previous config.' >&2
        exit 1
      fi
    fi
    printf 'Disabled System76 PipeWire monitoring. Backup: %s\n' "${backup}"
    ;;
  restore)
    if [[ ${EUID} -ne 0 ]]; then
      printf '%s\n' 'Restoring the config requires sudo or Polkit.' >&2
      exit 1
    fi
    if [[ ! -f ${backup} ]]; then
      printf '%s\n' 'No Bottles Native System76 configuration backup exists.' >&2
      exit 1
    fi
    cp --archive -- "${backup}" "${config}"
    if systemctl is-active --quiet "${unit}"; then
      systemctl restart "${unit}"
    fi
    printf '%s\n' 'Restored the pre-workaround System76 Scheduler configuration.'
    ;;
  *)
    printf 'Usage: %s {status|disable|restore}\n' "${0##*/}" >&2
    exit 2
    ;;
esac
