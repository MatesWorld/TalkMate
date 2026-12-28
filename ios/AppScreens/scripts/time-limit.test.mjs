// The time limit the proof scripts give themselves on CI (ios/Scripts/screens-proof/time-limit.sh),
// with made-up scripts in place of prove-screens.sh and shoot-screens.sh.
import { expect, test } from 'bun:test';
import path from 'node:path';

const cwd = path.join(import.meta.dir, '../../Scripts/screens-proof');
const run = (script) => {
  const started = Date.now();
  const result = Bun.spawnSync(['bash', '-s'], { cwd, stdin: Buffer.from(script), timeout: 30_000 });
  return { code: result.exitCode, said: result.stdout.toString(), seconds: (Date.now() - started) / 1000 };
};
// It lists what a script has started with pgrep, which a Mac and Linux have and Git Bash on Windows lacks.
const lacking = Bun.spawnSync(['bash', '-c', 'command -v pgrep']).exitCode !== 0;
const limit = (seconds) => `./time-limit.sh $$ ${seconds} </dev/null >/dev/null 2>&1 &`;
// The watchdog allows 10 seconds between TERM and KILL. Bun's 5-second
// default can interrupt it before the test's own deadline.
const deadlineSeconds = 20;

test.skipIf(lacking)('a script that hangs is stopped, says so, and finishes in order', () => {
  // A build inside a subshell, as prove-screens.sh runs them. What the script starts on its way
  // out takes a moment, and must not be ended with the rest.
  const { code, said, seconds } = run(`
    trap 'echo stopped; exit 124' USR1
    trap 'sh -c "sleep 1; echo finished in order"' EXIT
    ${limit(1)}
    (sleep 60; echo "the build ended by itself") | cat
    echo "went on to the next check"
  `);
  expect(said).toBe('stopped\nfinished in order\n');
  expect(code).toBe(124);
  expect(seconds).toBeLessThan(deadlineSeconds);
}, deadlineSeconds * 1000);

test.skipIf(lacking)('a script that waits for its devices goes on when they are ended', () => {
  // As shoot-screens.sh does: the devices run beside it, and the page is written whatever happens.
  const { code, said, seconds } = run(`
    trap 'echo stopped' USR1
    ${limit(1)}
    watchdog=$!
    devices=""
    for name in iphone ipad; do (sleep 60; echo "$name ended by itself") & devices="$devices $!"; done
    for each in $devices; do wait "$each"; done
    kill "$watchdog" 2>/dev/null
    echo "wrote the page"
  `);
  expect(said).toBe('stopped\nwrote the page\n');
  expect(code).toBe(0);
  expect(seconds).toBeLessThan(deadlineSeconds);
}, deadlineSeconds * 1000);

test.skipIf(lacking)('a script that finishes in time is left alone, and ends the limit', () => {
  const { code, said, seconds } = run(`
    trap 'echo stopped' USR1
    ${limit(60)}
    watchdog=$!
    sleep 1
    echo "all checks passed"
    kill "$watchdog"
    wait "$watchdog"
    echo "the limit ended with $?"
  `);
  expect(said).toBe('all checks passed\nthe limit ended with 0\n');
  expect(code).toBe(0);
  expect(seconds).toBeLessThan(deadlineSeconds);
});
