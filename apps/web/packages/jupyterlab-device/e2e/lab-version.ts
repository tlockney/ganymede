// Picks the newest JupyterLab from `ganymede info --json`'s `lab_versions`,
// whatever order the list comes in (#1501). The order matches ganymede-server's
// `lab::compare_versions`, which `ganymede serve` uses to pick its default.
import { join } from 'node:path';

/** Splits `4.7.0rc1` into its release numbers and pre-release tag. */
function parse(version: string): { nums: number[]; pre: string } {
  const m = /^(\d+(?:\.\d+)*)(.*)$/.exec(version);
  if (!m) return { nums: [], pre: version };
  // `4.7.0.dev0`: the tag is `dev0`, as Ganymede reads it.
  return { nums: m[1].split('.').map(Number), pre: m[2].replace(/^\./, '') };
}

/** Negative when `a` is older than `b`, positive when newer. */
export function compareVersions(a: string, b: string): number {
  const pa = parse(a);
  const pb = parse(b);
  for (let i = 0; i < Math.max(pa.nums.length, pb.nums.length); i++) {
    const d = (pa.nums[i] ?? 0) - (pb.nums[i] ?? 0);
    if (d !== 0) return d;
  }
  // A release is newer than its pre-releases (4.7.0 > 4.7.0rc1).
  if (pa.pre === pb.pre) return 0;
  if (pa.pre === '') return 1;
  if (pb.pre === '') return -1;
  return pa.pre < pb.pre ? -1 : 1;
}

/** The newest version in `versions`, or undefined when it is empty. */
export function newestVersion(versions: readonly string[]): string | undefined {
  return versions.reduce<string | undefined>(
    (best, v) => (best === undefined || compareVersions(v, best) > 0 ? v : best),
    undefined,
  );
}

/** What `ganymede info --json` says about installed JupyterLabs. */
export interface LabInfo {
  lab_dir?: string | null;
  lab_versions?: string[];
}

/** The static dir of the newest installed JupyterLab; throws when there is none. */
export function labStaticDir(info: LabInfo, bin = 'ganymede'): string {
  const newest = newestVersion(info.lab_versions ?? []);
  if (!info.lab_dir || newest === undefined) {
    throw new Error(`no JupyterLab installed: run \`${bin} lab install\``);
  }
  return join(info.lab_dir, newest, 'static');
}
