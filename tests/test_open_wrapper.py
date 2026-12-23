#!/usr/bin/env python3
"""
Regression tests for Resources/bin/open.
"""

from __future__ import annotations
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import socket_guard

socket_guard.install()

import os
import shutil
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCE_WRAPPER = ROOT / "Resources" / "bin" / "open"


def make_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


def read_log(path: Path) -> list[str]:
    if not path.exists():
        return []
    return [line.strip() for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def run_wrapper(
    *,
    args: list[str],
    intercept_setting: str | None,
    legacy_open_setting: str | None = None,
    whitelist: str | None,
    external_patterns: str | None = None,
    fail_urls: list[str] | None = None,
    local_files: list[str] | None = None,
    file_url_for: str | None = None,
    python_bin: str | None = None,
    env_prefix: str | None = "C11",
    cli_name: str | None = "c11",
    receipt: str = "OK panel=panel:1 area=area:1 placement=split_right",
    stdout_log: list[str] | None = None,
) -> tuple[list[str], list[str], int, str]:
    with tempfile.TemporaryDirectory(prefix="c11-open-wrapper-test-") as td:
        tmp = Path(td)
        wrapper = tmp / "open"
        shutil.copy2(SOURCE_WRAPPER, wrapper)
        wrapper.chmod(0o755)

        open_log = tmp / "open.log"
        c11_log = tmp / "c11.log"
        system_open = tmp / "system-open"
        defaults = tmp / "defaults"

        make_executable(
            system_open,
            """#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$*" >> "$FAKE_OPEN_LOG"
""",
        )

        make_executable(
            defaults,
            """#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" != "read" ]]; then
  exit 1
fi
key="${3:-}"
case "$key" in
  browserInterceptTerminalOpenCommandInCmuxBrowser)
    if [[ "${FAKE_DEFAULTS_INTERCEPT_OPEN+x}" == "x" ]]; then
      printf '%s\\n' "$FAKE_DEFAULTS_INTERCEPT_OPEN"
      exit 0
    fi
    exit 1
    ;;
  browserOpenTerminalLinksInCmuxBrowser)
    if [[ "${FAKE_DEFAULTS_LEGACY_OPEN+x}" == "x" ]]; then
      printf '%s\\n' "$FAKE_DEFAULTS_LEGACY_OPEN"
      exit 0
    fi
    exit 1
    ;;
  browserHostWhitelist)
    if [[ "${FAKE_DEFAULTS_WHITELIST+x}" == "x" ]]; then
      printf '%s' "$FAKE_DEFAULTS_WHITELIST"
      exit 0
    fi
    exit 1
    ;;
  browserExternalOpenPatterns)
    if [[ "${FAKE_DEFAULTS_EXTERNAL_PATTERNS+x}" == "x" ]]; then
      printf '%s' "$FAKE_DEFAULTS_EXTERNAL_PATTERNS"
      exit 0
    fi
    exit 1
    ;;
  *)
    exit 1
    ;;
esac
""",
        )

        # The CLI's name beside the wrapper is what the app bundle ships; None ships none.
        if cli_name is not None:
            make_executable(
                tmp / cli_name,
                """#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$*" >> "$FAKE_C11_LOG"
[[ "${C11_RESPECT_EXTERNAL_OPEN_RULES:-}" == 1 ]] || exit 64
url=""
for arg in "$@"; do
  url="$arg"
done
if [[ -n "${FAKE_C11_FAIL_URLS:-}" ]]; then
  IFS=',' read -r -a failures <<< "$FAKE_C11_FAIL_URLS"
  for fail_url in "${failures[@]}"; do
    if [[ "$url" == "$fail_url" ]]; then
      exit 1
    fi
  done
fi
printf '%s\\n' "$FAKE_C11_RECEIPT"
exit 0
""",
            )

        if local_files:
            for relative_path in local_files:
                target = tmp / relative_path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("<!doctype html><title>fixture</title>", encoding="utf-8")

        if file_url_for is not None:
            args = [*args, (tmp.resolve() / file_url_for).as_uri()]

        env = os.environ.copy()
        for prefix in ("C11", "CMUX"):
            for name in ("SOCKET_PATH", "BUNDLE_ID", "OPEN_WRAPPER_PYTHON3", "RESPECT_EXTERNAL_OPEN_RULES"):
                env.pop(f"{prefix}_{name}", None)
            # Never let a case reach the real open or the real preferences.
            env[f"{prefix}_OPEN_WRAPPER_SYSTEM_OPEN"] = str(system_open)
            env[f"{prefix}_OPEN_WRAPPER_DEFAULTS"] = str(defaults)
        if env_prefix is not None:
            env[f"{env_prefix}_SOCKET_PATH"] = "/tmp/c11-open-wrapper-test.sock"
            env[f"{env_prefix}_BUNDLE_ID"] = "com.stage11.c11.debug.test"
        # The socket guard sets every socket name on a child, so an absent one is
        # dropped on the far side of it.
        unset = [
            word
            for prefix in ("C11", "CMUX")
            if prefix != env_prefix
            for word in ("-u", f"{prefix}_SOCKET_PATH")
        ]
        env["FAKE_OPEN_LOG"] = str(open_log)
        env["FAKE_C11_LOG"] = str(c11_log)
        env["FAKE_C11_RECEIPT"] = receipt
        if python_bin is not None:
            env["C11_OPEN_WRAPPER_PYTHON3"] = python_bin

        if intercept_setting is None:
            env.pop("FAKE_DEFAULTS_INTERCEPT_OPEN", None)
        else:
            env["FAKE_DEFAULTS_INTERCEPT_OPEN"] = intercept_setting

        if legacy_open_setting is None:
            env.pop("FAKE_DEFAULTS_LEGACY_OPEN", None)
        else:
            env["FAKE_DEFAULTS_LEGACY_OPEN"] = legacy_open_setting

        if whitelist is None:
            env.pop("FAKE_DEFAULTS_WHITELIST", None)
        else:
            env["FAKE_DEFAULTS_WHITELIST"] = whitelist

        if external_patterns is None:
            env.pop("FAKE_DEFAULTS_EXTERNAL_PATTERNS", None)
        else:
            env["FAKE_DEFAULTS_EXTERNAL_PATTERNS"] = external_patterns

        if fail_urls:
            env["FAKE_C11_FAIL_URLS"] = ",".join(fail_urls)
        else:
            env.pop("FAKE_C11_FAIL_URLS", None)

        result = subprocess.run(
            ["/usr/bin/env", *unset, "/bin/bash", str(wrapper), *args],
            cwd=tmp,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

        if stdout_log is not None:
            stdout_log.append(result.stdout)
        return read_log(open_log), read_log(c11_log), result.returncode, result.stderr.strip()


def expect(condition: bool, message: str, failures: list[str]) -> None:
    if not condition:
        failures.append(message)


def test_toggle_disabled_passthrough(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="0",
        whitelist="",
    )
    expect(code == 0, f"toggle off: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"toggle off: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [url], f"toggle off: expected system open [{url}], got {open_log}", failures)


def test_toggle_disabled_case_insensitive_passthrough(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting=" FaLsE ",
        whitelist="",
    )
    expect(code == 0, f"toggle off (case-insensitive): wrapper exited {code}: {stderr}", failures)
    expect(
        c11_log == [],
        f"toggle off (case-insensitive): c11 should not be called, got {c11_log}",
        failures,
    )
    expect(
        open_log == [url],
        f"toggle off (case-insensitive): expected system open [{url}], got {open_log}",
        failures,
    )


def test_whitelist_miss_passthrough(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="localhost\n127.0.0.1",
    )
    expect(code == 0, f"whitelist miss: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"whitelist miss: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [url], f"whitelist miss: expected system open [{url}], got {open_log}", failures)


def test_whitelist_match_routes_to_c11(failures: list[str]) -> None:
    url = "https://api.example.com/path?q=1"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="*.example.com",
    )
    expect(code == 0, f"whitelist match: wrapper exited {code}: {stderr}", failures)
    expect(open_log == [], f"whitelist match: system open should not be called, got {open_log}", failures)
    expect(c11_log == [f"browser open {url}"], f"whitelist match: unexpected c11 log {c11_log}", failures)


def test_external_literal_pattern_is_deferred_to_app(failures: list[str]) -> None:
    url = "https://platform.openai.com/account/usage"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="",
        external_patterns="platform.openai.com/account/usage",
    )
    expect(code == 0, f"external literal deferred: wrapper exited {code}: {stderr}", failures)
    expect(
        c11_log == [f"browser open {url}"],
        f"external literal deferred: expected wrapper to pass URL to c11, got {c11_log}",
        failures,
    )
    expect(
        open_log == [],
        f"external literal deferred: system open should not be called by wrapper, got {open_log}",
        failures,
    )


def test_external_regex_pattern_is_deferred_to_app(failures: list[str]) -> None:
    url = "https://foo.example.com/billing"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="*.example.com",
        external_patterns=r"re:^https?://[^/]*\.example\.com/(billing|usage)",
    )
    expect(code == 0, f"external regex deferred: wrapper exited {code}: {stderr}", failures)
    expect(
        c11_log == [f"browser open {url}"],
        f"external regex deferred: expected wrapper to pass URL to c11, got {c11_log}",
        failures,
    )
    expect(
        open_log == [],
        f"external regex deferred: system open should not be called by wrapper, got {open_log}",
        failures,
    )


def test_external_regex_with_icu_features_is_deferred_to_app(failures: list[str]) -> None:
    url = "https://example.com/usage/42"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="example.com",
        external_patterns=r"re:^https://example\.com/usage/\d+$",
    )
    expect(code == 0, f"external regex icu deferred: wrapper exited {code}: {stderr}", failures)
    expect(
        c11_log == [f"browser open {url}"],
        f"external regex icu deferred: expected wrapper to pass URL to c11, got {c11_log}",
        failures,
    )
    expect(
        open_log == [],
        f"external regex icu deferred: system open should not be called by wrapper, got {open_log}",
        failures,
    )


def test_external_invalid_regex_is_ignored_silently(failures: list[str]) -> None:
    url = "https://example.com/path"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="",
        external_patterns=r"re:[unclosed",
    )
    expect(code == 0, f"external invalid regex: wrapper exited {code}: {stderr}", failures)
    expect(
        c11_log == [f"browser open {url}"],
        f"external invalid regex: expected c11 open for {url}, got {c11_log}",
        failures,
    )
    expect(
        open_log == [],
        f"external invalid regex: expected no system open calls, got {open_log}",
        failures,
    )
    expect(
        "invalid regular expression" not in stderr.lower(),
        f"external invalid regex: stderr should stay clean, got {stderr!r}",
        failures,
    )


def test_partial_failures_only_fallback_failed_urls(failures: list[str]) -> None:
    good = "https://api.example.com"
    failed = "https://fail.example.com"
    external = "https://outside.test"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[good, failed, external],
        intercept_setting="1",
        whitelist="*.example.com",
        fail_urls=[failed],
    )
    expect(code == 0, f"partial failure: wrapper exited {code}: {stderr}", failures)
    expect(
        c11_log == [f"browser open {good}", f"browser open {failed}"],
        f"partial failure: c11 log mismatch {c11_log}",
        failures,
    )
    expect(
        open_log == [f"{failed} {external}"],
        f"partial failure: expected fallback for failed/external only, got {open_log}",
        failures,
    )


def test_legacy_toggle_fallback_passthrough(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting=None,
        legacy_open_setting="0",
        whitelist="",
    )
    expect(code == 0, f"legacy fallback: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"legacy fallback: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [url], f"legacy fallback: expected system open [{url}], got {open_log}", failures)


def test_legacy_toggle_fallback_case_insensitive_passthrough(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting=None,
        legacy_open_setting=" Off ",
        whitelist="",
    )
    expect(code == 0, f"legacy fallback (case-insensitive): wrapper exited {code}: {stderr}", failures)
    expect(
        c11_log == [],
        f"legacy fallback (case-insensitive): c11 should not be called, got {c11_log}",
        failures,
    )
    expect(
        open_log == [url],
        f"legacy fallback (case-insensitive): expected system open [{url}], got {open_log}",
        failures,
    )


def test_uppercase_scheme_routes_to_c11(failures: list[str]) -> None:
    url = "HTTPS://api.example.com/path?q=1"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="*.example.com",
    )
    expect(code == 0, f"uppercase scheme: wrapper exited {code}: {stderr}", failures)
    expect(open_log == [], f"uppercase scheme: system open should not be called, got {open_log}", failures)
    expect(c11_log == [f"browser open {url}"], f"uppercase scheme: unexpected c11 log {c11_log}", failures)


def test_local_html_file_routes_to_c11(failures: list[str]) -> None:
    filename = "fixtures/hello page.HTML"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[filename],
        intercept_setting="1",
        whitelist="",
        local_files=[filename],
    )
    expect(code == 0, f"local html file: wrapper exited {code}: {stderr}", failures)
    expect(open_log == [], f"local html file: system open should not be called, got {open_log}", failures)
    expect(len(c11_log) == 1, f"local html file: expected exactly one c11 call, got {c11_log}", failures)
    if c11_log:
        expect(
            c11_log[0].startswith("browser open file://"),
            f"local html file: expected file:// target, got {c11_log[0]}",
            failures,
        )
        expect(
            "hello%20page.HTML" in c11_log[0],
            f"local html file: expected URL-encoded filename in c11 target, got {c11_log[0]}",
            failures,
        )


def test_file_url_html_routes_to_c11(failures: list[str]) -> None:
    filename = "fixtures/file url 100% é.html"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[],
        intercept_setting="1",
        whitelist="",
        local_files=[filename],
        file_url_for=filename,
    )
    expect(code == 0, f"file url html: wrapper exited {code}: {stderr}", failures)
    expect(open_log == [], f"file url html: system open should not be called, got {open_log}", failures)
    expect(
        len(c11_log) == 1 and c11_log[0].endswith("/fixtures/file%20url%20100%25%20%C3%A9.html"),
        f"file url html: unexpected c11 log {c11_log}",
        failures,
    )


def test_file_url_html_routes_to_c11_without_python_binary(failures: list[str]) -> None:
    filename = "fixtures/file url 100% é.html"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[],
        intercept_setting="1",
        whitelist="",
        local_files=[filename],
        file_url_for=filename,
        python_bin="/definitely/missing/python3",
    )
    expect(code == 0, f"file url html no-python fallback: wrapper exited {code}: {stderr}", failures)
    expect(open_log == [], f"file url html no-python fallback: system open should not be called, got {open_log}", failures)
    expect(
        len(c11_log) == 1 and c11_log[0].endswith("/fixtures/file%20url%20100%25%20%C3%A9.html"),
        f"file url html no-python fallback: unexpected c11 log {c11_log}",
        failures,
    )


def test_local_html_file_routes_to_c11_without_python_binary(failures: list[str]) -> None:
    filename = "fixtures/no python é.html"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[filename],
        intercept_setting="1",
        whitelist="",
        local_files=[filename],
        python_bin="/definitely/missing/python3",
    )
    expect(code == 0, f"local html no-python fallback: wrapper exited {code}: {stderr}", failures)
    expect(open_log == [], f"local html no-python fallback: system open should not be called, got {open_log}", failures)
    expect(
        len(c11_log) == 1,
        f"local html no-python fallback: expected exactly one c11 call, got {c11_log}",
        failures,
    )
    if c11_log:
        expect(
            c11_log[0].startswith("browser open file://"),
            f"local html no-python fallback: expected file:// target, got {c11_log[0]}",
            failures,
        )
        expect(
            "no%20python%20%C3%A9.html" in c11_log[0],
            f"local html no-python fallback: expected URL-encoded filename, got {c11_log[0]}",
            failures,
        )


def test_domain_like_html_argument_passthrough(failures: list[str]) -> None:
    arg = "example.com/report.html"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[arg],
        intercept_setting="1",
        whitelist="",
    )
    expect(code == 0, f"domain-like html argument: wrapper exited {code}: {stderr}", failures)
    expect(
        c11_log == [],
        f"domain-like html argument: c11 should not be called, got {c11_log}",
        failures,
    )
    expect(
        open_log == [arg],
        f"domain-like html argument: expected system open [{arg}], got {open_log}",
        failures,
    )


def test_non_file_scheme_html_passthrough(failures: list[str]) -> None:
    url = "ftp://example.com/report.html"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="",
    )
    expect(code == 0, f"non-file scheme html: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"non-file scheme html: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [url], f"non-file scheme html: expected system open [{url}], got {open_log}", failures)


def test_mailto_html_passthrough(failures: list[str]) -> None:
    url = "mailto:help@example.com?subject=report.html"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="",
    )
    expect(code == 0, f"mailto html: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"mailto html: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [url], f"mailto html: expected system open [{url}], got {open_log}", failures)


def test_local_non_html_file_passthrough(failures: list[str]) -> None:
    filename = "fixtures/readme.md"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[filename],
        intercept_setting="1",
        whitelist="",
        local_files=[filename],
    )
    expect(code == 0, f"local non-html file: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"local non-html file: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [filename], f"local non-html file: expected system open [{filename}], got {open_log}", failures)


def test_unicode_whitelist_matches_punycode_url(failures: list[str]) -> None:
    url = "https://xn--bcher-kva.example/path"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="bücher.example",
    )
    expect(code == 0, f"unicode whitelist: wrapper exited {code}: {stderr}", failures)
    expect(open_log == [], f"unicode whitelist: system open should not be called, got {open_log}", failures)
    expect(c11_log == [f"browser open {url}"], f"unicode whitelist: unexpected c11 log {c11_log}", failures)


def test_punycode_whitelist_matches_unicode_url(failures: list[str]) -> None:
    url = "https://bücher.example/path"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url],
        intercept_setting="1",
        whitelist="xn--bcher-kva.example",
    )
    expect(code == 0, f"punycode whitelist: wrapper exited {code}: {stderr}", failures)
    expect(open_log == [], f"punycode whitelist: system open should not be called, got {open_log}", failures)
    expect(c11_log == [f"browser open {url}"], f"punycode whitelist: unexpected c11 log {c11_log}", failures)


def test_default_settings_route_to_the_bundled_cli(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(args=[url], intercept_setting=None, whitelist=None)
    expect(code == 0, f"default settings: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [f"browser open {url}"], f"default settings: unexpected c11 log {c11_log}", failures)
    expect(open_log == [], f"default settings: system open should not be called, got {open_log}", failures)


def test_legacy_environment_names_still_work(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url], intercept_setting="1", whitelist="", env_prefix="CMUX"
    )
    expect(code == 0, f"legacy names on: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [f"browser open {url}"], f"legacy names on: unexpected c11 log {c11_log}", failures)
    expect(open_log == [], f"legacy names on: system open should not be called, got {open_log}", failures)

    # The setting is found only through the legacy bundle id.
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url], intercept_setting="0", whitelist="", env_prefix="CMUX"
    )
    expect(code == 0, f"legacy names off: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"legacy names off: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [url], f"legacy names off: expected system open [{url}], got {open_log}", failures)


def test_outside_c11_passthrough(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url], intercept_setting="1", whitelist="", env_prefix=None
    )
    expect(code == 0, f"outside c11: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"outside c11: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [url], f"outside c11: expected system open [{url}], got {open_log}", failures)


def test_missing_cli_passthrough(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(
        args=[url], intercept_setting="1", whitelist="", cli_name=None
    )
    expect(code == 0, f"missing cli: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"missing cli: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [url], f"missing cli: expected system open [{url}], got {open_log}", failures)


def test_missing_html_and_folders_passthrough(failures: list[str]) -> None:
    for python_bin in (None, "/definitely/missing/python3"):
        for arg in ("./typo.html", "/nonexistent/typo.html", "file:///nonexistent/typo.html", "folder.html"):
            open_log, c11_log, _, _ = run_wrapper(
                args=[arg],
                intercept_setting="1",
                whitelist="",
                local_files=["folder.html/inside.txt"],
                python_bin=python_bin,
            )
            expect(c11_log == [], f"missing html {arg}: c11 should not be called, got {c11_log}", failures)
            expect(open_log == [arg], f"missing html {arg}: expected system open, got {open_log}", failures)


def test_mixed_file_and_url_split(failures: list[str]) -> None:
    url = "https://example.com"
    open_log, c11_log, code, stderr = run_wrapper(
        args=["notes.txt", url], intercept_setting="1", whitelist="", local_files=["notes.txt"]
    )
    expect(code == 0, f"mixed: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [f"browser open {url}"], f"mixed: unexpected c11 log {c11_log}", failures)
    expect(open_log == ["notes.txt"], f"mixed: expected system open of the file only, got {open_log}", failures)


def test_receipt_stays_off_stdout(failures: list[str]) -> None:
    stdout_log: list[str] = []
    _, _, _, stderr = run_wrapper(
        args=["https://example.com"], intercept_setting="1", whitelist="", stdout_log=stdout_log
    )
    expect(stdout_log == [""] and stderr == "", f"receipt: got stdout {stdout_log}, stderr {stderr!r}", failures)


def test_plain_http_receipts(failures: list[str]) -> None:
    url = "http://intranet.test"
    base = "OK panel=panel:1 area=area:1 placement=split_right"
    pending = f"{base} (insecure-http prompt pending for intranet.test; a human must answer it, or retry with --allow-insecure-http)"
    open_log, _, code, stderr = run_wrapper(args=[url], intercept_setting="1", whitelist="", receipt=pending)
    expect(code == 0 and open_log == [], f"http prompt: exit {code}, system open {open_log}", failures)
    expect("prompt pending for intranet.test" in stderr, f"http prompt: not reported, stderr {stderr!r}", failures)

    blocked = f"{base} (insecure-http navigation to intranet.test was blocked: no window available to prompt; retry with --allow-insecure-http)"
    open_log, _, _, _ = run_wrapper(args=[url], intercept_setting="1", whitelist="", receipt=blocked)
    expect(open_log == [url], f"http blocked: expected system open [{url}], got {open_log}", failures)


def test_explicit_flag_passthrough(failures: list[str]) -> None:
    args = ["-a", "Safari", "https://example.com"]
    open_log, c11_log, code, stderr = run_wrapper(args=args, intercept_setting="1", whitelist="")
    expect(code == 0, f"explicit flag: wrapper exited {code}: {stderr}", failures)
    expect(c11_log == [], f"explicit flag: c11 should not be called, got {c11_log}", failures)
    expect(open_log == [" ".join(args)], f"explicit flag: expected system open, got {open_log}", failures)


def main() -> int:
    failures: list[str] = []
    test_default_settings_route_to_the_bundled_cli(failures)
    test_legacy_environment_names_still_work(failures)
    test_outside_c11_passthrough(failures)
    test_missing_cli_passthrough(failures)
    test_explicit_flag_passthrough(failures)
    test_missing_html_and_folders_passthrough(failures)
    test_mixed_file_and_url_split(failures)
    test_receipt_stays_off_stdout(failures)
    test_plain_http_receipts(failures)
    test_toggle_disabled_passthrough(failures)
    test_toggle_disabled_case_insensitive_passthrough(failures)
    test_whitelist_miss_passthrough(failures)
    test_whitelist_match_routes_to_c11(failures)
    test_external_literal_pattern_is_deferred_to_app(failures)
    test_external_regex_pattern_is_deferred_to_app(failures)
    test_external_regex_with_icu_features_is_deferred_to_app(failures)
    test_external_invalid_regex_is_ignored_silently(failures)
    test_partial_failures_only_fallback_failed_urls(failures)
    test_legacy_toggle_fallback_passthrough(failures)
    test_legacy_toggle_fallback_case_insensitive_passthrough(failures)
    test_uppercase_scheme_routes_to_c11(failures)
    test_local_html_file_routes_to_c11(failures)
    test_file_url_html_routes_to_c11(failures)
    test_file_url_html_routes_to_c11_without_python_binary(failures)
    test_local_html_file_routes_to_c11_without_python_binary(failures)
    test_domain_like_html_argument_passthrough(failures)
    test_non_file_scheme_html_passthrough(failures)
    test_mailto_html_passthrough(failures)
    test_local_non_html_file_passthrough(failures)
    test_unicode_whitelist_matches_punycode_url(failures)
    test_punycode_whitelist_matches_unicode_url(failures)

    if failures:
        print("open wrapper regression tests failed:")
        for failure in failures:
            print(f"  - {failure}")
        return 1

    print("open wrapper regression tests passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
