#!/usr/bin/env python3
"""Prove each acceptance guard passes on an unchanged copy and goes red on its mutant."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
MUTANTS = (
    ("install-main", "c11-main-backstop-service.py", 'URL, "refs/heads/main"', 'URL, "refs/heads/feature"', "test_service_stages_main_bytes_even_from_a_feature_checkout"),
    ("main-rewrite", "c11-main-backstop.py", "if previous and previous != sha:", "if False:", "test_main_history_coalesces_and_refuses_rewrites"),
    ("post-preparation", "c11-main-backstop.py", "if remote_tip() != sha:\n                raise Deferred(\"main advanced\")", "if False:\n                pass", "test_child_revalidates_after_preparation"),
    ("build-failure", "c11-main-backstop.py", 'state = "failure" if code else "success"', 'state = "success"', "test_gate_runs_all_stages_and_classifies_real_exit_and_zero_tests"),
    ("zero-tests", "c11-pr-swift-poller.py", "if total - skipped <= 0 or failed > 0:", "if failed > 0:", "test_gate_runs_all_stages_and_classifies_real_exit_and_zero_tests"),
    ("fleet-lane", "c11-main-backstop.py", '"astra-466", "/usr/bin/python3",', '"astra-466", "--poller", "/usr/bin/python3",', "test_slot_contention_and_dry_run_no_posts"),
    ("board-once", "c11-main-backstop.py", 'or told.get("key") == key:', "or False:", "test_a_red_main_opens_one_ticket_naming_the_failing_test"),
    ("board-open-only", "c11-main-backstop.py", 'if row.get("status") not in ("done", "cancelled")', "if True", "test_later_reds_and_the_first_green_go_to_the_open_ticket"),
    ("board-lost-answer", "c11-main-backstop.py", 'if report["text"].splitlines()[0] in shown', "if False and shown", "test_a_write_whose_answer_was_lost_is_not_written_again"),
    ("board-backoff", "c11-main-backstop.py", 'or time.time() < retry.get("after", 0):', "or False:", "test_a_write_whose_answer_was_lost_is_not_written_again"),
    ("board-judged-clock", "c11-main-backstop.py", '        # Main may already have moved on, but this lane is keeping up with it.\n        (root / "state/unjudged.json").unlink(missing_ok=True)\n', "", "test_a_run_that_judged_a_tip_resets_the_clock_though_main_moved_on"),
    ("board-unjudged", "c11-main-backstop.py", "        seen[\"told\"] = True\n", "", "test_a_main_nobody_judged_for_hours_is_told_once"),
    ("board-dry-run", "c11-main-backstop.py", 'if publish:\n        queue_report(root, last)', 'if True:\n        queue_report(root, last)', "test_a_dry_run_never_reaches_the_board"),
    ("dry-status", "c11-main-backstop.py", "if publish:\n        post(result)", "if True:\n        post(result)", "test_slot_contention_and_dry_run_no_posts"),
    ("status-context", "c11-main-backstop.py", 'CONTEXT = "c11/main-atlas"', 'CONTEXT = "CI main (macOS)"', "test_status_context_and_elapsed_are_not_failure"),
    ("service-stop", "c11-main-backstop-service.py", '        stop()\n        if args.mode == "teardown":', '        pass\n        if args.mode == "teardown":', "test_service_install_update_rollback_teardown_leaves_poller"),
    ("backstop-stale-cache", "c11-main-backstop.py", "if stale is None or run == 2:", "if True:", "test_quick_link_or_codesign_failure_rebuilds_once_from_a_clean_cache"),
    ("backstop-rerun-bundle", "c11-main-backstop.py", "        if result is not None and run > 1:\n", "        if False:\n", "test_quick_link_failure_in_the_logic_stage_reruns_with_a_new_bundle"),
    ("backstop-error-reason", "c11-main-backstop.py", "                return stage[\"description\"][:140]\n", "                pass\n", "test_unreadable_result_retries_once_then_errors_never_failure"),
    ("backstop-summary-retry", "c11-main-backstop.py", "time.sleep, tries=2)", "time.sleep, tries=1)", "test_unreadable_result_retries_once_then_errors_never_failure"),
    ("backstop-jobs-app", "c11-main-backstop.py", 'str(derived), "-jobs", poller.XCODEBUILD_JOBS,', "str(derived),", "test_gate_runs_all_stages_and_classifies_real_exit_and_zero_tests"),
    ("backstop-jobs-tests", "c11-main-backstop.py", '                              "-jobs", poller.XCODEBUILD_JOBS,\n', "", "test_gate_runs_all_stages_and_classifies_real_exit_and_zero_tests"),
)
# C11-561 guards in the PR poller, run against its own suite.
POLLER_MUTANTS = (
    ("poller-stale-cache", "if invocation == 2 or not kind or elapsed >= STALE_CACHE_S:", "if True:", "test_quick_link_failure_wipes_the_key_cache_and_rebuilds_once"),
    ("poller-stale-cache-codesign", "if invocation == 2 or not kind or elapsed >= STALE_CACHE_S:", "if invocation == 2 or kind != 'link' or elapsed >= STALE_CACHE_S:", "test_quick_codesign_failure_twice_posts_the_real_failure"),
    ("poller-stale-cache-under-a-minute", "if invocation == 2 or not kind or elapsed >= STALE_CACHE_S:", "if invocation == 2 or not kind:", "test_slow_or_ordinary_failure_keeps_the_cache"),
    ("poller-warm-yield", 'return "warm-yield" if self._new_head() else None', "return None", "test_a_waiting_head_is_never_behind_a_warm_build"),
    ("poller-warm-stale-module", '                    self._wipe_derived(item["deps"])\n                    return self._warmed(item)', '                    return "warm-failed"', "test_a_stale_module_during_a_warm_build_empties_the_cache_and_does_not_loop"),
    ("poller-slot-not-taken", "if exit_code == SLOT_NOT_TAKEN:", "if False:", "test_a_slot_nobody_gave_leaves_the_head_queued_and_unposted"),
    ("poller-public-paths", 'detail = public_text(', "detail = str(", "test_verdicts_become_statuses"),
    ("poller-reuse-skills", 'path.startswith(b"docs/")', 'path.startswith((b"docs/", b"skills/"))', "ReleaseReuseTests.test_other_tree_differences_force_build"),
    ("poller-reuse-near", "if WHOLE_SUITE_CONTEXT not in states or any(", "if not states or any(", "ReleaseReuseTests.test_main_backstop_success_reuses_and_other_contexts_or_conflicts_build"),
    ("poller-warm-loop", 'tip[0] == self.warmed:', "False:", "test_an_idle_poller_warms_main_once_and_posts_nothing"),
    ("poller-dry-run", "        if self.dry_run:\n            append_event", "        if False:\n            append_event", "test_a_dry_run_posts_no_status_and_leaves_slot_1_alone"),
    ("poller-dry-run-pending", 'if current.get("dry_run") is not False:', "if False:", "test_a_dry_run_child_posts_no_pending"),
    ("poller-pass-needs-exit-0", 'if state == "success" and exit_code != 0:', "if False:", "test_verdicts_become_statuses"),
    ("poller-summary-timeout", "SUMMARY_TIMEOUT_S = 120", "SUMMARY_TIMEOUT_S = 30", "test_summary_read_allows_a_slow_xcresulttool"),
    ("poller-lookup-queued", 'if reason == "revoked" and str(_detail).startswith("lookup_failed"):', "if False:", "test_failed_pr_lookup_at_queue_time_keeps_the_head"),
    ("poller-revoke-silent", '            self.delivered = False\n            self.log(decision="revoked"', '            self.delivered = self._post(sha, "failure", "revoked", pr=record.get("pr"))\n            self.log(decision="revoked"', "test_pr_merged_or_closed_mid_build_posts_nothing"),
    ("poller-superseded-error", 'self._post(sha, "error", "superseded"', 'self._post(sha, "failure", "superseded"', "test_new_push_mid_build_posts_error_superseded_never_failure"),
    ("poller-lookup-unknown", 'elif reason == "revoked" and (str(_detail).startswith("lookup_failed") or _detail == "ls_remote"):', "elif False:", "test_failed_pr_lookup_mid_build_keeps_the_build"),
    ("poller-pull-404", '        if status != 200:\n            raise LookupUnavailable', '        if status != 200:\n            return None\n            raise LookupUnavailable', "test_production_pull_treats_only_404_as_missing"),
)
COPIED = ("c11-main-backstop.py", "c11-main-backstop-test.py", "c11-main-backstop-service.py",
          "c11-pr-swift-poller.py", "c11-pr-swift-poller-test.py", "host_test_quarantine.py", "atlas_build_slots.py",
          "c11-pr-gate.py", "c11-pr-gate-test.py")


GATE_MUTANTS = (
    ("gate-own-class", "in (types | top) - hidden:", "in ((types - set(classes.get(path, ()))) | top) - hidden:", "PlanTests.test_a_static_helper_on_a_test_class_runs_the_files_that_use_it"),
    ("gate-removed-fixture", '(status == "D" or not classes.get(path))', '(status != "D" and not classes.get(path))', "PlanTests.test_a_removed_or_renamed_fixture_runs_everything"),
    ("gate-old-head", 'else git(repo, "ls-tree", "--name-only", base, script)):', "else True):", "RunTests.test_a_head_older_than_a_script_is_not_red_for_it"),
    ("gate-lost-script", 'else git(repo, "ls-tree", "--name-only", base, script)):', "else False):", "RunTests.test_a_head_without_the_gate_that_loses_a_script_is_red"),
)
BACKSTOP_SUITE, POLLER_SUITE = "c11-main-backstop-test.py", "c11-pr-swift-poller-test.py"
GATE_SUITE = "c11-pr-gate-test.py"
WORKERS = 8


def run_copy(log, suite, test, change=None):
    """Run one test in a disposable copy of scripts/, with one change or none. Returns its exit code."""
    with tempfile.TemporaryDirectory(prefix="c11-backstop-mutant-") as directory:
        # A scripts/ directory, as in the repo: the poller suite builds from its parent.
        target = Path(directory) / "scripts"
        target.mkdir()
        for source in COPIED + ("host-test-quarantine.tsv",):
            shutil.copy2(HERE / source, target / source)
        shutil.copytree(HERE / "launchd", target / "launchd")
        if change:
            filename, old, new = change
            text = (target / filename).read_text()
            if text.count(old) != 1:
                raise RuntimeError("mutation anchor changed: " + log.stem)
            (target / filename).write_text(text.replace(old, new))
        with log.open("w") as out:
            return subprocess.run([sys.executable, str(target / suite), test], stdout=out, stderr=out, timeout=90).returncode


def jobs():
    """(name, file, old, new, suite, test) for every mutant."""
    def named(test):
        return test if "." in test else "CacheResultGuestRevokeTests." + test
    return ([(name, filename, old, new, BACKSTOP_SUITE, "Acceptance." + test) for name, filename, old, new, test in MUTANTS]
            + [(name, "c11-pr-swift-poller.py", old, new, POLLER_SUITE, named(test)) for name, old, new, test in POLLER_MUTANTS]
            + [(name, "c11-pr-gate.py", old, new, GATE_SUITE, test) for name, old, new, test in GATE_MUTANTS])


def main():
    output = Path(sys.argv[1]).resolve()
    output.mkdir(parents=True, exist_ok=True)
    todo = jobs()
    # The control: a guard that is red (or missing) on an unchanged copy proves nothing about a mutant.
    controls = sorted({job[4:] for job in todo})
    bad = []

    def control(pair):
        code = run_copy(output / ("control-%s.log" % pair[1]), *pair)
        return None if code == 0 else "control is red: %s %s" % pair

    def mutant(job):
        name, filename, old, new, suite, test = job
        code = run_copy(output / (name + ".log"), suite, test, (filename, old, new))
        return "mutant survived: " + name if code == 0 else None

    def guarded(check, item):
        try:
            return check(item)
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            return "%s: %s" % (item[0] if check is mutant else item[1], str(error)[:200])

    with ThreadPoolExecutor(WORKERS) as pool:
        bad += filter(None, pool.map(lambda item: guarded(control, item), controls))
        bad += filter(None, pool.map(lambda item: guarded(mutant, item), todo))
    print("%s controls, %s mutants, %s bad" % (len(controls), len(todo), len(bad)), *bad, sep="\n", flush=True)
    if bad:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
