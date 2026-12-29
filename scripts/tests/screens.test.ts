import { expect, setDefaultTimeout, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";

if (process.platform === "win32") setDefaultTimeout(120_000);

const ios = join(import.meta.dir, "../../ios");
const bash =
  process.platform === "win32"
    ? join(process.env.ProgramFiles!, "Git/bin/bash.exe")
    : "bash";

// Only the proof functions, with local stand-ins for the app, server and simulator.
function run(script: string) {
  const out = mkdtempSync(join(ios, "proof-test-"));
  try {
    const result = Bun.spawnSync(
      [
        bash,
        "-c",
        `
      set -uo pipefail
      source Scripts/screens-proof/checks.sh || exit 1
      source Scripts/screens-proof/pictures.sh || exit 1
      out=./${out.slice(ios.length + 1)}
      server=mock secrets=mock runtime=test
      sleep() { :; }
      device=mock
      xcrun() { echo image >"$5"; }
      note() { :; }
      pass() { echo PASS; }
      fail() { echo FAIL; }
      ${script}
    `,
      ],
      { cwd: ios },
    );
    expect(result.stderr.toString()).toBe("");
    expect(result.exitCode).toBe(0);
    return result.stdout.toString().trim().split(/\r?\n/);
  } finally {
    rmSync(out, { recursive: true });
  }
}

test("offline speed counts each successful launch once", () => {
  expect(
    run(`
    samples=(6900 6800 200)
    i=0
    open_page() { label=embedded; ready_ms="\${samples[i++]}"; }
    no_delay() { echo "$2"; }
    time_offline fresh embedded
    open_page() { return 1; }
    time_offline fresh embedded || :
  `),
  ).toEqual(["6800", "FAIL"]);
});

test("rollback requires publication, receipt and a switch to embedded", () => {
  expect(
    run(`
    node() { return "$publish_status"; }
    wait_request() { [ "$2" = "200 directive" ] && [ "$received" = yes ]; }
    open_page() {
      if [ "$first" = yes ]; then label=update-b; embedded=false; first=no
      else label=embedded; embedded=true; fi
    }
    publish_status=1 received=yes first=yes
    check_rollback || :
    publish_status=0 received=no
    check_rollback || :
    received=yes
    check_rollback || :
    first=yes
    check_rollback
    xcrun() { return 1; }
    first=yes
    check_rollback || :
  `),
  ).toEqual(["FAIL", "FAIL", "FAIL", "PASS", "FAIL"]);
});

test("recovery needs the bundle and the app's failure report for that update", () => {
  expect(
    run(`
    published_bundle=hash published_id=abc
    open_page() { label=embedded; embedded=true; }
    wait_request() { echo "$requests" | grep -E -- "$2" >/dev/null; }
    requests="failed=abc -> 204 failed there"
    check_recovery || :
    requests="asset hash 200 failed=other -> 200 manifest abc"
    check_recovery || :
    requests="asset hash 200 failed=xabcx -> 204 failed there"
    check_recovery || :
    requests="asset hash 200 failed=abc-def -> 204 failed there"
    check_recovery || :
    requests="asset hash 200 failed=other, abc, def -> 204 failed there"
    check_recovery
    requests="asset hash 200 failed=abc -> 204 failed there"
    check_recovery
  `),
  ).toEqual(["FAIL", "FAIL", "FAIL", "FAIL", "PASS", "PASS"]);
});

test("link inspection requires every delayed framework and successful otool calls", () => {
  expect(
    run(`
    app="$out"
    touch "$app/TalkMate" "$app/debug.dylib"
    otool() {
      [ "$2" = "$app/TalkMate" ] && return "$status"
      [ "$mode" = empty ] && return 0
      for name in $(grep -oE 'delay_framework,[[:alnum:]_]+' TalkMate.xcodeproj/project.pbxproj | cut -d, -f2 | sort -u); do
        [ "$name" = React ] && [ "$mode" = missing ] && continue
        echo "Load command 1"
        echo "  cmd LC_LOAD_DYLIB"
        echo "  name @rpath/$name.framework/$name (offset 24)"
        if [ "$name" != React ] || [ "$mode" != eager ]; then echo "  attributes delay-init"; fi
      done
    }
    status=0
    for mode in empty missing eager good; do check_linking >/dev/null && pass || fail; done
    status=1
    check_linking >/dev/null && pass || fail
  `),
  ).toEqual(["FAIL", "FAIL", "FAIL", "PASS", "FAIL"]);
});

test("pictures must be fresh and complete for the chosen device and routes", () => {
  expect(
    run(`
    devices=iphone routes="home home/usage" app=mock
    mkdir "$out/iphone"
    file="$out/iphone/home-swift-light.png"
    echo stale >"$file"
    xcrun() { return 1; }
    capture_picture mock "$file" && pass || fail
    xcrun() { return 0; }
    capture_picture mock "$file" && pass || fail
    write_page >/dev/null
    grep -c Missing "$out/iphone-failures.txt"
    : >"$out/iphone-failures.txt"
    xcrun() { echo image >"$5"; }
    for look in light dark largest; do
      for kind in home-swift home-react home-react-fixtures home-usage-react home-usage-react-fixtures; do
        capture_picture mock "$out/iphone/$kind-$look.png" || exit 1
      done
    done
    write_page >/dev/null
    [ ! -s "$out/iphone-failures.txt" ] && echo "$pictures"
    false & shooting=$!
    true & shooting="$shooting $!"
    wait_workers
    grep -c failed "$out/worker-failures.txt"
  `),
  ).toEqual(["FAIL", "FAIL", "14", "15", "1"]);
});
